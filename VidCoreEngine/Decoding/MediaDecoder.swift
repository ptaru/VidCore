import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import MediaCore
import os


/// Sendable: FFmpeg state lives in `DemuxerActor` and `DecoderActor`; mutable properties use
/// `stateLock` (`withLock`) or the decode counter lock; init-only properties are `let`.
public final class MediaDecoder: @unchecked Sendable {
    let demuxerActor: DemuxerActor
    let videoDecoderActor: DecoderActor?
    /// Audio decoder, replaced on track change, guarded by `stateLock`.
    private var _decoderActor: DecoderActor?
    var decoderActor: DecoderActor? {
        get { withLock { _decoderActor } }
        set { withLock { _decoderActor = newValue } }
    }
    private var _reducesLoudSounds = false
    /// Applies AC-3/E-AC-3 DRC, under `stateLock`.
    var reducesLoudSounds: Bool {
        get { withLock { _reducesLoudSounds } }
        set { withLock { _reducesLoudSounds = newValue } }
    }
    /// Format for the selected audio stream when the system decodes it instead of FFmpeg.
    var audioPassthrough: AudioPassthrough?
    /// Decoder configuration of the selected audio stream, for HDMI bitstreaming.
    var audioStreamConfig: [String: Any]?
    /// Separate-file audio replacing container audio, guarded by `stateLock`.
    var externalAudio: ExternalAudioSource?
    /// Seconds added to the external audio's timestamps to place them on the video's timeline.
    var externalAudioOffset: Double = 0

    let rationalFrameDuration: (num: Int64, den: Int32)?

    let subtitleFonts: [FFmpegFontAttachment]
    var subtitleDecoders: [Int: SubtitleTrackDecoder] = [:]

    public struct DiscTitle: Identifiable, Sendable {
        public let id: String
        public let duration: Double
        public let titleName: String
        public let angle: Int
    }

    public let discTitles: [DiscTitle]
    public let selectedTitleID: String?
    public let supportsDiscMenu: Bool
    public let discStreamsByPID: [Int: Int]
    let url: URL
    let supportsSeeking: Bool

    var isClosed = false

    // MARK: - Synchronization Helpers

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    func performUnderLock(_ body: () -> Void) {
        stateLock.lock()
        body()
        stateLock.unlock()
    }

    func checkIsClosed() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isClosed
    }

    func setClosed() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isClosed else { return false }
        isClosed = true
        return true
    }

    let stateLock = NSLock()
    var seekPresentationFloor: Double?
    var seekAudioFloor: Double?
    var pendingSeekVideoFrames: [VideoFrame] = []
    var pendingSeekPackets: [FFmpegDemuxerPacket] = []
    var pendingSeekPacketIndex: Int = 0
    var isSeeking = false
    var lastSeekBreakdown: SeekDecoderBreakdown?

    /// Upper-case container tags for the audio player, read before actor hand-off.
    public let audioTags: [String: String]
    public let videoInfo: VideoInfo
    /// `--software-conversion` turns direct software pictures off for comparison runs.
    static let directSoftwarePicturesDefault =
        !ProcessInfo.processInfo.arguments.contains("--software-conversion")
    struct DecodeCounts: Sendable {
        var total = 0
        var directSoftware = 0
        var metalAV1Grain = 0
    }

    private let decodedVideoFrames = OSAllocatedUnfairLock(initialState: DecodeCounts())
    var decodeCounts: DecodeCounts { decodedVideoFrames.withLock { $0 } }
    let softwareStatistics: SoftwareDecodeStatistics?
    var softwareDecode: SoftwareDecodeSummary {
        softwareStatistics.map { SoftwareDecodeSummary($0.snapshot()) } ?? SoftwareDecodeSummary()
    }

    func recordDecodedVideoFrame(_ pixels: CVPixelBuffer) {
        let direct = CVBufferHasAttachment(pixels, "VidCoreSoftwareLease" as CFString)
        let grained = direct && CVBufferHasAttachment(pixels, "VidCoreMetalAV1Grain" as CFString)
        decodedVideoFrames.withLock {
            $0.total += 1
            if direct { $0.directSoftware += 1 }
            if grained { $0.metalAV1Grain += 1 }
        }
    }
    public let chapters: [MediaChapter]
    public let selectedVideoStreamIndex: Int

    /// `hardware` nil uses the app's playback choices.
    public convenience init(url: URL, hardware: HardwareCodecs? = nil) throws {
        try self.init(url: url, videoStreamIndex: -1, hardware: hardware)
    }

    public convenience init(url: URL, videoStreamIndex: Int, titleID: String? = nil, hardware: HardwareCodecs? = nil) throws {
        try self.init(url: url, videoStreamIndex: videoStreamIndex, presentation: .original, titleID: titleID, hardware: hardware)
    }

    init(
        url: URL, videoStreamIndex: Int, presentation: VideoTrackInfo.Presentation = .original,
        titleID: String? = nil, hardware: HardwareCodecs? = nil, nativePlanarPlayback: Bool = false,
        directSoftwarePictures: Bool = MediaDecoder.directSoftwarePicturesDefault
    ) throws {
        self.url = url

        let (demuxer, demuxerSummary) = try NativeDemuxing.makeDemuxerWithSummary(
            url: url, videoStreamIndex: Int32(videoStreamIndex), titleID: titleID)
        self.discTitles = demuxer.discTitles.map {
            DiscTitle(id: $0.identifier, duration: $0.duration, titleName: $0.titleName, angle: $0.angle)
        }
        self.selectedTitleID = demuxer.selectedTitleID
        self.supportsDiscMenu = demuxer.supportsDiscMenu
        self.discStreamsByPID = Dictionary(uniqueKeysWithValues: demuxer.streamIndicesByTransportPID().map {
            ($0.key.intValue, $0.value.intValue)
        })
        self.selectedVideoStreamIndex = Int(demuxer.videoStreamIndex)
        self.audioTags = demuxer.videoStreamIndex < 0 ? demuxer.getContainerMetadata() : [:]
        guard let info = demuxer.getVideoInfo() else {
            throw NSError(
                domain: "MediaDecoder", code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to get media info"])
        }

        supportsSeeking = url.isFileURL || info.networkSeekable
        self.chapters = demuxer.getChapters().map {
            MediaChapter(id: $0.chapterID, startTime: $0.startTime, title: $0.title)
        }.sorted { $0.startTime < $1.startTime }

        self.demuxerActor = DemuxerActor(demuxer: demuxer)
        self.rationalFrameDuration = Self.matchRationalFrameDuration(
            frameRate: info.frameRate,
            timeBaseNum: demuxer.timeBaseNum,
            timeBaseDen: demuxer.timeBaseDen
        )

        var finalDecoderName = info.codecName
        var finalDecoderDescription = "Unknown"
        var finalIsHardwareAccelerated = false

        // Separate video and audio actors so audio decode does not serialise behind video.
        var createdVideoDecoder: FFmpegDecoder?
        var createdAudioDecoder: FFmpegDecoder?
        if let fullConfig = demuxer.getDecoderConfig() {
            if fullConfig["videoCodecId"] != nil {
                var videoConfig = fullConfig.filter { key, _ in
                    !key.hasPrefix("audio") && !key.hasPrefix("subtitle")
                }
                videoConfig["nativePlanarPlayback"] = nativePlanarPlayback
                videoConfig["directSoftwarePictures"] = directSoftwarePictures
                videoConfig["usesBaseLayer"] = presentation == .baseLayer
                videoConfig["usesMELCompatibility"] = presentation == .melCompatibility
                videoConfig["preferHDR10Plus"] = presentation == .hdr10Plus
                videoConfig["hardwareDecodeCodecs"] =
                    (hardware ?? .preferences(forExport: false)).decoderConfiguration
                createdVideoDecoder = try FFmpegDecoder(demuxerConfig: videoConfig)
                if let decoder = createdVideoDecoder,
                    let decoderInfo = decoder.getVideoInfo()
                {
                    finalDecoderName = decoderInfo.decoderName
                    finalDecoderDescription = decoderInfo.decoderDescription
                    finalIsHardwareAccelerated = decoderInfo.isHardwareAccelerated
                }
            }

            audioPassthrough = Self.makeAudioPassthrough(config: fullConfig)
            audioStreamConfig = fullConfig["audioCodecId"] != nil
                ? fullConfig.filter { $0.key.hasPrefix("audio") } : nil
            if fullConfig["audioCodecId"] != nil {
                let audioConfig = fullConfig.filter { key, _ in
                    key != "videoCodecId" && !key.hasPrefix("subtitle")
                }
                createdAudioDecoder = try? FFmpegDecoder(demuxerConfig: audioConfig)
            }
        }

        self.softwareStatistics = createdVideoDecoder?.softwareStatistics
        if let videoDec = createdVideoDecoder {
            self.videoDecoderActor = DecoderActor(decoder: videoDec)
        } else {
            self.videoDecoderActor = nil
        }

        if let dec = createdAudioDecoder {
            self._decoderActor = DecoderActor(decoder: dec)
        } else {
            self._decoderActor = nil
        }

        let audioTracks: [AudioTrackInfo] =
            demuxer.getAudioTracks()?.map { track in
                AudioTrackInfo(
                    streamIndex: Int(track.streamIndex),
                    language: track.language,
                    title: track.title,
                    codecName: track.codecName,
                    sampleRate: Int(track.sampleRate),
                    channels: Int(track.channels),
                    isDefault: track.isDefault,
                    hasJointObjectCoding: track.hasJointObjectCoding,
                    signalsSBRImplicitly: AirPlayAACSignalling.signalsSBRImplicitly(track)
                )
            } ?? []

        let subtitleTracks: [SubtitleTrackInfo] =
            demuxer.getSubtitleTracks()?.map { track in
                SubtitleTrackInfo(
                    streamIndex: Int(track.streamIndex),
                    language: track.language,
                    title: track.title,
                    codecName: track.codecName,
                    isDefault: track.isDefault,
                    isBitmap: track.isBitmap,
                    isForced: track.isForced,
                    isHearingImpaired: track.isHearingImpaired
                )
            } ?? []

        self.videoInfo = VideoInfo(
            width: Int(info.width),
            height: Int(info.height),
            frameRate: info.frameRate,
            duration: info.duration,
            containerName: info.formatName,
            codecName: info.codecName,
            isHardwareAccelerated: finalIsHardwareAccelerated,
            isHDR: info.isHDR,
            colorPrimaries: Int(info.colorPrimaries),
            colorTransfer: Int(info.colorTransfer),
            colorSpace: Int(info.colorSpace),
            colorRange: Int(info.colorRange),
            chromaLocation: Int(info.chromaLocation),
            bitsPerComponent: Int(info.bitsPerComponent),
            isDolbyVision: info.isDolbyVision,
            doviProfile: info.isDolbyVision ? Int(info.doviProfile) : nil,
            doviCompatibilityID: info.isDolbyVision ? Int(info.doviCompatibilityID) : nil,
            isInterlaced: info.isInterlaced,
            maxContentLightLevel: info.maxContentLightLevel > 0
                ? UInt(info.maxContentLightLevel) : nil,
            maxFrameAverageLightLevel: info.maxFrameAverageLightLevel > 0
                ? UInt(info.maxFrameAverageLightLevel) : nil,
            masteringDisplayMaxLuminance: info.masteringDisplayMaxLuminance > 0
                ? Float(info.masteringDisplayMaxLuminance) : nil,
            masteringDisplayMinLuminance: info.masteringDisplayMinLuminance > 0
                ? Float(info.masteringDisplayMinLuminance) : nil,
            audioCodecName: info.audioCodecName,
            audioSampleRate: info.audioSampleRate > 0 ? Int(info.audioSampleRate) : nil,
            audioChannels: info.audioChannels > 0 ? Int(info.audioChannels) : nil,
            audioTracks: audioTracks,
            subtitleTracks: subtitleTracks,
            sampleAspectRatioNum: Int(info.sampleAspectRatioNum),
            sampleAspectRatioDen: Int(info.sampleAspectRatioDen),
            decoderName: finalDecoderName,
            decoderDescription: finalDecoderDescription,
            didSynthesizeExtradata: demuxer.didSynthesizeExtradata,
            nominalVideoBitRate: info.videoBitRate > 0 ? Int(info.videoBitRate) : nil,
            nominalAudioBitRate: info.audioBitRate > 0 ? Int(info.audioBitRate) : nil,
            nominalContainerBitRate: info.containerBitRate > 0 ? Int(info.containerBitRate) : nil,
            displayTransform: info.displayTransform,
            videoTracks: demuxer.getVideoTracks().map {
                VideoTrackInfo(streamIndex: Int($0.streamIndex), title: $0.title,
                    codecName: $0.codecName, width: Int($0.width), height: Int($0.height),
                    doviProfile: Int($0.doviProfile), doviCompatibilityID: Int($0.doviCompatibilityID))
            },
            demuxer: demuxerSummary
        )

        self.subtitleFonts = demuxer.getFontAttachments()
        let selectedSubtitleIndex = demuxer.selectedSubtitleStreamIndex()
        if let track = subtitleTracks.first(where: { $0.streamIndex == selectedSubtitleIndex }),
            let config = demuxer.getSubtitleDecoderConfig(forStream: selectedSubtitleIndex),
            let subtitleDecoder = try? SubtitleTrackDecoder(
                track: track, config: DecoderConfiguration(config), videoInfo: videoInfo, fonts: subtitleFonts)
        {
            subtitleDecoders[track.streamIndex] = subtitleDecoder
        } else if selectedSubtitleIndex >= 0 {
            _ = demuxer.selectSubtitleStream(-1)
        }
    }

    deinit {
    }

    #if DEBUG
    public func activeDecodePath() async -> String {
        await videoDecoderActor?.activeDecodePath() ?? "none"
    }
    #endif

    public func close() {
        guard setClosed() else { return }

        performUnderLock {
            self.isSeeking = false
            self.pendingSeekPackets.removeAll()
            self.pendingSeekVideoFrames.removeAll()
            self.pendingSeekPacketIndex = 0
            self.subtitleDecoders.removeAll()
        }
        let external = withLock { () -> ExternalAudioSource? in
            defer { externalAudio = nil }
            return externalAudio
        }

        demuxerActor.requestAbortIO()
        Task {
            await videoDecoderActor?.close()
            await decoderActor?.close()
            await demuxerActor.close()
            await external?.close()
        }
    }

    // MARK: - I/O Cancellation

    public func requestDemuxAbort() {
        demuxerActor.requestAbortIO()
    }

    public func clearDemuxAbort() {
        demuxerActor.clearAbortIO()
    }

    // MARK: - Parallel Demux/Decode API

    /// Decodes the opening preview without consuming audio or subtitle packets for playback.
    func primeFirstVideoFrame() async throws -> VideoFrame? {
        var retained: [FFmpegDemuxerPacket] = []
        var videoFrames: [VideoFrame] = []
        while let packet = try await demuxNextPacket() {
            if packet.isVideo {
                for case .video(let frame) in await decodePacket(packet) {
                    videoFrames.append(frame)
                }
                if !videoFrames.isEmpty { break }
            } else {
                retained.append(packet)
            }
        }
        if videoFrames.isEmpty {
            await flushMediaDecoder()
            if let frame = await drainVideoFrame() {
                videoFrames.append(frame)
            }
        }
        try Task.checkCancellation()
        withLock {
            pendingSeekPackets = retained
            pendingSeekPacketIndex = 0
            pendingSeekVideoFrames = Array(videoFrames.dropFirst())
        }
        return videoFrames.first
    }

    /// Reads a selected packet. A nil result means end of input or a closed decoder.
    public func demuxNextPacket() async throws -> FFmpegDemuxerPacket? {
        try Task.checkCancellation()
        let (canRead, retained): (Bool, FFmpegDemuxerPacket?) = withLock {
            guard !isClosed && !isSeeking else { return (false, nil) }
            guard pendingSeekPacketIndex < pendingSeekPackets.count else { return (true, nil) }
            let packet = pendingSeekPackets[pendingSeekPacketIndex]
            pendingSeekPacketIndex += 1
            if pendingSeekPacketIndex == pendingSeekPackets.count {
                pendingSeekPackets.removeAll()
                pendingSeekPacketIndex = 0
            }
            return (true, packet)
        }
        guard canRead else { return nil }
        if let retained { return retained }
        return try await demuxerActor.demuxNextPacket()
    }

    /// Reads a batch of selected packets. An empty array means end of input or a closed/seeking decoder.
    public func demuxNextPackets(maxCount: Int = 32) async throws -> [FFmpegDemuxerPacket] {
        try Task.checkCancellation()
        guard maxCount > 0 else { return [] }
        let (canRead, retained): (Bool, [FFmpegDemuxerPacket]) = withLock {
            guard !isClosed && !isSeeking else { return (false, []) }
            guard pendingSeekPacketIndex < pendingSeekPackets.count else { return (true, []) }
            var slice: [FFmpegDemuxerPacket] = []
            slice.reserveCapacity(min(maxCount, pendingSeekPackets.count - pendingSeekPacketIndex))
            while pendingSeekPacketIndex < pendingSeekPackets.count && slice.count < maxCount {
                let packet = pendingSeekPackets[pendingSeekPacketIndex]
                pendingSeekPacketIndex += 1
                slice.append(packet)
                if packet.isVideo || packet.isSubtitle {
                    break
                }
            }
            if pendingSeekPacketIndex == pendingSeekPackets.count {
                pendingSeekPackets.removeAll()
                pendingSeekPacketIndex = 0
            }
            return (true, slice)
        }
        guard canRead else { return [] }
        if !retained.isEmpty { return retained }
        return try await demuxerActor.demuxNextPackets(maxCount: maxCount)
    }

    /// The format the system renderer decodes the selected audio stream in, once one is resolved.
    var compressedAudioFormat: CompressedAudioFormat? {
        withLock { audioPassthrough?.format }
    }

    /// Resolves the system format from the first access unit; nil means decode with FFmpeg.
    func compressedAudioFormat(for packets: [FFmpegDemuxerPacket]) -> CompressedAudioFormat? {
        guard let passthrough = withLock({ audioPassthrough }) else { return nil }
        if let format = passthrough.format { return format }
        guard let packet = packets.first(where: { $0.size > 0 }) else { return nil }
        let format = Self.makeCompressedAudioFormat(passthrough, accessUnit: packet.data)
        if let format, format.isAtmos {
            // Register the Atmos decoder while the video primes; the renderer waits only if needed.
            let samples = compressedAudioPackets(Array(packets.prefix(8)), format: format)
                .compactMap { format.makeSampleBuffer($0) }
            AtmosDecoderActivation.start(using: samples)
        }
        performUnderLock {
            if audioPassthrough?.streamIndex == passthrough.streamIndex {
                audioPassthrough = format.map { passthrough.resolved($0) }
            }
        }
        return format
    }

    /// The selected stream as a bitstream source, if a receiver could take it untouched.
    func bitstreamSource(for packets: [FFmpegDemuxerPacket]) -> BitstreamSource? {
        guard let config = withLock({ audioStreamConfig }),
            let codec = config["audioCodecName"] as? String, BitstreamSource.codecs.contains(codec)
        else { return nil }
        var isAtmos = false
        if codec == "eac3", let packet = packets.first(where: { $0.size > 0 }) {
            isAtmos = EAC3.syncFrame(packet.data)?.complexityIndex != nil
        }
        return BitstreamSource(
            streamIndex: (config["audioStreamIndex"] as? NSNumber)?.intValue ?? -1,
            codecName: codec, isAtmos: isAtmos, config: config)
    }

    /// Drops packets that end before a seek target. Bitstreams cannot be trimmed inside a packet.
    func bitstreamPackets(_ packets: [FFmpegDemuxerPacket]) -> [FFmpegDemuxerPacket] {
        let audible = packets.filter { !$0.isDiscarded }
        guard let floor = withLock({ seekAudioFloor }) else { return audible }
        return audible.filter { packet in
            !packet.presentationTime.isFinite
                || packet.presentationTime + max(0, packet.durationSeconds) > floor
        }
    }

    func compressedAudioPackets(
        _ packets: [FFmpegDemuxerPacket], format: CompressedAudioFormat
    ) -> [CompressedAudioPacket] {
        let floor = withLock { seekAudioFloor }
        let rate = format.sampleRate
        return packets.compactMap { packet in
            let time = packet.presentationTime
            guard time.isFinite, packet.size > 0 else { return nil }
            let measured = packet.durationSeconds > 0 ? Int((packet.durationSeconds * rate).rounded()) : 0
            let frames = measured > 0 ? measured : format.framesPerPacket
            var trim = Int(packet.leadingTrimSamples)
            if let floor, time < floor {
                trim = max(trim, Int(((floor - time) * rate).rounded(.up)))
            }
            let endTrim = Int(packet.trailingTrimSamples)
            guard !packet.isDiscarded, trim + endTrim < frames else { return nil }
            return CompressedAudioPacket(
                packet: packet, presentationTime: time, frameCount: frames, trimFrames: trim,
                endTrimFrames: endTrim)
        }
    }

    struct AudioPassthrough {
        let streamIndex: Int
        let sampleRate: Double
        let channels: UInt32
        let extradata: Data?
        var format: CompressedAudioFormat?

        func resolved(_ format: CompressedAudioFormat) -> AudioPassthrough {
            var copy = self
            copy.format = format
            return copy
        }
    }

    /// Sends E-AC-3 untouched so Atmos (JOC) reaches spatial renderer; PLAYER_DISABLE_AUDIO_PASSTHROUGH=1 falls back.
    static func makeAudioPassthrough(config: [String: Any]) -> AudioPassthrough? {
        let disabled = ProcessInfo.processInfo.environment["PLAYER_DISABLE_AUDIO_PASSTHROUGH"] ?? "0"
        guard disabled != "1", disabled.lowercased() != "true",
            config["audioCodecName"] as? String == "eac3",
            let sampleRate = (config["audioSampleRate"] as? NSNumber)?.doubleValue, sampleRate > 0
        else { return nil }
        return AudioPassthrough(
            streamIndex: (config["audioStreamIndex"] as? NSNumber)?.intValue ?? -1,
            sampleRate: sampleRate,
            channels: (config["audioChannels"] as? NSNumber)?.uint32Value ?? 0,
            extradata: (config["audioExtradata"] as? Data).flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Core Audio needs full `dec3` box cookie for JOC; rebuild from first AU when Matroska has none.
    static func makeCompressedAudioFormat(
        _ passthrough: AudioPassthrough, accessUnit: Data
    ) -> CompressedAudioFormat? {
        // MP4 extradata is the bare `dec3` payload; Core Audio wants the whole box.
        guard let payload = passthrough.extradata ?? EAC3.dec3Payload(accessUnit: accessUnit),
            let format = EAC3AudioFormat(
                sampleRate: passthrough.sampleRate, channels: passthrough.channels,
                dec3Box: EAC3.dec3Box(payload))
        else { return nil }
        return CompressedAudioFormat(
            description: format.description, sampleRate: passthrough.sampleRate,
            framesPerPacket: 1536, isAtmos: format.isAtmos)
    }

    public func decodeAudioPackets(_ packets: [FFmpegDemuxerPacket]) async -> [(AVAudioPCMBuffer, Double)] {
        guard !checkIsClosed(), !packets.isEmpty, let decoderActor = self.decoderActor else {
            return []
        }
        guard let audioFrames = await decoderActor.decodeAudioPackets(packets, reducingLoudSounds: reducesLoudSounds) else {
            return []
        }
        var results: [(AVAudioPCMBuffer, Double)] = []
        results.reserveCapacity(audioFrames.count)
        for frame in audioFrames {
            if let audio = audioForPresentation(frame) {
                results.append(audio)
            }
        }
        return results
    }

    /// Decoded frames; empty when the decoder is closed or produced none.
    public func decodePacket(_ packet: FFmpegDemuxerPacket) async -> [DecodedFrame] {
        if checkIsClosed() {
            return []
        }

        var results: [DecodedFrame] = []

        if packet.isVideo {
            let presentationFloor = withLock { seekPresentationFloor }
            if let videoDecoderActor,
                let ffmpegFrames = await videoDecoderActor.decodeVideoPacket(withAllFrames: packet)
            {
                for ffmpegFrame in ffmpegFrames where
                    presentationFloor.map({ ffmpegFrame.presentationTime >= $0 }) ?? true
                {
                    results.append(.video(makeVideoFrame(ffmpegFrame)))
                }
            }
        } else if packet.isAudio {
            if let decoderActor = self.decoderActor,
                let audioFrames = await decoderActor.decodeAudioPacket(
                    withAllFrames: packet, reducingLoudSounds: reducesLoudSounds)
            {
                for frame in audioFrames {
                    if let (buffer, pts) = audioForPresentation(frame) {
                        results.append(.audio(buffer, pts))
                    }
                }
            }
        } else if packet.isSubtitle,
            let decoder = withLock({ subtitleDecoders[Int(packet.streamIndex)] }),
            let frame = await decoder.decode(packet)
        {
            results.append(.subtitle(frame))
        }

        return results
    }

    // MARK: - Decoder Flush/Drain

    /// Call before seeking or when stream continuity breaks to avoid decoding artefacts.
    public func flushMediaDecoder() async {
        async let v: Void? = videoDecoderActor?.flushMediaDecoder()
        async let a: Void? = decoderActor?.flushMediaDecoder()
        _ = await (v, a)
    }

    public func flushAudioDecoder() async {
        await decoderActor?.flushAudioDecoder()
    }

    public func drainVideoFrame() async -> VideoFrame? {
        while let frame = await videoDecoderActor?.drainVideoFrame() {
            let floor = withLock { seekPresentationFloor }
            if floor.map({ frame.presentationTime >= $0 }) ?? true {
                return makeVideoFrame(frame)
            }
        }
        return nil
    }

    func consumePendingSeekVideoFrames() -> [VideoFrame] {
        withLock {
            let frames = pendingSeekVideoFrames
            pendingSeekVideoFrames.removeAll()
            return frames
        }
    }

    public func drainAudioFrame() async -> (AVAudioPCMBuffer, Double)? {
        while let frame = await decoderActor?.drainAudioFrame() {
            if let audio = audioForPresentation(frame) { return audio }
        }
        return nil
    }

    private func audioForPresentation(_ frame: FFmpegAudioFrame) -> (AVAudioPCMBuffer, Double)? {
        let buffer = frame.pcmBuffer
        let time = frame.presentationTime + withLock { externalAudio == nil ? 0 : externalAudioOffset }
        guard let floor = withLock({ seekAudioFloor }), time < floor else {
            return (buffer, time)
        }

        let rate = buffer.format.sampleRate
        let frames = Int(buffer.frameLength)
        let framesBeforeSeek = ((floor - time) * rate).rounded(.up)
        guard framesBeforeSeek < Double(frames) else { return nil }
        let skipped = Int(framesBeforeSeek)
        let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        let offset = skipped * bytesPerFrame
        let remaining = frames - skipped
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            if let data = audioBuffer.mData {
                memmove(data, data.advanced(by: offset), remaining * bytesPerFrame)
            }
        }
        buffer.frameLength = AVAudioFrameCount(remaining)
        return (buffer, time + Double(skipped) / rate)
    }

    // MARK: - Cover Image Extraction

    public func extractCoverImage() async -> Data? {
        return await demuxerActor.extractCoverImage()
    }
}
