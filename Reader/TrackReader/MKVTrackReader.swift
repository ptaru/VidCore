import Foundation
import MediaExtension
import CoreMedia
import AVFoundation
import MKV
import MediaCore
import OSLog

/// Sendable: track model, sample analysis, metrics and format description guarded by `stateLock`; parsed AAC
/// config by `aacConfigLock`; rest set in `init`.
final class MKVTrackReader: NSObject, METrackReader, @unchecked Sendable {
    typealias SampleCoverageTimeline = MKVSampleCoverageTimeline

    private typealias SampleAnalysis = MKVCursorSampleAnalysis

    private struct SampleSetSignature: Equatable {
        let count: Int
        let firstOffset: Int64
        let lastOffset: Int64
        let lastSize: Int
        let firstPTS: Double
        let lastPTS: Double
    }

    typealias CursorCacheSnapshot = MKVCursorCacheSnapshot

    private let stateLock = NSLock()
    private var _cachedSampleAnalysis: SampleAnalysis?
    private var _cachedMKVTrackSampleMetrics: MKVTrackSampleMetrics?
    private var sampleSetSignature: SampleSetSignature = .init(
        count: 0,
        firstOffset: 0,
        lastOffset: 0,
        lastSize: 0,
        firstPTS: 0,
        lastPTS: 0
    )
    private var hasLoggedTimescaleNormalization = false
    private var sampleAnalysis: SampleAnalysis {
        if let cached = _cachedSampleAnalysis, cached.samples.count == trackModel.samples.count {
            return cached
        }
        let newAnalysis = SampleAnalysis(samples: trackModel.samples)
        _cachedSampleAnalysis = newAnalysis
        return newAnalysis
    }

    private var sampleMetrics: MKVTrackSampleMetrics {
        if let cached = _cachedMKVTrackSampleMetrics {
            return cached
        }
        let model = trackModel
        let newMetrics = MKVTrackSampleMetrics(
            mediaType: mediaType,
            frameDurationNanos: model.frameDuration ?? 0,
            samplesPerFrame: model.samplesPerFrame ?? 0,
            samples: model.samples,
            analysis: sampleAnalysis
        )
        _cachedMKVTrackSampleMetrics = newMetrics
        return newMetrics
    }
    private var sampleRevision: Int = 0

    let trackID: CMPersistentTrackID
    let mediaType: CMMediaType
    weak let formatReader: MKVFormatReader?

    private var trackModel: MKVTrackModel
    var modelIndex: Int { withLockedTrackModel { $0.index } }
    var latestTrackModel: MKVTrackModel { withLockedTrackModel { $0 } }
    var samples: [MKVSampleModel] { withLockedTrackModel { $0.samples } }
    var hasNonTrivialFrameReordering: Bool {
        withLockedTrackModel { model in
            guard model.type == .video else { return false }
            // Unknown codec ordering is conservative; zero is a verified depth.
            return model.maxReorderFrames != 0 || model.observedFrameReordering ||
                model.samples.contains { ($0.dts ?? $0.pts) != $0.pts }
        }
    }
    private var _formatDescription: CMFormatDescription?
    /// Built by `loadTrackInfo` and read by cursors on other threads.
    var formatDescription: CMFormatDescription? {
        get { stateLock.withLock { _formatDescription } }
        set { stateLock.withLock { _formatDescription = newValue } }
    }

    var codecName: String { withLockedTrackModel { $0.codec } }
    var extradata: Data? { withLockedTrackModel { $0.effectiveExtradata ?? $0.extradata } }
    var width: Int32 { withLockedTrackModel { $0.width } }
    var height: Int32 { withLockedTrackModel { $0.height } }
    var timescaleValue: Int { withLockedTrackModel { $0.audioSampleClock ?? Self.normalizedTimescale($0.timescale) } }
    var frameDurationValue: Int64 { withLockedTrackModel { $0.frameDuration ?? 0 } }
    var samplesPerFrameValue: Int { withLockedTrackModel { $0.samplesPerFrame ?? 0 } }
    var sampleRateValue: Double { withLockedTrackModel { $0.sampleRate } ?? parsedAACConfig?.outputSampleRate ?? parsedAACConfig?.sampleRate ?? inferredSampleRateValue ?? 48000.0 }
    var channelsValue: UInt32 {
        if let channels = withLockedTrackModel({ $0.channels }), channels > 0 { return UInt32(channels) }
        if let ascChannels = parsedAACConfig?.channelConfiguration, ascChannels > 0 { return UInt32(ascChannels) }
        return 2
    }

    private let aacConfigLock = NSRecursiveLock()
    private var _hasParsedAACConfig = false
    private var _parsedAACConfig: AACAudioSpecificConfig?
    private var parsedAACConfig: AACAudioSpecificConfig? {
        aacConfigLock.lock()
        defer { aacConfigLock.unlock() }
        if _hasParsedAACConfig {
            return _parsedAACConfig
        }
        _hasParsedAACConfig = true
        guard let data = aacMagicCookieData() else { return nil }
        _parsedAACConfig = AACAudioSpecificConfigParser.parse(data)
        return _parsedAACConfig
    }

    init(trackModel: MKVTrackModel, formatReader: MKVFormatReader? = nil, revision: Int) {
        self.trackID = Int32(trackModel.index + 1)
        self.mediaType = trackModel.mediaType
        self.formatReader = formatReader
        self.trackModel = trackModel
        self._cachedSampleAnalysis = nil
        self.sampleRevision = revision
        self.sampleSetSignature = MKVTrackReader.computeSampleSetSignature(trackModel.samples)
        super.init()
        self.trackModel = normalizedTrackModel(trackModel, context: "init")
        self.sampleSetSignature = MKVTrackReader.computeSampleSetSignature(self.trackModel.samples)
    }
    func applyTrackModelUpdate(_ updatedTrackModel: MKVTrackModel, revision: Int) {
        stateLock.lock()
        let normalizedUpdatedTrackModel = normalizedTrackModel(updatedTrackModel, context: "update")
        let incomingSignature = MKVTrackReader.computeSampleSetSignature(normalizedUpdatedTrackModel.samples)
        let samplesChanged = incomingSignature != sampleSetSignature
        trackModel = normalizedUpdatedTrackModel
        if samplesChanged {
            sampleSetSignature = incomingSignature
            _cachedSampleAnalysis = nil
            _cachedMKVTrackSampleMetrics = nil
            sampleRevision = max(sampleRevision, revision)
        } else {
            sampleRevision = max(sampleRevision, revision)
        }
        stateLock.unlock()
        aacConfigLock.lock()
        _hasParsedAACConfig = false
        _parsedAACConfig = nil
        aacConfigLock.unlock()
    }

    private static func normalizedTimescale(_ raw: Int) -> Int {
        max(raw, 1)
    }

    private func normalizedTrackModel(_ incoming: MKVTrackModel, context: String) -> MKVTrackModel {
        var normalized = incoming
        let rawTimescale = normalized.timescale
        let repairedTimescale = Self.normalizedTimescale(rawTimescale)
        if rawTimescale != repairedTimescale {
            if !hasLoggedTimescaleNormalization {
                hasLoggedTimescaleNormalization = true
                MKVIndexingLog.readiness.error(
                    "track.timescale.normalized trackID=\(self.trackID, privacy: .public) modelIndex=\(incoming.index, privacy: .public) context=\(context, privacy: .public) raw=\(rawTimescale, privacy: .public) normalized=\(repairedTimescale, privacy: .public)"
                )
            }
            normalized.timescale = repairedTimescale
        }
        return normalized
    }

    func cursorPreparationState() -> (model: MKVTrackModel, revision: Int) {
        stateLock.lock(); defer { stateLock.unlock() }
        return (trackModel, sampleRevision)
    }

    private static func computeSampleSetSignature(_ samples: [MKVSampleModel]) -> SampleSetSignature {
        guard let first = samples.first, let last = samples.last else {
            return SampleSetSignature(
                count: 0,
                firstOffset: 0,
                lastOffset: 0,
                lastSize: 0,
                firstPTS: 0,
                lastPTS: 0
            )
        }
        return SampleSetSignature(
            count: samples.count,
            firstOffset: first.offset,
            lastOffset: last.offset,
            lastSize: last.size,
            firstPTS: first.pts,
            lastPTS: last.pts
        )
    }

    func cursorCacheSnapshot() -> CursorCacheSnapshot {
        let fullSamples: [MKVSampleModel]
        let cachedAnalysis: SampleAnalysis?
        stateLock.lock()
        fullSamples = trackModel.samples
        cachedAnalysis = _cachedSampleAnalysis.flatMap { $0.samples == fullSamples ? $0 : nil }
        stateLock.unlock()

        let analysis = cachedAnalysis ?? SampleAnalysis(samples: fullSamples)
        stateLock.lock()
        guard trackModel.samples == fullSamples else {
            stateLock.unlock()
            return cursorCacheSnapshot()
        }
        _cachedSampleAnalysis = analysis
        let revision = sampleRevision
        stateLock.unlock()
        return MKVCursorSnapshotBuilder.makeSnapshot(analysis: analysis, revision: revision)
    }

    private func withLockedTrackModel<T>(_ body: (MKVTrackModel) -> T) -> T {
        stateLock.lock()
        let state = trackModel
        stateLock.unlock()
        return body(state)
    }

    private func withLockedMKVTrackSampleMetrics<T>(_ body: (MKVTrackSampleMetrics) -> T) -> T {
        stateLock.lock()
        let metrics = sampleMetrics
        stateLock.unlock()
        return body(metrics)
    }

    private func metadataItem(identifier: AVMetadataIdentifier, stringValue: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = stringValue as NSString
        return item
    }

    private var sampleDurationSeconds: Double {
        withLockedMKVTrackSampleMetrics { $0.sampleDurationSeconds }
    }

    private var inferredSampleRateValue: Double? {
        withLockedMKVTrackSampleMetrics { $0.inferredSampleRate }
    }

    private var isAACTrack: Bool {
        let codec = codecName.uppercased()
        return codec.contains("AAC")
    }

    private var isAC3OrEAC3Track: Bool {
        let codec = codecName.uppercased()
        return codec.contains("AC3") || codec.contains("AC-3") || codec.contains("EAC3") || codec.contains("E-AC-3")
    }

    private func probeEAC3() async -> (frame: EAC3.SyncFrame, accessUnit: Data)? {
        guard isAC3OrEAC3Track else { return nil }
        guard let byteSource = formatReader?.sharedBufferedByteSource else { return nil }
        let localSamples = samples
        let header = (latestTrackModel.strippedHeader ?? Data()).prefix(16 * 1024)
        guard let sample = localSamples.first(where: { $0.size > 0 || !header.isEmpty }) else { return nil }
        // An access unit holds the independent substream and any dependent ones; read all of it.
        let probeLength = min(sample.size, 16 * 1024 - header.count)
        var bytes = header
        if probeLength > 0 {
            guard let stored = try? await byteSource.readData(length: probeLength, from: sample.offset) else { return nil }
            bytes.append(stored)
        }
        guard let syncwordOffset = EAC3.syncwordOffset(in: bytes) else { return nil }
        let accessUnit = Data(bytes.dropFirst(syncwordOffset))
        guard let frame = EAC3.syncFrame(accessUnit) else { return nil }
        return (frame, accessUnit)
    }

    /// From first access unit, or the `dec3` payload some muxers store as E-AC-3 CodecPrivate (no indexed samples yet).
    private func eac3SampleEntry(probe: (frame: EAC3.SyncFrame, accessUnit: Data)?) -> Data? {
        if let probe {
            // The track's codec decides the entry: an E-AC-3 stream can open with an AC-3 core frame.
            if codecName.hasPrefix("A_AC3") { return EAC3.ac3SampleEntry(accessUnit: probe.accessUnit) }
            if let payload = EAC3.dec3Payload(accessUnit: probe.accessUnit), let rate = probe.frame.sampleRate {
                return EAC3.isoSampleEntry(dec3Payload: payload, sampleRate: rate)
            }
        }
        guard codecName == "A_EAC3", let payload = extradata, sampleRateValue > 0 else { return nil }
        return EAC3.isoSampleEntry(dec3Payload: payload, sampleRate: Int(sampleRateValue.rounded()))
    }

    private func aacMagicCookieData() -> Data? {
        if let data = self.extradata, !data.isEmpty {
            if AACAudioSpecificConfigParser.parse(data) != nil {
                return data
            }
            if let fromADTS = AACAudioSpecificConfigParser.extractAudioSpecificConfigFromADTS(data) {
                return fromADTS
            }
        }
        guard isAACTrack else { return nil }
        return AACAudioSpecificConfigParser.synthesize(
            codecName: codecName,
            sampleRateValue: sampleRateValue,
            channelsValue: channelsValue
        )
    }

    private func aacMagicCookieForFormatDescription(from rawAACCookie: Data?) -> Data? {
        guard isAACTrack else { return rawAACCookie }
        let bitrateEstimateBps: Double = 1
        let avgBitrate = UInt32(max(1, min(Double(UInt32.max), bitrateEstimateBps)))
        // Some output routes (notably Bluetooth/AirPods) reject raw ASC as an AAC magic cookie; an ESDS
        // wrapper matches MP4 tracks.
        return AACMagicCookieUtilities.wrapAACCookieForFormatDescription(
            rawAACCookie,
            averageBitrate: avgBitrate,
            maxBitrate: avgBitrate
        )
    }

    func loadTrackInfo(completionHandler: @escaping (METrackInfo?, (any Error)?) -> Void) {
        let completionHandler = HostCompletion(completionHandler)
        Task {
            do {
                try await ensureTrackInfoHydratedIfNeeded()
                await buildTrackInfo(completionHandler: completionHandler)
            } catch {
                completionHandler(nil, formatReader?.mapIndexingError(error) ?? error)
            }
        }
    }

    private func ensureTrackInfoHydratedIfNeeded() async throws {
        guard let formatReader else { return }
        let requirement = hydrationRequirementForTrackInfo()
        let trackIndex = modelIndex
        if requirement.requireVideoHydration {
            let level: MKVFormatReader.TrackHydrationLevel = requirement.requireInBandHEVCParameterHydration ? .full : .startup
            let hydrated = try await formatReader.hydrateTrackInfo(trackIndex: trackIndex, level: level)
            if !hydrated, formatReader.diagnosticsMode == .detailed {
                MKVIndexingLog.readiness.debug("track-info.hydration.video.incomplete track=\(trackIndex) level=\(String(describing: level), privacy: .public)")
            }
        }
        if requirement.requireAudioSampleHydration {
            let hydrated = try await formatReader.hydrateAudioTrackSamples(trackIndex: trackIndex)
            if !hydrated, formatReader.diagnosticsMode == .detailed {
                MKVIndexingLog.readiness.debug("track-info.hydration.audio.incomplete track=\(trackIndex)")
            }
        }
    }

    private func hydrationRequirementForTrackInfo() -> MKVTrackFormatPolicy.HydrationRequirement {
        MKVTrackFormatPolicy.hydrationRequirement(model: latestTrackModel, mediaType: mediaType)
    }

    private func buildTrackInfo(completionHandler: HostCompletion<METrackInfo?>) async {
        let model = latestTrackModel
        do {
            if mediaType == kCMMediaType_Video {
                self.formatDescription = try MKVCodecFormatBuilder.makeVideoFormatDescription(
                    from: .init(
                        model: model,
                        extradata: self.extradata,
                        width: self.width,
                        height: self.height,
                        settings: formatReader?.codecSettings ?? .init()
                    )
                )
            } else if mediaType == kCMMediaType_Audio {
                let eac3 = await probeEAC3()
                let resolvedSamplesPerFrameValue = self.samplesPerFrameValue > 0
                    ? self.samplesPerFrameValue
                    : (eac3?.frame.samplesPerFrame ?? 0)
                let rawMagicCookie = aacMagicCookieData() ?? self.extradata
                self.formatDescription = try MKVCodecFormatBuilder.makeAudioFormatDescription(
                    from: .init(
                        model: model,
                        codecName: codecName,
                        extradata: self.extradata,
                        parsedAACSampleRate: parsedAACConfig.map {
                            $0.outputSampleRate == nil ? $0.sampleRate : self.sampleRateValue
                        },
                        eac3SampleEntryData: eac3SampleEntry(probe: eac3),
                        sampleRateValue: sampleRateValue,
                        channelsValue: channelsValue,
                        samplesPerFrameValue: resolvedSamplesPerFrameValue,
                        samples: samples,
                        rawMagicCookie: rawMagicCookie,
                        wrappedMagicCookie: aacMagicCookieForFormatDescription(from: rawMagicCookie)
                    )
                )
            }
        } catch {
            completionHandler(nil, error)
            return
        }

        let info = MKVTrackInfoBuilder.makeTrackInfo(
            from: .init(
                mediaType: mediaType,
                trackID: trackID,
                formatDescription: self.formatDescription,
                model: model,
                timescaleValue: timescaleValue,
                width: width,
                height: height,
                hasNonTrivialFrameReordering: hasNonTrivialFrameReordering,
                resolvedLanguageTag: resolvedExtendedLanguageTag(from: model.metadata.language)
            )
        )
        completionHandler(info, nil)
    }

    private func resolvedExtendedLanguageTag(from rawLanguage: String?) -> String? {
        guard let rawLanguage else { return nil }
        let trimmed = rawLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.replacingOccurrences(of: "_", with: "-")
        let canonical = Locale.canonicalLanguageIdentifier(from: normalized)
        if !canonical.isEmpty {
            return canonical
        }
        return normalized
    }

    func loadTotalSampleDataLength(completionHandler: @escaping (Int64, (any Error)?) -> Void) {
        completionHandler(0, nil)
    }

    func loadEstimatedDataRate(completionHandler: @escaping (Float32, (any Error)?) -> Void) {
        let completionHandler = HostCompletion(completionHandler)
        let model = latestTrackModel
        let defaultDuration = model.frameDuration.map { Double($0) / 1_000_000_000 }
        if let rate = Self.estimateBytesPerSecond(samples: model.samples, defaultDuration: defaultDuration) {
            completionHandler(rate, nil)
            return
        }
        guard let formatReader else {
            completionHandler(1, nil)
            return
        }

        // Track models usually contain only metadata; reuse the bounded startup window used for cursor creation.
        Task {
            let session = MKVCursorSession(formatReader: formatReader, trackIndex: model.index)
            let snapshot = try? await session.bootstrap(timeline: .presentation, targetSeconds: 0,
                snapshotAnchorSeconds: 0, forceWindowReload: false, continuationDirection: nil)
            let rate = snapshot.flatMap { Self.estimateBytesPerSecond(samples: $0.samples, defaultDuration: defaultDuration) }
            completionHandler(rate ?? 1, nil)
        }
    }

    private static func estimateBytesPerSecond(samples: [MKVSampleModel], defaultDuration: Double?) -> Float32? {
        var bytes = 0.0
        var start = Double.infinity
        var end = -Double.infinity
        for sample in samples where sample.size >= 0 && sample.pts.isFinite {
            let duration = sample.duration ?? defaultDuration ?? 0
            guard duration.isFinite, duration >= 0 else { continue }
            bytes += Double(sample.size)
            start = min(start, sample.pts)
            end = max(end, sample.pts + duration)
        }
        let span = end - start
        guard bytes > 0, span.isFinite, span > 0 else { return nil }
        return Float32(min(Double(Float32.greatestFiniteMagnitude), bytes / span))
    }

    func loadMetadata(completionHandler: @escaping ([AVMetadataItem]?, (any Error)?) -> Void) {
        var items: [AVMetadataItem] = []
        let md = latestTrackModel.metadata

        if let title = md.title, !title.isEmpty {
            items.append(metadataItem(identifier: .commonIdentifierTitle, stringValue: title))
        }

        if mediaType == kCMMediaType_Video {
            items.append(metadataItem(identifier: .commonIdentifierType, stringValue: "Video"))
        } else if mediaType == kCMMediaType_Audio {
            items.append(metadataItem(identifier: .commonIdentifierType, stringValue: "Audio"))
        }

        var subjectParts: [String] = [codecName.uppercased()]
        if let profile = md.profile, !profile.isEmpty {
            subjectParts.append(profile)
        }
        if let language = md.language, !language.isEmpty {
            subjectParts.append("lang=\(language)")
        }
        if !subjectParts.isEmpty {
            items.append(metadataItem(identifier: .commonIdentifierSubject, stringValue: subjectParts.joined(separator: ", ")))
        }

        var descParts: [String] = []
        if mediaType == kCMMediaType_Video {
            descParts.append("\(width)x\(height)")
            if let pixFmt = md.pixFmt, !pixFmt.isEmpty {
                descParts.append(pixFmt)
            }
        } else if mediaType == kCMMediaType_Audio {
            descParts.append("\(channelsValue)ch")
            if sampleRateValue.isFinite, sampleRateValue > 0 {
                let clampedRate = min(sampleRateValue, Double(Int32.max))
                descParts.append("\(Int(clampedRate)) Hz")
            }
        }
        if !descParts.isEmpty {
            items.append(metadataItem(identifier: .commonIdentifierDescription, stringValue: descParts.joined(separator: ", ")))
        }

        completionHandler(items, nil)
    }

    func generateSampleCursor(atPresentationTimeStamp presentationTimeStamp: CMTime, completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void) {
        let requestedPTS: Double = {
            if presentationTimeStamp.isPositiveInfinity { return .infinity }
            if presentationTimeStamp.isNumeric {
                let seconds = presentationTimeStamp.seconds
                if seconds.isFinite {
                    return seconds
                }
            }
            // Some hosts issue non-numeric startup timestamps; treat as a deterministic head request.
            return 0.0
        }()
        MKVTrackCursorFactory.generatePresentationCursor(
            trackReader: self,
            formatReader: formatReader,
            trackIndex: modelIndex,
            requestedPTS: requestedPTS,
            completionHandler: completionHandler
        )
    }

    func generateSampleCursorAtFirstSampleInDecodeOrder(completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void) {
        MKVTrackCursorFactory.generateBootstrapCursor(
            trackReader: self,
            formatReader: formatReader,
            trackIndex: modelIndex,
            timeline: .decode,
            targetPresentationSeconds: -Double.greatestFiniteMagnitude,
            snapshotAnchorPTS: nil,
            startIndexResolver: { _ in 0 },
            completionHandler: completionHandler
        )
    }

    func generateSampleCursorAtLastSampleInDecodeOrder(completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void) {
        MKVTrackCursorFactory.generateBootstrapCursor(
            trackReader: self,
            formatReader: formatReader,
            trackIndex: modelIndex,
            timeline: .decode,
            targetPresentationSeconds: .infinity,
            snapshotAnchorPTS: nil,
            startIndexResolver: { snapshot in snapshot.samples.count - 1 },
            completionHandler: completionHandler
        )
    }

    func expandCursorCache(
        timeline: SampleCoverageTimeline = .presentation,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double? = nil,
        forceWindowReload: Bool = false,
        continuationDirection: SeekContinuationDirection? = nil,
        targetSelection: SeekTargetSelection = .floor
    ) async throws -> CursorCacheSnapshot {
        guard let formatReader else { throw MEError(.internalFailure) }
        let session = MKVCursorSession(
            formatReader: formatReader,
            trackIndex: modelIndex
        )
        return try await session.expand(
            timeline: timeline,
            targetSeconds: targetSeconds,
            snapshotAnchorSeconds: snapshotAnchorSeconds ?? targetSeconds,
            forceWindowReload: forceWindowReload,
            continuationDirection: continuationDirection, targetSelection: targetSelection
        )
    }

}
