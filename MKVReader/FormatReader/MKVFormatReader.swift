import Foundation
import MediaExtension
import MKV
import MediaCore
@preconcurrency import AVFoundation
import AudioToolbox
import OSLog

/// Sendable: published snapshot fields, `tracks`, structural state and supported-format cache are guarded by
/// `stateLock`; the rest is set in `init`. Indexing work runs on `IndexingCoordinator`.
final class MKVFormatReader: NSObject, MEFormatReader, @unchecked Sendable {
    let codecSettings: MCReaderCodecSettings = ReaderCodecStore.snapshot()
    let byteSource: MEByteSource
    let diagnosticsMode: MKVDiagnosticsMode
    let diagnostics: ReaderDiagnostics
    private(set) var sequentialMailbox: SequentialObservationMailbox!
    let preparedCursorCache = PreparedCursorViewCache()
    let cursorAnalysisCache = MKVCursorAnalysisCache()
    let sourceFileLength: Int64
    let sharedBufferedByteSource: MKVByteSource

    private let coordinator: IndexingCoordinator
    private let probeBudget: MKVProbeBudgetPolicy
    // Exhausted metadata hydration must not trigger a mandatory whole-file sample scan.
    private struct PublishedState {
        var fileName: String?
        var containerMetadata: MKVContainerMetadata?
        var containerDurationSeconds: Double?
        var durationSeconds: Double?
        var cueSeekPoints: [MKVCueSeekPoint] = []
        var trackModels: [MKVTrackModel] = []
        var revision: Int = 0
    }
    private var publishedState = PublishedState()
    private var cachedFileName: String? {
        get { publishedState.fileName }
        set { publishedState.fileName = newValue }
    }
    private var cachedContainerMetadata: MKVContainerMetadata? {
        get { publishedState.containerMetadata }
        set { publishedState.containerMetadata = newValue }
    }
    private var cachedContainerDurationSeconds: Double? {
        get { publishedState.containerDurationSeconds }
        set { publishedState.containerDurationSeconds = newValue }
    }
    private var cachedDurationSeconds: Double? {
        get { publishedState.durationSeconds }
        set { publishedState.durationSeconds = newValue }
    }
    private var cachedCueSeekPoints: [MKVCueSeekPoint] {
        get { publishedState.cueSeekPoints }
        set { publishedState.cueSeekPoints = newValue }
    }
    private var cachedTrackModels: [MKVTrackModel] {
        get { publishedState.trackModels }
        set { publishedState.trackModels = newValue }
    }
    private var publishedSnapshotRevision: Int {
        get { publishedState.revision }
        set { publishedState.revision = newValue }
    }
    private var cachedExposedTrackModels: [MKVTrackModel] {
        return cachedTrackModels
    }
    private var structuralState: MKVStructuralState? {
        didSet { structuralSeekMapCache.invalidate() }
    }
    private var structuralSeekMapCache = MKVStructuralSeekMapCache()
    private let stateLock = NSLock()
    var tracks: [MKVTrackReader] = []
    private lazy var supportedAudioFormatIDs: Set<AudioFormatID>? = {
        var propertySize: UInt32 = 0
        let infoStatus = AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &propertySize)
        guard infoStatus == noErr, propertySize > 0 else {
            return nil
        }

        let count = Int(propertySize) / MemoryLayout<AudioFormatID>.size
        var formatIDs = Array(
            repeating: AudioFormatID(0),
            count: count
        )
        let status = AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &propertySize, &formatIDs)
        guard status == noErr else {
            return nil
        }
        let result = Set(formatIDs)
        return result
    }()

    init(byteSource: MEByteSource) {
        self.byteSource = byteSource
        let adapter = MKVBufferedByteSource(base: MEByteSourceAdapter(base: byteSource))
        self.diagnosticsMode = adapter.diagnosticsMode
        self.diagnostics = ReaderDiagnostics(mode: adapter.diagnosticsMode)
        self.sourceFileLength = adapter.fileLength
        self.sharedBufferedByteSource = adapter
        self.probeBudget = .default
        self.coordinator = IndexingCoordinator(
            byteSource: adapter,
            asyncEnabled: true,
            probeBudget: self.probeBudget
        )
        super.init()
        self.sequentialMailbox = SequentialObservationMailbox { [weak self] event in
            self?.diagnostics.record("lookahead")
            await self?.coordinator.processSequentialEvent(event)
        }
        // Debug and Release share extension identity; log the loaded bundle so benchmarks can verify build provenance.
        MKVIndexingLog.seek.info("Reader build bundle=\(Bundle.main.bundlePath, privacy: .public) diagnostics=\(self.diagnosticsMode.rawValue, privacy: .public)")
    }

    deinit {
        sequentialMailbox.stop()
        if diagnosticsMode == .profiling {
            let memory = preparedCursorCache.statistics()
            diagnostics.record("cacheBytes", value: Int64(memory.cacheBytes))
            diagnostics.record("liveProjectionBytes", value: Int64(memory.liveBytes))
            diagnostics.record("pinnedBytes", value: Int64(memory.pinnedBytes))
            diagnostics.emit()
        }
        Task { [coordinator] in
            await coordinator.cancelAll()
        }
    }
    private func cacheSnapshotFields(
        from snapshot: MKVIndexSnapshot,
        affectedTrackIndices: Set<Int>? = nil,
        mergeSampleData: Bool = false
    ) {
        cachedFileName = snapshot.fileName
        cachedContainerMetadata = snapshot.containerMetadata
        if let containerDuration = snapshot.containerMetadata.durationSeconds, containerDuration > 0 {
            cachedContainerDurationSeconds = containerDuration
        }
        if let containerDuration = snapshot.containerMetadata.durationSeconds, containerDuration > 0 {
            cachedDurationSeconds = containerDuration
        }
        publishCueSeekPointsIfNeeded(snapshot.cueSeekPoints)
        
        let allIncomingTracks = MKVFormatReaderHostHelpers.exposedTracks(from: snapshot, supportedAudioFormatIDs: supportedAudioFormatIDs)
        let incomingTracks: [MKVTrackModel]
        if let affectedTrackIndices {
            incomingTracks = allIncomingTracks.filter { affectedTrackIndices.contains($0.index) }
        } else {
            incomingTracks = allIncomingTracks
        }
        guard !incomingTracks.isEmpty else {
            structuralState = MKVStructuralState.fromSnapshot(
                structuralSnapshot(from: snapshot),
                revision: publishedSnapshotRevision,
                exposedTracks: cachedExposedTrackModels
            )
            return
        }

        var mergedByIndex = Dictionary(uniqueKeysWithValues: cachedTrackModels.map { ($0.index, $0) })
        var updatedTrackIndices = Set<Int>()
        for incomingTrack in incomingTracks {
            let normalizedIncomingTrack: MKVTrackModel = {
                var normalizedTrack = incomingTrack
                normalizedTrack.timescale = max(normalizedTrack.timescale, 1)
                guard mergeSampleData else {
                    var trimmed = normalizedTrack
                    trimmed.observedFrameReordering = normalizedTrack.observedFrameReordering ||
                        normalizedTrack.samples.contains { ($0.dts ?? $0.pts) != $0.pts }
                    trimmed.samples = []
                    return trimmed
                }
                return normalizedTrack
            }()
            if let existing = mergedByIndex[incomingTrack.index] {
                mergedByIndex[incomingTrack.index] = MKVSnapshotMerge.mergeTrackModel(
                    existing: existing,
                    incoming: normalizedIncomingTrack,
                    mergeSampleData: mergeSampleData
                )
            } else {
                mergedByIndex[incomingTrack.index] = normalizedIncomingTrack
            }
            updatedTrackIndices.insert(incomingTrack.index)
        }
        cachedTrackModels = mergedByIndex.values.sorted { $0.index < $1.index }
        publishedSnapshotRevision &+= 1
        let revision = publishedSnapshotRevision
        structuralState = MKVStructuralState.fromSnapshot(
            structuralSnapshot(from: snapshot),
            revision: revision,
            exposedTracks: cachedExposedTrackModels
        )

        var existingReadersByIndex = Dictionary(uniqueKeysWithValues: tracks.map { ($0.modelIndex, $0) })
        for mergedTrack in cachedTrackModels where updatedTrackIndices.contains(mergedTrack.index) {
            if let existingReader = existingReadersByIndex[mergedTrack.index] {
                existingReader.applyTrackModelUpdate(mergedTrack, revision: revision)
            } else {
                let newReader = MKVTrackReader(trackModel: mergedTrack, formatReader: self, revision: revision)
                tracks.append(newReader)
                existingReadersByIndex[mergedTrack.index] = newReader
            }
        }
        tracks.sort { $0.modelIndex < $1.modelIndex }
    }

    private func publishCueSeekPointsIfNeeded(_ incoming: [MKVCueSeekPoint]) {
        guard !incoming.isEmpty else { return }
        guard !cachedCueSeekPoints.isEmpty else {
            cachedCueSeekPoints = incoming
            return
        }
        let existing = cachedCueSeekPoints
        if existing.count == incoming.count,
           let existingFirst = existing.first,
           let existingLast = existing.last,
           let incomingFirst = incoming.first,
           let incomingLast = incoming.last,
           existingFirst.clusterOffset == incomingFirst.clusterOffset,
           existingLast.clusterOffset == incomingLast.clusterOffset,
           existingFirst.timeSeconds == incomingFirst.timeSeconds,
           existingLast.timeSeconds == incomingLast.timeSeconds {
            return
        }
        cachedCueSeekPoints = MKVSnapshotMerge.mergeCueSeekPoints(existing: existing, incoming: incoming)
    }

    private func structuralSnapshot(from snapshot: MKVIndexSnapshot) -> MKVIndexSnapshot {
        var structuralSnapshot = snapshot
        if !cachedCueSeekPoints.isEmpty {
            structuralSnapshot.cueSeekPoints = cachedCueSeekPoints
        }
        if let cachedContainerDurationSeconds, cachedContainerDurationSeconds > 0 {
            structuralSnapshot.containerMetadata.durationSeconds = cachedContainerDurationSeconds
        }
        return structuralSnapshot
    }

    enum TrackHydrationLevel {
        case startup
        case full
    }

    func getHeader() async throws -> MKVIndexSnapshot {
        try await coordinator.requestHeader()
    }

    func hydrateTrackInfo(trackIndex: Int, level: TrackHydrationLevel) async throws -> Bool {
        switch level {
        case .startup:
            return try await ensureTrackHydrationLoaded(
                trackIndex: trackIndex,
                requireInBandHEVCParameterHydration: false
            )
        case .full:
            return try await ensureTrackHydrationLoaded(
                trackIndex: trackIndex,
                requireInBandHEVCParameterHydration: true
            )
        }
    }

    func hydrateAudioTrackSamples(trackIndex: Int) async throws -> Bool {
        let fileLength = max(Int64(1), sourceFileLength)
        let probeContext = withStateLock { (cachedDurationSeconds, cachedExposedTrackModels.count) }
        let estimatedDuration = probeContext.0
        let trackCount = max(1, probeContext.1)
        let ranges = MKVSeekWindowPlanner.hydrationRanges(
            fileLength: fileLength,
            durationSeconds: estimatedDuration,
            trackCount: trackCount,
            probeBudget: probeBudget
        )

        for range in ranges {
            try Task.checkCancellation()
            do {
                let snapshot = try await coordinator.requestTrackMetadata(range, trackIndex: trackIndex >= 0 ? trackIndex : nil)
                let hydrated = withStateLock {
                    cacheSnapshotFields(
                        from: snapshot,
                        affectedTrackIndices: trackIndex >= 0 ? Set([trackIndex]) : nil,
                        mergeSampleData: true
                    )
                    return cachedExposedTrackModels.first(where: { $0.index == trackIndex })?.samples.isEmpty == false
                }
                if hydrated {
                    return true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch MKVProviderError.cancelled {
                throw MKVProviderError.cancelled
            } catch {
                MKVIndexingLog.indexing.error(
                    "audio-hydration.range.failed track=\(trackIndex, privacy: .public) rangeStart=\(range.lowerBound, privacy: .public) rangeEnd=\(range.upperBound, privacy: .public) error=\(String(describing: error), privacy: .public)"
                )
            }
        }
        return false
    }


    private func ensureTrackHydrationLoaded(
        trackIndex: Int,
        requireInBandHEVCParameterHydration: Bool = false
    ) async throws -> Bool {
        let alreadyHydrated = withStateLock {
            hasHydratedVideoTrack(
                trackIndex: trackIndex,
                requireInBandHEVCParameterHydration: requireInBandHEVCParameterHydration
            )
        }
        if alreadyHydrated {
            return true
        }

        if !requireInBandHEVCParameterHydration && shouldSkipBitstreamHydration(trackIndex: trackIndex) {
            if diagnosticsMode == .detailed { MKVIndexingLog.cues.debug(
                "ondemand.hydration.skipped-unsupported-startup track=\(trackIndex, privacy: .public)"
            ) }
            return false
        }

        let fileLength = max(Int64(1), sourceFileLength)
        let probeContext = withStateLock { (cachedDurationSeconds, cachedExposedTrackModels.count) }
        let estimatedDuration = probeContext.0
        let trackCount = max(1, probeContext.1)
        let ranges = MKVSeekWindowPlanner.hydrationRanges(
            fileLength: fileLength,
            durationSeconds: estimatedDuration,
            trackCount: trackCount,
            probeBudget: probeBudget
        )

        for range in ranges {
            try Task.checkCancellation()
            do {
                let snapshot = try await coordinator.requestTrackMetadata(range, trackIndex: trackIndex >= 0 ? trackIndex : nil)
                let hydrated = withStateLock {
                    cacheSnapshotFields(
                        from: snapshot,
                        affectedTrackIndices: trackIndex >= 0 ? Set([trackIndex]) : nil,
                        mergeSampleData: false
                    )

                    return hasHydratedVideoTrack(
                        trackIndex: trackIndex,
                        requireInBandHEVCParameterHydration: requireInBandHEVCParameterHydration
                    )
                }
                if hydrated {
                    return true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch MKVProviderError.cancelled {
                throw MKVProviderError.cancelled
            } catch {
                MKVIndexingLog.indexing.error(
                    "hydration.range.failed track=\(trackIndex, privacy: .public) rangeStart=\(range.lowerBound, privacy: .public) rangeEnd=\(range.upperBound, privacy: .public) error=\(String(describing: error), privacy: .public)"
                )
            }
            if range.upperBound < fileLength {
                await coordinator.recordLimiterHit(.byteWindowHit, context: "hydration.track=\(trackIndex).rangeEnd=\(range.upperBound)")
            }
        }

        if diagnosticsMode == .detailed { MKVIndexingLog.readiness.debug(
            "hydration.on-demand.exhausted track=\(trackIndex, privacy: .public) requireInBandHEVC=\(requireInBandHEVCParameterHydration, privacy: .public)"
        ) }
        return false
    }

    private func shouldSkipBitstreamHydration(trackIndex: Int) -> Bool {
        let track = withStateLock {
            cachedExposedTrackModels.first(where: { $0.index == trackIndex })
        }
        guard let track, track.type == .video else {
            return false
        }
        let metadataResolver = BitstreamVideoMetadataResolver(packetScanLimit: probeBudget.packetProbeLimit)
        return !metadataResolver.supports(codecID: track.codec)
    }

    private func hasHydratedVideoTrack(
        trackIndex: Int,
        requireInBandHEVCParameterHydration: Bool = false
    ) -> Bool {
        guard let track = cachedExposedTrackModels.first(where: { $0.index == trackIndex }) else {
            return false
        }
        guard track.type == .video else { return true }
        if MKVCodecReadinessPolicy.isHEVCVideoTrack(track) {
            let effectiveExtradata = track.effectiveExtradata ?? track.extradata
            if !MKVCodecReadinessPolicy.hasCompleteHEVCParameterSets(extradata: effectiveExtradata) {
                return false
            }
        }
        if let sourceRaw = track.codecConfigSource,
           let source = MKVCodecConfigSource(rawValue: sourceRaw) {
            if requireInBandHEVCParameterHydration {
                switch source {
                case .mixed, .bitstreamHydrated:
                    return true
                case .containerOnly:
                    return false
                @unknown default:
                    return true
                }
            }
            switch source {
            case .containerOnly, .mixed, .bitstreamHydrated:
                return true
            @unknown default:
                return true
            }
        }
        if requireInBandHEVCParameterHydration {
            return false
        }
        if let metadata = track.videoMetadata, metadata.confidence == .definitive {
            return true
        }
        return false
    }

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    func structuralStateSnapshot() -> MKVStructuralState? {
        withStateLock { structuralState }
    }

    func cachedAdjacentChunk(trackIndex: Int, anchorOffset: Int64, direction: SeekContinuationDirection) async -> MKVSampleChunk? {
        await coordinator.cachedAdjacentChunk(trackIndex: trackIndex, anchorOffset: anchorOffset, direction: direction)
    }

    func endSequentialInterest(cursorID: String) async {
        await coordinator.endSequentialInterest(cursorID: cursorID)
    }

    func observeSequential(cursorID: String, trackIndex: Int, offset: Int64, seconds: Double, direction: SeekContinuationDirection) async {
        await coordinator.observeSequential(cursorID: cursorID, trackIndex: trackIndex, offset: offset, seconds: seconds, direction: direction)
    }

    func requestSampleChunk(for request: SeekRequest, range: Range<Int64>) async throws -> MKVSampleChunk {
        // SeekSession owns expansion budgets; narrowing its request here can repeatedly reload the same incomplete timing unit.
        let priority = request.remainingCount.map { $0.magnitude > 8 ? 1 : 0 } ?? (request.targetSeconds == nil ? 1 : 0)
        return try await coordinator.requestCanonicalChunk(range, trackIndex: request.trackIndex,
            priority: priority, operationID: request.operationID)
    }

    func ensureStructuralStateSnapshot() async throws -> MKVStructuralState {
        if let cached = withStateLock({ structuralState }) {
            return cached
        }
        let snapshot = try await coordinator.requestHeader()
        return withStateLock {
            cacheSnapshotFields(from: snapshot, mergeSampleData: false)
            if let state = structuralState {
                return state
            }
            return MKVStructuralState.fromSnapshot(
                structuralSnapshot(from: snapshot),
                revision: publishedSnapshotRevision,
                exposedTracks: cachedExposedTrackModels
            )
        }
    }

    func ensureStructuralSeekMap(operationID: String?) async throws -> SeekMap {
        let startedAt = ContinuousClock.now
        _ = try await ensureStructuralStateSnapshot()
        let structuralReady = ContinuousClock.now
        let result = try withStateLock {
            // Re-read under the lock: another publication may have replaced state while this caller awaited the header.
            guard let state = structuralState else { throw MEError(.internalFailure) }
            return structuralSeekMapCache.map(for: state, fileLength: sourceFileLength)
        }
        func milliseconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
        }
        if diagnosticsMode == .detailed { MKVIndexingLog.seek.debug("seek map operation=\(operationID ?? "bootstrap", privacy: .public) revision=\(result.map.revision) reused=\(result.reused) structuralMs=\(milliseconds(startedAt.duration(to: structuralReady))) mapMs=\(milliseconds(structuralReady.duration(to: .now)))") }
        return result.map
    }

    private func hostVisibleDurationSecondsLocked() -> Double? {
        if let containerDuration = cachedContainerDurationSeconds, containerDuration > 0 {
            return containerDuration
        }
        return nil
    }

    func cacheSnapshotAndResolveDuration(_ snapshot: MKVIndexSnapshot) -> Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        cacheSnapshotFields(from: snapshot, mergeSampleData: false)
        return hostVisibleDurationSecondsLocked() ?? 0
    }

    func cacheSnapshotAndResolveTracks(_ snapshot: MKVIndexSnapshot) -> [any METrackReader] {
        stateLock.lock()
        defer { stateLock.unlock() }
        cacheSnapshotFields(from: snapshot, mergeSampleData: false)

        return tracks
    }

    func cacheSnapshotAndResolveMetadataContext(
        _ snapshot: MKVIndexSnapshot
    ) -> (exposedTracks: [MKVTrackModel], fileName: String?, containerMetadata: MKVContainerMetadata?, durationSeconds: Double?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        cacheSnapshotFields(from: snapshot, mergeSampleData: false)
        return (
            exposedTracks: cachedExposedTrackModels,
            fileName: cachedFileName,
            containerMetadata: cachedContainerMetadata,
            durationSeconds: hostVisibleDurationSecondsLocked()
        )
    }

}
