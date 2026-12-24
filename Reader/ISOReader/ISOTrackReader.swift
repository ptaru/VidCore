import Foundation
import MediaExtension
import CoreMedia
@preconcurrency import AVFoundation
import MediaCore
import MediaReaderCore
import MKV
import ISOBMFF
import OSLog

/// Sendable: format description, snapshot and revision guarded by `stateLock`; immutable metadata set in
/// `init`; `formatReader` weak/read-only.
final class ISOTrackReader: NSObject, METrackReader, SampleCursorTrack, @unchecked Sendable {
    let trackID: CMPersistentTrackID
    let mediaType: CMMediaType
    weak var formatReader: ISOFormatReader?

    private let stateLock = NSLock()
    private var trackIndex: ISOBMFFTrackIndex
    private var revision: Int
    private var _formatDescription: CMFormatDescription?

    init(trackIndex: ISOBMFFTrackIndex, formatReader: ISOFormatReader?, revision: Int) {
        self.trackIndex = trackIndex
        self.formatReader = formatReader
        self.revision = revision
        self.trackID = CMPersistentTrackID(trackIndex.model.index + 1)
        self.mediaType = trackIndex.model.mediaType
        super.init()
    }

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    var modelIndex: Int { withStateLock { trackIndex.model.index } }
    var latestTrackModel: MediaTrackModel { withStateLock { trackIndex.model } }
    var timescaleValue: Int {
        let model = latestTrackModel
        return model.codec == "A_OPUS" ? 48_000 : max(1, model.timescale)
    }
    var frameDurationValue: Int64 { latestTrackModel.frameDuration ?? 0 }
    var samplesPerFrameValue: Int { latestTrackModel.samplesPerFrame ?? 0 }
    var sampleRateValue: Double {
        let model = latestTrackModel
        return model.sampleRate ?? 48_000
    }
    var channelsValue: UInt32 {
        let channels = latestTrackModel.channels ?? 0
        return channels > 0 ? channels : 2
    }
    var hasNonTrivialFrameReordering: Bool {
        let model = latestTrackModel
        return model.observedFrameReordering || (model.maxReorderFrames ?? 0) != 0
    }
    var formatDescription: CMFormatDescription? {
        get { withStateLock { _formatDescription } }
        set { withStateLock { _formatDescription = newValue } }
    }
    var cursorHost: (any SampleCursorHost)? { formatReader }

    func cursorPreparationState() -> (model: MediaTrackModel, revision: Int) {
        withStateLock { (trackIndex.model, revision) }
    }

    func snapshot(
        timeline: MediaSampleCoverageTimeline,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double?,
        continuationDirection: SeekContinuationDirection?,
        anchorOffset: Int64?,
        targetSelection: SeekTargetSelection,
        // ISO tables random-access directly; a smaller window keeps seek preparation cheap while covering
        // tens of seconds.
        maxSamples: Int = 512
    ) throws -> MediaCursorCacheSnapshot {
        let (table, revision) = withStateLock { (trackIndex.sampleTable, revision) }
        let range = table.windowRange(
            targetSeconds: targetSeconds ?? snapshotAnchorSeconds,
            timeline: timeline,
            continuationDirection: continuationDirection,
            anchorIndex: anchorOffset.map { Int($0) },
            maxSamples: maxSamples
        )
        let samples = try table.canonicalSamples(range: range)
        return MediaCursorSnapshotBuilder.makeSnapshot(
            samples: samples,
            revision: revision,
            reachesTrackHead: range.lowerBound == 0,
            reachesTrackTail: range.upperBound == table.sampleCount,
            analysisCache: formatReader?.cursorAnalysisCache
        )
    }

    func cursorCacheSnapshot() -> MediaCursorCacheSnapshot {
        if let snapshot = try? snapshot(
            timeline: .decode,
            targetSeconds: nil,
            snapshotAnchorSeconds: nil,
            continuationDirection: nil,
            anchorOffset: nil,
            targetSelection: .floor
        ) {
            return snapshot
        }
        return MediaCursorSnapshotBuilder.makeSnapshot(samples: [], revision: withStateLock { revision })
    }

    func expandCursorCache(
        timeline: MediaSampleCoverageTimeline,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double?,
        forceWindowReload: Bool,
        continuationDirection: SeekContinuationDirection?,
        targetSelection: SeekTargetSelection
    ) async throws -> MediaCursorCacheSnapshot {
        try snapshot(
            timeline: timeline,
            targetSeconds: targetSeconds ?? snapshotAnchorSeconds,
            snapshotAnchorSeconds: snapshotAnchorSeconds,
            continuationDirection: continuationDirection,
            anchorOffset: nil,
            targetSelection: targetSelection
        )
    }

    var providesChunkDetails: Bool { true }

    func chunkDetails(forSampleKey key: Int64) -> MESampleCursorChunk? {
        guard let formatReader else { return nil }
        guard let chunk = withStateLock({ trackIndex.sampleTable.chunkInfo(forSampleIndex: Int(key)) }) else { return nil }
        var info = AVSampleCursorChunkInfo()
        info.chunkSampleCount = Int64(chunk.sampleCount)
        info.chunkHasUniformSampleSizes = ObjCBool(chunk.uniformSampleSizes)
        info.chunkHasUniformSampleDurations = ObjCBool(chunk.uniformSampleDurations)
        info.chunkHasUniformFormatDescriptions = ObjCBool(true)
        let range = AVSampleCursorStorageRange(offset: chunk.range.lowerBound,
                                               length: chunk.range.upperBound - chunk.range.lowerBound)
        return MESampleCursorChunk(byteSource: formatReader.byteSource,
                                   chunkStorageRange: range,
                                   chunkInfo: info,
                                   sampleIndexWithinChunk: chunk.sampleIndexInChunk)
    }

    /// Whole-chunk host steps (for PCM one sample/audio frame) go straight to the destination; presentation
    /// order only when decode order.
    func directStep(from key: Int64, by count: Int64, timeline: MediaSampleCoverageTimeline) throws -> DirectCursorStep? {
        let table = withStateLock { trackIndex.sampleTable }
        guard timeline == .decode || !table.isReordered, key >= 0, key < table.sampleCount else { return nil }
        let (target, overflow) = key.addingReportingOverflow(count)
        let destination = min(max(0, overflow ? (count > 0 ? .max : 0) : target), Int64(table.sampleCount - 1))
        let window = try snapshot(timeline: .decode, targetSeconds: nil, snapshotAnchorSeconds: nil,
                                  continuationDirection: count < 0 ? .backward : .forward,
                                  anchorOffset: destination, targetSelection: .floor)
        return DirectCursorStep(snapshot: window, key: destination, moved: destination - key)
    }

    func makeCursorSession() -> (any SampleCursorSession)? {
        ISOCursorSession(track: self)
    }

    func loadTrackInfo(completionHandler: @escaping (METrackInfo?, (any Error)?) -> Void) {
        let completion = HostCompletion(completionHandler)
        Task {
            do {
                let model = latestTrackModel
                guard withStateLock({ trackIndex.sampleTable.sampleCount > 0 }) else {
                    throw MEError(.noSamples)
                }
                let rawSampleEntry = withStateLock { trackIndex.sampleEntryData }
                let quickTimeFlavor = formatReader?.isQuickTimeContainer ?? false
                let description: CMFormatDescription
                if mediaType == kCMMediaType_Video {
                    if let parsed = Self.makeISOVideoFormatDescription(
                        sampleEntryData: rawSampleEntry,
                        quickTimeFlavor: quickTimeFlavor,
                        settings: formatReader?.codecSettings ?? .init()
                    ) {
                        description = parsed
                    } else {
                        description = try MediaCodecFormatBuilder.makeVideoFormatDescription(
                            from: .init(
                                model: model,
                                extradata: model.effectiveExtradata ?? model.extradata,
                                width: model.width,
                                height: model.height,
                                settings: formatReader?.codecSettings ?? .init()
                            )
                        )
                    }
                } else if mediaType == kCMMediaType_Audio {
                    if let parsed = Self.makeISOAudioFormatDescription(
                        sampleEntryData: rawSampleEntry,
                        quickTimeFlavor: quickTimeFlavor
                    ) {
                        description = parsed
                    } else {
                        let extradata = model.effectiveExtradata ?? model.extradata
                        let parsedAAC = extradata.flatMap { AACAudioSpecificConfigParser.parse($0) }
                        let wrapped: Data?
                        if model.fourcc == "mp4a" {
                            wrapped = AACMagicCookieUtilities.wrapAACCookieForFormatDescription(
                                extradata, averageBitrate: 1, maxBitrate: 1)
                        } else {
                            wrapped = extradata
                        }
                        var eac3Entry: Data?
                        if model.codec == "A_EAC3", let dec3 = extradata, let rate = model.sampleRate,
                            let wholeRate = Int(exactly: rate.rounded()) {
                            eac3Entry = EAC3.isoSampleEntry(dec3Payload: dec3, sampleRate: wholeRate)
                        }
                        description = try MediaCodecFormatBuilder.makeAudioFormatDescription(
                            from: .init(
                                model: model,
                                codecName: model.codec,
                                extradata: extradata,
                                parsedAACSampleRate: parsedAAC.map { $0.outputSampleRate ?? $0.sampleRate },
                                eac3SampleEntryData: eac3Entry,
                                sampleRateValue: sampleRateValue,
                                channelsValue: channelsValue,
                                samplesPerFrameValue: samplesPerFrameValue,
                                samples: [],
                                rawMagicCookie: extradata,
                                wrappedMagicCookie: wrapped
                            )
                        )
                    }
                } else {
                    throw MEError(.unsupportedFeature)
                }
                self.formatDescription = description
                let info = MKVTrackInfoBuilder.makeTrackInfo(
                    from: .init(
                        mediaType: mediaType,
                        trackID: trackID,
                        formatDescription: description,
                        model: model,
                        timescaleValue: timescaleValue,
                        width: model.width,
                        height: model.height,
                        hasNonTrivialFrameReordering: hasNonTrivialFrameReordering,
                        resolvedLanguageTag: resolvedExtendedLanguageTag(from: model.metadata.language)
                    )
                )
                if let edits = makeTrackEdits() {
                    info.__trackEdits = edits
                }
                completion(info, nil)
            } catch {
                completion(nil, formatReader?.mapIndexingError(error) ?? error)
            }
        }
    }

    private static func makeISOVideoFormatDescription(
        sampleEntryData: Data,
        quickTimeFlavor: Bool,
        settings: MCReaderCodecSettings
    ) -> CMFormatDescription? {
        guard !sampleEntryData.isEmpty else { return nil }
        var formatDescription: CMFormatDescription?
        let status = sampleEntryData.withUnsafeBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.bindMemory(to: UInt8.self).baseAddress else {
                return kCMFormatDescriptionError_InvalidParameter
            }
            return CMVideoFormatDescriptionCreateFromBigEndianImageDescriptionData(
                allocator: kCFAllocatorDefault,
                bigEndianImageDescriptionData: baseAddress,
                size: sampleEntryData.count,
                stringEncoding: CFStringGetSystemEncoding(),
                flavor: quickTimeFlavor ? .quickTimeMovie : .isoFamily,
                formatDescriptionOut: &formatDescription
            )
        }
        guard status == noErr, let formatDescription else { return nil }
        let subtype = CMFormatDescriptionGetMediaSubType(formatDescription)
        let outputType: CMVideoCodecType
        switch subtype {
        case kCMVideoCodecType_VP9 where !settings.standardVP9:
            outputType = 0x56433039 // VC09
        case kCMVideoCodecType_AV1 where !settings.standardAV1:
            outputType = 0x56434131 // VCA1
        default:
            outputType = subtype
        }
        guard outputType != subtype else { return formatDescription }
        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        let extensions = (CMFormatDescriptionGetExtensions(formatDescription) as? [String: Any]) ?? [:]
        var remapped: CMFormatDescription?
        let remapStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: outputType,
            width: dimensions.width,
            height: dimensions.height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &remapped
        )
        if remapStatus == noErr, let remapped { return remapped }
        return formatDescription
    }

    private static func makeISOAudioFormatDescription(
        sampleEntryData: Data,
        quickTimeFlavor: Bool
    ) -> CMFormatDescription? {
        guard !sampleEntryData.isEmpty else { return nil }
        var formatDescription: CMAudioFormatDescription?
        let status = sampleEntryData.withUnsafeBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.bindMemory(to: UInt8.self).baseAddress else {
                return kCMFormatDescriptionError_InvalidParameter
            }
            return CMAudioFormatDescriptionCreateFromBigEndianSoundDescriptionData(
                allocator: kCFAllocatorDefault,
                bigEndianSoundDescriptionData: baseAddress,
                size: sampleEntryData.count,
                flavor: quickTimeFlavor ? .quickTimeMovie : .isoFamily,
                formatDescriptionOut: &formatDescription
            )
        }
        guard status == noErr, let formatDescription else { return nil }
        return formatDescription
    }

    private func resolvedExtendedLanguageTag(from rawLanguage: String?) -> String? {
        guard let rawLanguage else { return nil }
        let trimmed = rawLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.replacingOccurrences(of: "_", with: "-")
        let canonical = Locale.canonicalLanguageIdentifier(from: normalized)
        return canonical.isEmpty ? normalized : canonical
    }

    private func makeTrackEdits() -> [NSValue]? {
        let track = withStateLock { trackIndex }
        var targetStart = CMTime.zero
        var values: [NSValue] = []
        for edit in track.resolvedEdits() {
            let duration = CMTime(value: edit.duration, timescale: CMTimeScale(max(1, edit.durationTimescale)))
            let target = CMTimeRange(start: targetStart, duration: duration)
            if let mediaStart = edit.mediaStart {
                let start = CMTime(value: mediaStart, timescale: CMTimeScale(max(1, track.mediaTimescale)))
                values.append(NSValue(timeMapping: CMTimeMappingMake(
                    source: CMTimeRange(start: start, duration: duration), target: target)))
            } else {
                values.append(NSValue(timeMapping: CMTimeMappingMakeEmpty(target: target)))
            }
            targetStart = target.end
        }
        guard !values.isEmpty else { return nil }
        return values
    }

    func loadUneditedDuration(completionHandler: @escaping (CMTime, (any Error)?) -> Void) {
        let state = withStateLock { (trackIndex, revision) }
        let table = state.0.sampleTable
        guard table.presentationEndTicks > 0, table.timescale > 0 else {
            completionHandler(.invalid, nil)
            return
        }
        completionHandler(CMTime(value: table.presentationEndTicks,
                                 timescale: CMTimeScale(table.timescale)), nil)
    }

    func loadTotalSampleDataLength(completionHandler: @escaping (Int64, (any Error)?) -> Void) {
        let total = withStateLock { trackIndex.sampleTable.sizes.total }
        completionHandler(total, nil)
    }

    func loadEstimatedDataRate(completionHandler: @escaping (Float32, (any Error)?) -> Void) {
        let state = withStateLock { (trackIndex, revision) }
        let table = state.0.sampleTable
        let bytes = table.sizes.total
        var span: Double?
        if let duration = state.0.durationSeconds, duration > 0, duration.isFinite {
            span = duration
        } else if let lastStart = table.decodeStarts.last, let lastDuration = table.durations.last,
                  table.timescale > 0 {
            let lastEnd = lastStart + lastDuration
            if lastEnd > 0 {
                span = Double(lastEnd) / Double(table.timescale)
            }
        }
        if bytes > 0, let span, span.isFinite, span > 0 {
            completionHandler(Float32(min(Double(Float32.greatestFiniteMagnitude), Double(bytes) / span)), nil)
        } else {
            completionHandler(1, nil)
        }
    }

    func loadMetadata(completionHandler: @escaping ([AVMetadataItem]?, (any Error)?) -> Void) {
        var items: [AVMetadataItem] = []
        let model = latestTrackModel
        if let title = model.metadata.title, !title.isEmpty {
            items.append(MKVFormatReaderHostHelpers.metadataItem(identifier: .commonIdentifierTitle, stringValue: title))
        }
        if mediaType == kCMMediaType_Video {
            items.append(MKVFormatReaderHostHelpers.metadataItem(identifier: .commonIdentifierType, stringValue: "Video"))
        } else if mediaType == kCMMediaType_Audio {
            items.append(MKVFormatReaderHostHelpers.metadataItem(identifier: .commonIdentifierType, stringValue: "Audio"))
        }
        completionHandler(items, nil)
    }

    func generateSampleCursor(atPresentationTimeStamp presentationTimeStamp: CMTime,
                              completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void) {
        let requestedPTS: Double = {
            if presentationTimeStamp.isPositiveInfinity { return .infinity }
            if presentationTimeStamp.isNumeric {
                let seconds = presentationTimeStamp.seconds
                if seconds.isFinite { return seconds }
            }
            return 0
        }()
        TrackCursorFactory.generatePresentationCursor(
            trackReader: self,
            formatReader: formatReader,
            trackIndex: modelIndex,
            requestedPTS: requestedPTS,
            completionHandler: completionHandler
        )
    }

    func generateSampleCursorAtFirstSampleInDecodeOrder(
        completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void
    ) {
        TrackCursorFactory.generateBootstrapCursor(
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

    func generateSampleCursorAtLastSampleInDecodeOrder(
        completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void
    ) {
        TrackCursorFactory.generateBootstrapCursor(
            trackReader: self,
            formatReader: formatReader,
            trackIndex: modelIndex,
            timeline: .decode,
            targetPresentationSeconds: .infinity,
            snapshotAnchorPTS: nil,
            startIndexResolver: { snapshot in max(0, snapshot.samples.count - 1) },
            completionHandler: completionHandler
        )
    }
}

final class ISOCursorSession: SampleCursorSession, @unchecked Sendable {
    private let track: ISOTrackReader

    init(track: ISOTrackReader) {
        self.track = track
    }

    func bootstrap(
        timeline: MediaSampleCoverageTimeline,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double?,
        forceWindowReload: Bool,
        continuationDirection: SeekContinuationDirection?,
        anchorOffset: Int64?,
        operationID: String?,
        remainingCount: Int64?,
        targetSelection: SeekTargetSelection
    ) async throws -> MediaCursorCacheSnapshot {
        try track.snapshot(timeline: timeline, targetSeconds: targetSeconds,
                           snapshotAnchorSeconds: snapshotAnchorSeconds,
                           continuationDirection: continuationDirection,
                           anchorOffset: anchorOffset, targetSelection: targetSelection)
    }

    func expand(
        timeline: MediaSampleCoverageTimeline,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double?,
        forceWindowReload: Bool,
        continuationDirection: SeekContinuationDirection?,
        anchorOffset: Int64?,
        operationID: String?,
        remainingCount: Int64?,
        targetSelection: SeekTargetSelection
    ) async throws -> MediaCursorCacheSnapshot {
        try track.snapshot(timeline: timeline, targetSeconds: targetSeconds,
                           snapshotAnchorSeconds: snapshotAnchorSeconds,
                           continuationDirection: continuationDirection,
                           anchorOffset: anchorOffset, targetSelection: targetSelection)
    }
}
