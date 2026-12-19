// HLS delivery to Apple's HLS Authoring Specification: serves playlists and lazily built rendition segments.

import Foundation
import MediaCore
import os

/// Ownership: the actor owns its renditions, idle monitor and fallback warm-up (both tasks cancelled by `stop()`);
/// renditions own their generators. Requests for one rendition never wait on another.
actor AirPlayHLSStream: AirPlayStreamSource {
    static let logger = Logger(subsystem: "com.player", category: "AirPlayHLS")
    /// Replaced or auxiliary renditions shut down after this long idle.
    static let replacedIdleTimeout: Duration = .seconds(20)
    /// Active video/audio go quiet while the client's buffer is full, so they shut down only after this long idle.
    static let activeIdleTimeout: Duration = .seconds(300)

    nonisolated let info: AirPlayHLSStreamInfo
    nonisolated let entryResource = "master.m3u8"
    private let iFrameVariants: [AirPlayPlaylistBuilder.IFrameVariant]
    private let renditions: [String: AirPlayHLSRendition]
    /// Rendition ids in playlist order, for diagnostics.
    private let order: [String]
    private let mediaPlaylists: [String: Data]
    private var multivariantPlaylist: (baseURL: URL, data: Data)?
    /// Source time of the latest media segment asked for, where a new rendition starts.
    private var playbackTime: Double
    private var windows: [AirPlaySegmentWindow]
    private var activeVideoID: String
    private let videoKey: VideoKey
    /// Audio rendition the client last asked a media segment of.
    private var activeAudioID: String?
    private var idleMonitor: Task<Void, Never>?
    /// Builds the first re-encoded variant's first segment beside a stream copy.
    private var fallbackWarmUp: Task<Void, Never>?
    private var isStopped = false

    private init(
        info: AirPlayHLSStreamInfo, iFrameVariants: [AirPlayPlaylistBuilder.IFrameVariant],
        renditions: [AirPlayHLSRendition], mediaPlaylists: [String: Data],
        windows: [AirPlaySegmentWindow], initialTime: Double, videoKey: VideoKey
    ) {
        self.videoKey = videoKey
        self.info = info
        self.iFrameVariants = iFrameVariants
        self.renditions = Dictionary(uniqueKeysWithValues: renditions.map { ($0.id, $0) })
        self.order = renditions.map(\.id)
        self.mediaPlaylists = mediaPlaylists
        self.windows = windows
        self.playbackTime = initialTime
        self.activeVideoID = info.primary.id
    }

    // MARK: - Building

    /// Opens the source, plans the stream, and primes the first video variant and audio rendition.
    /// `primeFault` (tests) may throw after renditions are claimed, to test failed setup.
    static func make(
        configuration: AirPlayStreamConfiguration, initialTime: Double, reusing previous: AirPlayHLSStream? = nil,
        primeFault: (@Sendable () throws -> Void)? = nil
    ) async throws -> AirPlayHLSStream {
        let dec = try MediaDecoder(
            url: configuration.sourceURL,
            videoStreamIndex: configuration.videoStreamIndex >= 0 ? configuration.videoStreamIndex : -1,
            hardware: configuration.hardware
        )
        defer { dec.close() }
        let source = MediaExporter.source(dec)
        let videoStreamIndex = dec.selectedVideoStreamIndex
        let audioTracks = dec.videoInfo.audioTracks.filter { $0.sourceURL == nil }
        let audio = audioTracks.first { $0.streamIndex == configuration.audioStreamIndex } ?? audioTracks.first
        let audioStreamIndex = audio?.streamIndex ?? -1

        let totalDuration = max(0.1, source.duration.isFinite && source.duration > 0 ? source.duration : configuration.duration)
        let lower = min(max(configuration.editRange?.lowerBound ?? 0, 0), totalDuration)
        let upper = min(max(configuration.editRange?.upperBound ?? totalDuration, lower + 0.1), totalDuration)
        let geometry = dec.videoInfo.displayGeometry(overrides: configuration.geometry)
        let facts = AirPlaySourceFacts(
            source: source,
            audio: audio.map {
                .init(codecName: $0.codecName, channels: $0.channels, hasJointObjectCoding: $0.hasJointObjectCoding,
                      signalsSBRImplicitly: $0.codecName == "aac"
                          && ($0.signalsSBRImplicitly ?? AirPlayAACSignalling.probeSignalsSBRImplicitly(
                              url: configuration.sourceURL, streamIndex: $0.streamIndex)),
                      startsLate: AirPlayDeliveryPlanner.isAirPlayNativeAudio(codecName: $0.codecName.lowercased())
                          && audioStartsLate(url: configuration.sourceURL, streamIndex: $0.streamIndex, at: lower),
                      language: $0.language, title: $0.title)
            },
            sourceSize: ExportVideoPlan.size(.source, source: source, geometry: geometry),
            frameRate: source.frameRate.isFinite && source.frameRate > 0 ? source.frameRate : 24.0,
            totalDuration: totalDuration,
            lower: lower,
            upper: upper
        )
        let plan = AirPlayDeliveryPlanner.planHLS(
            configuration: configuration,
            facts: facts,
            keyframeIndex: {
                var otherStreamsBitRate: Int64 = -1
                let entries = FFmpegMuxer.keyframeIndex(
                    for: configuration.sourceURL, streamIndex: Int32(videoStreamIndex),
                    otherStreamsBitRate: &otherStreamsBitRate
                ).compactMap { entry in
                    entry.count == 3
                        ? AirPlayKeyframeIndexEntry(
                            time: entry[0].doubleValue, byteOffset: entry[1].int64Value, videoBytes: entry[2].int64Value)
                        : nil
                }
                return AirPlayKeyframeIndex(
                    entries: entries, otherStreamsBitRate: otherStreamsBitRate >= 0 ? Int(otherStreamsBitRate) : nil,
                    randomAccess: FFmpegMuxer.randomAccessEvidence(
                        for: configuration.sourceURL, streamIndex: Int32(videoStreamIndex), samples: 8))
            },
            fileSize: (try? configuration.sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init)
        )
        let windows = plan.windows
        let durations = windows.map(\.duration)
        let firstIndex = AirPlayHLSRendition.segmentIndex(forTime: initialTime, in: windows)
        let sourceURL = configuration.sourceURL
        let hardware = configuration.hardware

        var renditions: [AirPlayHLSRendition] = []
        var videoVariants: [AirPlayHLSVideoVariant] = []
        var iFrameVariants: [AirPlayPlaylistBuilder.IFrameVariant] = []
        var playlists: [String: Data] = [:]

        do {
            // Video: kept from the previous stream when this change leaves it as it was.
            let key = VideoKey(configuration)
            if let shared = await previous?.sharedVideo(for: key, windows: windows) {
                renditions += shared.renditions
                videoVariants = shared.videoVariants
                iFrameVariants = shared.iFrameVariants
                playlists.merge(shared.playlists) { new, _ in new }
            } else {
                if let copy = plan.copyVideo {
                    let id = "v\(videoVariants.count)"
                    let tagsAsHEVC = copy.supplementalBrand != nil
                    let makeCopy: @Sendable (AirPlayCopySegmentGenerator.Content, AirPlaySegmentWindow) throws
                        -> sending AirPlayCopySegmentGenerator = { content, first in
                            try AirPlayCopySegmentGenerator(
                                content: content, sourceURL: sourceURL, rangeOrigin: lower,
                                tagsDolbyVisionAsHEVC: tagsAsHEVC, first: first)
                        }
                    let generator = try makeCopy(.video(streamIndex: videoStreamIndex), windows[firstIndex])
                    guard let parsed = generator.initSegment.flatMap(AirPlayCodecString.parse(initSegment:)) else {
                        generator.stop()
                        throw AirPlayHLSRendition.Failure.cancelled
                    }
                    let supplemental = copy.supplementalBrand.map { brand in
                        String(format: "dvh1.08.%02d/%@", parsed.dolbyVision?.level ?? 6, brand)
                    }
                    let variant = AirPlayHLSVideoVariant(
                        id: id, width: facts.sourceSize.width, height: facts.sourceSize.height, frameRate: facts.frameRate,
                        bandwidth: copy.bitrates.peak, averageBandwidth: copy.bitrates.average, codec: parsed.codec,
                        supplementalCodecs: supplemental, videoRange: copy.videoRange, isStreamCopy: true)
                    videoVariants.append(variant)
                    let rendition = AirPlayHLSRendition(id: id, kind: .video, windows: windows) { first in
                        try makeCopy(.video(streamIndex: videoStreamIndex), first)
                    }
                    renditions.append(rendition)
                    await rendition.adopt(generator)
                    playlists[id] = Data(AirPlayPlaylistBuilder.mediaPlaylist(
                        id: id, durations: copiedVideoDurations(windows, url: sourceURL, streamIndex: videoStreamIndex)).utf8)

                    let keyframes = plan.keyframeWindows
                    if !keyframes.isEmpty {
                        let iFrameID = "i\(iFrameVariants.count)"
                        iFrameVariants.append(iFrameVariant(id: iFrameID, video: variant, durations: keyframes.map(\.duration)))
                        renditions.append(AirPlayHLSRendition(
                            id: iFrameID, kind: .iFrames, windows: keyframes, maxCachedSegments: 32, maxCachedBytes: 32 << 20
                        ) { first in
                            try makeCopy(.keyframes(streamIndex: videoStreamIndex), first)
                        })
                        playlists[iFrameID] = Data(AirPlayPlaylistBuilder.mediaPlaylist(
                            id: iFrameID, durations: keyframes.map(\.duration), iFramesOnly: true).utf8)
                    }
                }

                for encode in plan.encodedVideo {
                    let id = "v\(videoVariants.count)"
                    let exportPlan = ExportVideoPlan(settings: encode.settings, source: source, geometry: geometry)
                    let bitrate = encode.videoBitrate ?? AirPlayDeliveryPlanner.encodeVideoBitrate(for: exportPlan)
                    let rates = AirPlayDeliveryPlanner.encodeBitrates(videoBitrate: bitrate, audioBitrate: 0)
                    let codec = encode.settings.videoCodec
                    let videoRange: String = switch exportPlan.color {
                    case .pq, .dolbyVision: "PQ"
                    case .hlg: "HLG"
                    case .sdr: "SDR"
                    }
                    let supplemental = exportPlan.color == .dolbyVision
                        ? String(format: "dvh1.08.%02d/db1p", DolbyVisionConfiguration.level(
                            width: exportPlan.width, height: exportPlan.height, frameRate: encode.frameRate) ?? 6)
                        : nil
                    let segmentDuration = max(1, configuration.segmentDuration)
                    let keyframeInterval = min(AirPlayDeliveryPlanner.keyframeInterval, segmentDuration)
                    // CODECS must name VideoToolbox's chosen level; probe one picture with the rendition's settings, table as fallback.
                    let probed = (try? ExportVideoEncoder.probeExtradata(AirPlayEncodeSegmentGenerator.encoderConfiguration(
                        plan: encode, exportPlan: exportPlan, videoBitrate: bitrate, configuration: configuration,
                        source: source, keyframeInterval: keyframeInterval)))
                        .flatMap { $0 }
                        .flatMap { AirPlayCodecString.videoCodec(extradata: $0, isHEVC: codec != .h264) }
                    let variant = AirPlayHLSVideoVariant(
                        id: id, width: exportPlan.width, height: exportPlan.height, frameRate: encode.frameRate,
                        bandwidth: rates.peak, averageBandwidth: rates.average,
                        codec: probed ?? AirPlayDeliveryPlanner.encodedVideoCodecTag(
                            codec: codec, width: exportPlan.width, height: exportPlan.height,
                            frameRate: encode.frameRate, bitDepth: exportPlan.bitDepth),
                        supplementalCodecs: supplemental, videoRange: videoRange, isStreamCopy: false)
                    videoVariants.append(variant)
                    let makeEncoder: @Sendable (Bool) async throws -> sending AirPlayEncodeSegmentGenerator = { stills in
                        let decoder = try MediaDecoder(url: sourceURL, videoStreamIndex: videoStreamIndex, hardware: hardware)
                        do {
                            _ = await decoder.demuxerActor.selectAudioStream(-1)
                            _ = await decoder.demuxerActor.selectSubtitleStreams(primary: -1, secondary: -1)
                            return try await AirPlayEncodeSegmentGenerator(
                                plan: encode, exportPlan: exportPlan, videoBitrate: bitrate, configuration: configuration,
                                decoder: decoder, source: source, geometry: geometry, rangeOrigin: lower,
                                keyframeInterval: keyframeInterval,
                                encodesStills: stills)
                        } catch {
                            decoder.close()
                            throw error
                        }
                    }
                    renditions.append(AirPlayHLSRendition(id: id, kind: .video, windows: windows) { _ in
                        try await makeEncoder(false)
                    })
                    playlists[id] = Data(AirPlayPlaylistBuilder.mediaPlaylist(id: id, durations: durations).utf8)

                    // One still every keyframe interval, denser than the segments, for scrubbing.
                    let iFrameWindows = AirPlayDeliveryPlanner.subdivided(windows, maximumDuration: AirPlayDeliveryPlanner.keyframeInterval)
                    let iFrameDurations = iFrameWindows.map(\.duration)
                    let iFrameID = "i\(iFrameVariants.count)"
                    iFrameVariants.append(iFrameVariant(id: iFrameID, video: variant, durations: iFrameDurations))
                    renditions.append(AirPlayHLSRendition(
                        id: iFrameID, kind: .iFrames, windows: iFrameWindows, maxCachedSegments: 32, maxCachedBytes: 32 << 20
                    ) { _ in
                        try await makeEncoder(true)
                    })
                    playlists[iFrameID] = Data(AirPlayPlaylistBuilder.mediaPlaylist(
                        id: iFrameID, durations: iFrameDurations, iFramesOnly: true).utf8)
                }
            }

            var audioRenditions: [AirPlayHLSAudioRendition] = []
            for audioPlan in plan.audio {
                let id = "a\(audioRenditions.count)"
                var codec = AirPlayDeliveryPlanner.audioCodecTag(for: audioPlan)
                var bitrate: Int
                let rendition: AirPlayHLSRendition
                switch audioPlan {
                case .copy:
                    let make: @Sendable (AirPlaySegmentWindow) throws -> sending AirPlayCopySegmentGenerator = { first in
                        try AirPlayCopySegmentGenerator(
                            content: .audio(streamIndex: audioStreamIndex), sourceURL: sourceURL, rangeOrigin: lower,
                            tagsDolbyVisionAsHEVC: false, first: first)
                    }
                    let generator = try make(windows[firstIndex])
                    codec = codec ?? generator.initSegment.flatMap(AirPlayCodecString.parse(initSegment:))?.codec ?? "mp4a.40.2"
                    let first: Data
                    do {
                        first = try await generator.segment(for: windows[firstIndex])
                    } catch {
                        generator.stop()
                        throw error
                    }
                    // Declared rate is exact for constant-rate AC-3/E-AC-3; else measure the first segment with headroom for variable AAC.
                    let declared = Int(FFmpegMuxer.declaredBitRate(for: sourceURL, streamIndex: Int32(audioStreamIndex)))
                    bitrate = declared > 0
                        ? declared
                        : max(64_000, Int(Double(first.count * 8) / windows[firstIndex].duration * 1.2))
                    rendition = AirPlayHLSRendition(
                        id: id, kind: .audio, windows: windows, maxCachedSegments: 32, maxCachedBytes: 32 << 20
                    ) { first in
                        try make(first)
                    }
                    await rendition.adopt(generator, segment: (firstIndex, first))
                case .aac(let channels):
                    bitrate = AudioToolboxAACEncoder.bitrate(channels: channels)
                    rendition = AirPlayHLSRendition(
                        id: id, kind: .audio, windows: windows, maxCachedSegments: 32, maxCachedBytes: 32 << 20
                    ) { _ in
                        try await AirPlayAudioSegmentGenerator(
                            sourceURL: sourceURL, audioStreamIndex: audioStreamIndex, channels: channels,
                            rangeOrigin: lower, hardware: hardware)
                    }
                }
                renditions.append(rendition)
                audioRenditions.append(AirPlayHLSAudioRendition(
                    id: id, groupID: audioPlan.groupID, codec: codec ?? "mp4a.40.2", channels: audioPlan.channels,
                    channelsAttribute: audioPlan.channelsAttribute, bitrate: bitrate, isCopy: audioPlan.isCopy,
                    language: languageTag(facts.audio?.language), name: renditionName(facts.audio),
                    sourceCodecName: facts.audio?.codecName))
                playlists[id] = Data(AirPlayPlaylistBuilder.mediaPlaylist(id: id, durations: durations).utf8)
            }

            var subtitleRenditions: [AirPlayHLSSubtitleRendition] = []
            for track in offeredSubtitleTracks(configuration.subtitleTracks, sourceURL: sourceURL) {
                let id = "s\(subtitleRenditions.count)"
                renditions.append(AirPlayHLSRendition(
                    id: id, kind: .subtitles, windows: windows, maxCachedSegments: 32, maxCachedBytes: 4 << 20
                ) { _ in
                    try AirPlaySubtitleSegmentGenerator(track: track, sourceURL: sourceURL, origin: lower)
                })
                subtitleRenditions.append(AirPlayHLSSubtitleRendition(
                    id: id, trackID: track.info.id, language: languageTag(track.info.language),
                    name: subtitleName(track.info, taken: subtitleRenditions.map(\.name)),
                    isDefault: track.isSelected && !subtitleRenditions.contains(where: \.isDefault),
                    isForced: track.info.isForced, isHearingImpaired: track.info.isHearingImpaired))
                playlists[id] = Data(AirPlayPlaylistBuilder.subtitlePlaylist(id: id, durations: durations).utf8)
            }

            let info = AirPlayHLSStreamInfo(
                videoVariants: videoVariants, audioRenditions: audioRenditions,
                subtitleRenditions: subtitleRenditions)
            let stream = AirPlayHLSStream(
                info: info, iFrameVariants: iFrameVariants, renditions: renditions, mediaPlaylists: playlists,
                windows: windows, initialTime: initialTime, videoKey: key)
            logger.info("AirPlay HLS: \(info.summary, privacy: .public)")
            do {
                try primeFault?()
                try await stream.prime(index: firstIndex, warmsFallback: configuration.warmsEncodedFallback)
            } catch {
                // Outer catch releases each rendition's claim once; stopping here would double-release and could stop a rendition shared with the previous stream.
                await stream.cancelBackgroundWork()
                throw error
            }
            await stream.startIdleMonitor()
            return stream
        } catch {
            for rendition in renditions { await rendition.release() }
            throw error
        }
    }

    /// I-frame variant of `video`; rates assume a keyframe is about ten average pictures.
    private static func iFrameVariant(
        id: String, video: AirPlayHLSVideoVariant, durations: [Double]
    ) -> AirPlayPlaylistBuilder.IFrameVariant {
        let frameRate = max(1, video.frameRate)
        let shortest = max(0.5, durations.min() ?? 1)
        let mean = max(0.5, durations.reduce(0, +) / Double(max(1, durations.count)))
        func rate(_ bitrate: Int, over duration: Double) -> Int {
            max(64_000, Int(Double(bitrate) * 10 / frameRate / duration))
        }
        return .init(
            id: id, video: video,
            bandwidth: rate(video.bandwidth, over: shortest),
            averageBandwidth: rate(video.averageBandwidth, over: mean))
    }

    /// Text tracks buildable without reading the whole file: sidecars with cues in memory, and indexed embedded tracks.
    private static func offeredSubtitleTracks(_ tracks: [AirPlaySubtitleTrack], sourceURL: URL) -> [AirPlaySubtitleTrack] {
        let candidates = tracks.filter { !$0.info.isBitmap }
        guard candidates.contains(where: { $0.cues == nil }) else { return candidates }
        let demuxer = try? NativeMatroskaDemuxing.makeDemuxer(url: sourceURL)
        return candidates.filter { track in
            if let cues = track.cues { return !cues.isEmpty }
            guard demuxer?.isSubtitleStreamIndexed(Int32(track.info.streamIndex)) == true else {
                logger.info("AirPlay HLS: subtitle stream \(track.info.streamIndex) isn't indexed; not offered")
                return false
            }
            return true
        }
    }

    /// `NAME`, shown in the receiver's subtitle menu: unique among `taken`.
    private static func subtitleName(_ info: SubtitleTrackInfo, taken: [String]) -> String {
        let language = languageTag(info.language).flatMap {
            Locale(identifier: "en_GB").localizedString(forLanguageCode: $0)
        }
        // An embedded track's title names it best; a sidecar's is its file name.
        let candidates = info.sourceURL == nil ? [info.title, language] : [language, info.title]
        var base = candidates.compactMap { $0?.isEmpty == false ? $0 : nil }.first ?? "Subtitles"
        if info.isForced, !base.localizedCaseInsensitiveContains("forced") { base += " (Forced)" }
        if info.isHearingImpaired, !base.localizedCaseInsensitiveContains("SDH") { base += " (SDH)" }
        var name = base
        var number = 2
        while taken.contains(name) {
            name = "\(base) \(number)"
            number += 1
        }
        return name
    }

    /// EXTINF for copied video cut at `windows`' keyframes: runs from each segment's earliest picture (open-GOP leading pictures precede the keyframe) to the next segment's (validator 535024); audio/subtitles keep `windows`' durations.
    static func copiedVideoDurations(_ windows: [AirPlaySegmentWindow], url: URL, streamIndex: Int) -> [Double] {
        guard windows.count > 1 else { return windows.map(\.duration) }
        let boundaries = windows.dropFirst().map { NSNumber(value: $0.start) }
        let earliest = FFmpegMuxer.earliestPresentationTimes(
            for: url, streamIndex: Int32(streamIndex), keyframeTimes: boundaries).map(\.doubleValue)
        let starts = [windows[0].start] + earliest
        return windows.indices.map { index in
            let end = index + 1 < starts.count ? starts[index + 1] : windows[index].end
            return max(0.001, end - starts[index])
        }
    }

    /// Audio's first packet from `start` is more than a quarter second late or missing from the first five seconds.
    private static func audioStartsLate(url: URL, streamIndex: Int, at start: Double) -> Bool {
        let first = FFmpegMuxer.firstPacketTime(for: url, streamIndex: Int32(streamIndex), startTime: start, limit: 5)
        return first < 0 || first > start + 0.25
    }

    /// RFC 5646 tag for a container's ISO 639 code; nil when it names no language.
    private static func languageTag(_ code: String?) -> String? {
        guard let code, !code.isEmpty, code.lowercased() != "und" else { return nil }
        return Locale.LanguageCode(code).identifier(.alpha2) ?? code
    }

    /// `NAME` in the audio menu, identical across audio groups: RFC 8216 §4.3.4.1.1 requires matching attributes,
    /// and Apple's web AirPlay receiver loads no audio when names differ.
    private static func renditionName(_ audio: AirPlaySourceFacts.Audio?) -> String {
        let language = audio?.language.flatMap(languageTag).flatMap {
            Locale(identifier: "en_GB").localizedString(forLanguageCode: $0)
        }
        return [audio?.title, language].compactMap { $0?.isEmpty == false ? $0 : nil }.first ?? "Audio"
    }

    /// Builds the first segment of the first video variant and audio rendition; `warmsFallback` also starts warming the first re-encode.
    private func prime(index: Int, warmsFallback: Bool) async throws {
        if warmsFallback { startFallbackWarmUp(index: index) }
        let video = renditions[info.primary.id]
        let audio = info.audioRenditions.first.flatMap { renditions[$0.id] }
        async let primedVideo: Void = video?.prime(index: index) ?? ()
        async let primedAudio: Void = audio?.prime(index: index) ?? ()
        _ = try await (primedVideo, primedAudio)
    }

    /// With a stream copy first, warms the first re-encoded variant's segment in the background so receivers rejecting the copy
    /// don't stall into stepping down; uncalled variants shut down when idle.
    private func startFallbackWarmUp(index: Int) {
        guard fallbackWarmUp == nil, info.primary.isStreamCopy,
              let fallback = info.videoVariants.first(where: { !$0.isStreamCopy }),
              let rendition = renditions[fallback.id]
        else { return }
        fallbackWarmUp = Task {
            let start = ContinuousClock.now
            do {
                try await rendition.prime(index: index)
                Self.logger.info("AirPlay HLS warmed \(fallback.id, privacy: .public) in \(start.duration(to: .now), privacy: .public)")
            } catch {
                Self.logger.info("AirPlay HLS warm-up of \(fallback.id, privacy: .public) ended: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Settings video renditions depend on: equal keys and windows mean the same variants, segments and stills.
    struct VideoKey: Equatable {
        let sourceURL: URL
        let editRange: ClosedRange<Double>?
        let videoStreamIndex: Int
        let picture: VideoPictureAdjustments
        let geometry: VideoGeometryOverrides
        let segmentDuration: Double
        let hardware: HardwareCodecs
        let forceReencode: Bool
        let ladder: AirPlayLadder

        init(_ configuration: AirPlayStreamConfiguration) {
            ladder = configuration.ladder
            sourceURL = configuration.sourceURL
            editRange = configuration.editRange
            videoStreamIndex = configuration.videoStreamIndex
            picture = configuration.picture
            geometry = configuration.geometry
            segmentDuration = configuration.segmentDuration
            hardware = configuration.hardware
            forceReencode = configuration.forceReencode
        }
    }

    /// Video and stills renditions, variants and playlists shared with a replacing stream.
    struct SharedVideo {
        let renditions: [AirPlayHLSRendition]
        let videoVariants: [AirPlayHLSVideoVariant]
        let iFrameVariants: [AirPlayPlaylistBuilder.IFrameVariant]
        let playlists: [String: Data]
    }

    /// This stream's video for a replacement with equal `key` and `windows`, each rendition claimed for it; nil otherwise.
    /// Both streams serve the renditions until each releases its claim.
    func sharedVideo(for key: VideoKey, windows: [AirPlaySegmentWindow]) async -> SharedVideo? {
        guard key == videoKey, windows == self.windows else { return nil }
        let shared = order.compactMap { renditions[$0] }.filter { $0.kind == .video || $0.kind == .iFrames }
        var claimed: [AirPlayHLSRendition] = []
        for rendition in shared {
            guard await rendition.retain() else {
                for taken in claimed { await taken.release() }
                return nil
            }
            claimed.append(rendition)
        }
        return SharedVideo(
            renditions: claimed, videoVariants: info.videoVariants, iFrameVariants: iFrameVariants,
            playlists: mediaPlaylists.filter { id, _ in claimed.contains { $0.id == id } })
    }

    private func startIdleMonitor() {
        idleMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await self?.suspendIdleRenditions()
            }
        }
    }

    /// Shuts down renditions idle past their timeout: short if replaced, long if still the active video/audio.
    func suspendIdleRenditions(
        replacedAfter replaced: Duration = replacedIdleTimeout, activeAfter active: Duration = activeIdleTimeout
    ) async {
        for id in order {
            guard let rendition = renditions[id] else { continue }
            await rendition.suspendIfIdle(for: isInUse(rendition) ? active : replaced)
        }
    }

    /// Whether `rendition` is the active video variant or audio rendition.
    private func isInUse(_ rendition: AirPlayHLSRendition) -> Bool {
        switch rendition.kind {
        case .video: rendition.id == activeVideoID
        case .audio: rendition.id == activeAudioID
        case .iFrames, .subtitles: false
        }
    }

    // MARK: - Serving

    func body(for resource: String, userAgent: String?, baseURL: URL) async throws -> AirPlayDataBody? {
        let playlistType = AirPlayDataBody.playlistContentType
        if resource == entryResource {
            Self.logger.info("AirPlay HLS master.m3u8 ua=\(userAgent ?? "none", privacy: .public)")
            if multivariantPlaylist?.baseURL != baseURL {
                let text = AirPlayPlaylistBuilder.multivariantPlaylist(
                    info: info, iFrameVariants: iFrameVariants, baseURL: baseURL)
                multivariantPlaylist = (baseURL, Data(text.utf8))
            }
            return AirPlayDataBody(data: multivariantPlaylist?.data ?? Data(), contentType: playlistType)
        }
        if resource.hasSuffix(".m3u8") {
            return mediaPlaylists[String(resource.dropLast(5))].map {
                AirPlayDataBody(data: $0, contentType: playlistType)
            }
        }
        let parts = resource.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let rendition = renditions[parts[0]] else { return nil }
        if rendition.kind == .subtitles {
            // Fetched alongside/ahead of video, so they don't move playbackTime.
            guard parts[1].hasPrefix("seg_"), parts[1].hasSuffix(".vtt"),
                  let index = Int(parts[1].dropFirst(4).dropLast(4)) else { return nil }
            return AirPlayDataBody(data: try await rendition.segment(index: index), contentType: "text/vtt")
        }
        let contentType = rendition.kind == .audio ? "audio/mp4" : "video/mp4"
        if parts[1] == "init.mp4" {
            let data = try await rendition.initSegment(hintTime: playbackTime)
            return AirPlayDataBody(data: data, contentType: contentType)
        }
        guard parts[1].hasPrefix("seg_"), parts[1].hasSuffix(".m4s"),
              let index = Int(parts[1].dropFirst(4).dropLast(4)) else { return nil }
        if rendition.kind != .iFrames, windows.indices.contains(index) {
            playbackTime = windows[index].start
            if rendition.kind == .video, activeVideoID != rendition.id {
                Self.logger.info("AirPlay HLS client switched to \(rendition.id, privacy: .public)")
                activeVideoID = rendition.id
            } else if rendition.kind == .audio, activeAudioID != rendition.id {
                Self.logger.info("AirPlay HLS client switched audio to \(rendition.id, privacy: .public)")
                activeAudioID = rendition.id
            }
        }
        return AirPlayDataBody(data: try await rendition.segment(index: index), contentType: contentType)
    }

    func diagnostics() async -> AirPlayDiagnostics {
        var all: [AirPlayRenditionDiagnostics] = []
        for id in order {
            guard let rendition = renditions[id] else { continue }
            var diagnostics = await rendition.diagnostics()
            let timeout = isInUse(rendition) ? Self.activeIdleTimeout : Self.replacedIdleTimeout
            diagnostics.idleShutdownSeconds = Double(timeout / .milliseconds(1)) / 1000
            all.append(diagnostics)
        }
        let active = all.first { $0.id == activeVideoID }
        return AirPlayDiagnostics(
            stream: info, segments: active?.segments,
            renditions: all.filter { $0.requests > 0 || $0.isActive }, activeVideoID: activeVideoID,
            activeAudioID: activeAudioID)
    }

    /// Ends the idle monitor and the fallback warm-up, leaving the renditions' claims held.
    fileprivate func cancelBackgroundWork() {
        idleMonitor?.cancel()
        idleMonitor = nil
        fallbackWarmUp?.cancel()
        fallbackWarmUp = nil
    }

    func stop() async {
        guard !isStopped else { return }
        isStopped = true
        cancelBackgroundWork()
        for rendition in renditions.values {
            await rendition.release()
        }
    }
}
