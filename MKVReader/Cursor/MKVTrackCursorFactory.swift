import Foundation
import MediaExtension
import MKV
import OSLog

/// Owned by the format reader and accessed only under its state lock. Sessions
/// receive value copies; enrichment of one session cannot modify another's map.
struct MKVStructuralSeekMapCache {
    private var cached: SeekMap?

    mutating func invalidate() { cached = nil }

    mutating func map(for structural: MKVStructuralState, fileLength: Int64) -> (map: SeekMap, reused: Bool) {
        let length = max(1, fileLength)
        if let cached, cached.revision == structural.revision, cached.fileLength == length {
            return (cached, true)
        }
        let map = SeekMapBuilder().buildMinimal(from: structural, fileLength: length, revision: structural.revision)
        cached = map
        return (map, false)
    }
}

enum MKVTrackCursorFactory {
    struct PresentationBootstrapKey: Hashable {
        // Only presentation-floor creation uses this path; decode/head/tail bootstrap policies cannot share its result.
        let source: ObjectIdentifier
        let projectionSource: ObjectIdentifier?
        let sourceLength: Int64
        let trackReader: ObjectIdentifier
        let trackIndex: Int
        let structuralRevision: Int
        let trackRevision: Int
        let targetSeconds: Double
        let scale: Int
        let configuration: PreparedCursorViewCache.Configuration
    }

    /// Immutable fields with no mutable session/cursor/observation identity; retained only while one track's queue drains.
    struct PresentationBootstrap: Sendable {
        let key: PresentationBootstrapKey?
        let snapshot: MKVTrackReader.CursorCacheSnapshot
        let startIndex: Int
        let view: PreparedCursorView?
    }

    actor PresentationCursorRequestScheduler {
        struct Key: Hashable {
            let formatReaderID: ObjectIdentifier
            let trackIndex: Int
        }
        typealias Operation = @Sendable (PresentationBootstrap?) async -> PresentationBootstrap?
        private var queues: [Key: [Operation]] = [:]
        private var activeKeys: Set<Key> = []

        func enqueue(key: Key, operation: @escaping Operation) {
            queues[key, default: []].append(operation)
            guard !activeKeys.contains(key) else { return }
            activeKeys.insert(key)
            Task { await processQueue(for: key) }
        }

        func isIdle(for key: Key) -> Bool { !activeKeys.contains(key) }

        private func processQueue(for key: Key) async {
            var prepared: PresentationBootstrap?
            while true {
                guard var queue = queues[key], !queue.isEmpty else {
                    activeKeys.remove(key)
                    queues.removeValue(forKey: key)
                    return // Releases the sole queue-local prepared result.
                }
                // Preserve the existing newest-pending-first ordering.
                let operation = queue.removeLast()
                if queue.isEmpty { queues.removeValue(forKey: key) }
                else { queues[key] = queue }
                prepared = await operation(prepared)
            }
        }
    }

    private static let presentationCursorRequestScheduler = PresentationCursorRequestScheduler()

    private static func presentationBootstrapKey(track: MKVTrackReader, format: MKVFormatReader,
                                                  trackIndex: Int, target: Double) -> PresentationBootstrapKey? {
        guard target.isFinite, let structural = format.structuralStateSnapshot() else { return nil }
        let state = track.cursorPreparationState()
        return .init(source: ObjectIdentifier(format.byteSource),
            projectionSource: track.formatReader.map { ObjectIdentifier($0.byteSource) }, sourceLength: format.sourceFileLength,
            trackReader: ObjectIdentifier(track), trackIndex: trackIndex, structuralRevision: structural.revision,
            trackRevision: state.revision, targetSeconds: target,
            scale: state.model.codec == "A_OPUS" ? 48_000 : max(1, state.model.timescale),
            configuration: .init(model: state.model))
    }

    /// Session creation remains per request even on reuse; a fresh session refills beside its exact cursor anchor,
    /// just as a copied cursor does.
    static func preparePresentationBootstrap(
        trackReader: MKVTrackReader, requestedPTS: Double, key: PresentationBootstrapKey?,
        previous: PresentationBootstrap?, makeSession: () -> MKVCursorSession,
        currentKey: (() -> PresentationBootstrapKey?)? = nil,
        bootstrap: (MKVCursorSession) async throws -> MKVTrackReader.CursorCacheSnapshot
    ) async throws -> (session: MKVCursorSession, prepared: PresentationBootstrap, reused: Bool) {
        try Task.checkCancellation()
        let session = makeSession()
        let lookupKey: PresentationBootstrapKey?
        if let currentKey { lookupKey = currentKey() } else { lookupKey = key }
        if requestedPTS.isFinite, let key = lookupKey, key.targetSeconds == requestedPTS, let previous, previous.key == key {
            return (session, previous, true)
        }
        let snapshot = try await bootstrap(session)
        try Task.checkCancellation()
        guard !snapshot.samples.isEmpty else { throw MEError(.noSamples) }
        let startIndex = startDecodeIndexForPresentationTarget(targetSeconds: requestedPTS, snapshot: snapshot)
        let view = try trackReader.prepareCursorView(snapshot)
        let retainedKey: PresentationBootstrapKey?
        if let currentKey { retainedKey = lookupKey == currentKey() ? lookupKey : nil }
        else { retainedKey = lookupKey }
        let prepared = PresentationBootstrap(key: retainedKey, snapshot: snapshot, startIndex: startIndex, view: view)
        return (session, prepared, false)
    }

    static func generatePresentationCursor(
        trackReader: MKVTrackReader,
        formatReader: MKVFormatReader?,
        trackIndex: Int,
        requestedPTS: Double,
        completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void
    ) {
        let requestedAt = formatReader?.diagnosticsMode == .detailed ? ContinuousClock.now : nil
        guard let formatReader else {
            completionHandler(nil, MEError(.internalFailure))
            return
        }

        let completionHandler = HostCompletion(completionHandler)
        Task {
            await presentationCursorRequestScheduler.enqueue(
                key: .init(formatReaderID: ObjectIdentifier(formatReader), trackIndex: trackIndex)
            ) { previous in
                await buildPresentationCursor(trackReader: trackReader, formatReader: formatReader,
                    trackIndex: trackIndex, requestedPTS: requestedPTS, previous: previous,
                    operationID: formatReader.diagnosticsMode == .detailed ? UUID().uuidString : "cursor",
                    requestedAt: requestedAt, completionHandler: completionHandler)
            }
        }
    }

    private static func buildPresentationCursor(
        trackReader: MKVTrackReader, formatReader: MKVFormatReader, trackIndex: Int,
        requestedPTS: Double, previous: PresentationBootstrap?, operationID: String,
        requestedAt: ContinuousClock.Instant?,
        completionHandler: HostCompletion<(any MESampleCursor)?>
    ) async -> PresentationBootstrap? {
        await MKVIndexingLog.$mode.withValue(formatReader.diagnosticsMode) {
            let queueMs = requestedAt.map { milliseconds($0.duration(to: .now)) } ?? 0
            do {
                let preparationStart = MKVIndexingLog.detailed ? ContinuousClock.now : nil
                let key = presentationBootstrapKey(track: trackReader, format: formatReader, trackIndex: trackIndex, target: requestedPTS)
                let result = try await preparePresentationBootstrap(trackReader: trackReader, requestedPTS: requestedPTS,
                    key: key, previous: previous,
                    makeSession: { MKVCursorSession(formatReader: formatReader, trackIndex: trackIndex) },
                    currentKey: { presentationBootstrapKey(track: trackReader, format: formatReader, trackIndex: trackIndex, target: requestedPTS) },
                    bootstrap: { session in
                        try await session.bootstrap(timeline: .presentation, targetSeconds: requestedPTS,
                            snapshotAnchorSeconds: requestedPTS, forceWindowReload: false,
                            continuationDirection: nil, operationID: operationID)
                    })
                let preparationMs = preparationStart.map { milliseconds($0.duration(to: .now)) } ?? 0
                formatReader.diagnostics.record(result.reused ? "bootstrapReuse" : "bootstrapPreparation")
                let prepared = result.prepared
                // Publication/conversion changes during an await prevent further reuse; the completed cursor keeps its immutable proven view.
                let retainedKey = prepared.key == presentationBootstrapKey(track: trackReader, format: formatReader, trackIndex: trackIndex, target: requestedPTS) ? prepared.key : nil
                let cursor = MKVSampleCursor(trackReader: trackReader, startIndex: prepared.startIndex,
                    cursorSession: result.session, initialCache: prepared.snapshot, preparedView: prepared.view)
                if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug("cursor preparation operation=\(operationID, privacy: .public) track=\(trackIndex) queueMs=\(queueMs) preparationMs=\(preparationMs) reused=\(result.reused) totalMs=\(requestedAt.map { milliseconds($0.duration(to: .now)) } ?? 0) samples=\(prepared.snapshot.samples.count)") }
                completionHandler(cursor, nil)
                return PresentationBootstrap(key: retainedKey, snapshot: prepared.snapshot,
                    startIndex: prepared.startIndex, view: prepared.view)
            } catch {
                if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug("cursor preparation failed operation=\(operationID, privacy: .public) track=\(trackIndex) queueMs=\(queueMs) totalMs=\(requestedAt.map { milliseconds($0.duration(to: .now)) } ?? 0)") }
                completionHandler(nil, formatReader.mapIndexingError(error))
                return nil
            }
        }
    }

    static func generateBootstrapCursor(
        trackReader: MKVTrackReader,
        formatReader: MKVFormatReader?,
        trackIndex: Int,
        timeline: MKVTrackReader.SampleCoverageTimeline = .presentation,
        targetPresentationSeconds: Double?,
        snapshotAnchorPTS: Double?,
        startIndexResolver: @escaping @Sendable (MKVTrackReader.CursorCacheSnapshot) -> Int,
        completionHandler: @escaping ((any MESampleCursor)?, (any Error)?) -> Void
    ) {
        guard let formatReader else {
            completionHandler(nil, MEError(.internalFailure))
            return
        }

        let completionHandler = HostCompletion(completionHandler)
        Task {
            await buildBootstrapCursor(
                trackReader: trackReader,
                formatReader: formatReader,
                trackIndex: trackIndex,
                timeline: timeline,
                targetPresentationSeconds: targetPresentationSeconds,
                snapshotAnchorPTS: snapshotAnchorPTS,
                startIndexResolver: startIndexResolver,
                completionHandler: completionHandler
            )
        }
    }

    private static func buildBootstrapCursor(
        trackReader: MKVTrackReader,
        formatReader: MKVFormatReader,
        trackIndex: Int,
        timeline: MKVTrackReader.SampleCoverageTimeline,
        targetPresentationSeconds: Double?,
        snapshotAnchorPTS: Double?,
        startIndexResolver: @escaping @Sendable (MKVTrackReader.CursorCacheSnapshot) -> Int,
        completionHandler: HostCompletion<(any MESampleCursor)?>
    ) async {
        await MKVIndexingLog.$mode.withValue(formatReader.diagnosticsMode) {
            do {
                let cursorSession = MKVCursorSession(
                    formatReader: formatReader,
                    trackIndex: trackIndex
                )
                let cacheSnapshot = try await cursorSession.bootstrap(
                    timeline: timeline,
                    targetSeconds: targetPresentationSeconds,
                    snapshotAnchorSeconds: snapshotAnchorPTS,
                    forceWindowReload: false,
                    continuationDirection: nil
                )
                let samples = cacheSnapshot.samples
                guard !samples.isEmpty else {
                    completionHandler(nil, MEError(.noSamples))
                    return
                }

                let startIndex = startIndexResolver(cacheSnapshot)
                let cursor = MKVSampleCursor(
                    trackReader: trackReader,
                    startIndex: startIndex,
                    cursorSession: cursorSession,
                    initialCache: cacheSnapshot,
                    preparedView: try trackReader.prepareCursorView(cacheSnapshot)
                )
                completionHandler(cursor, nil)
            } catch {
                let mapped = formatReader.mapIndexingError(error)
                completionHandler(nil, mapped)
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    static func startDecodeIndexForPresentationTarget(
        targetSeconds: Double,
        snapshot: MKVTrackReader.CursorCacheSnapshot
    ) -> Int {
        startDecodeIndexForPresentationTarget(
            targetSeconds: targetSeconds,
            presentationPTSByPosition: snapshot.presentationPTSByPosition,
            presentationOrderDecodeIndices: snapshot.presentationOrderDecodeIndices
        )
    }

    private static func startDecodeIndexForPresentationTarget(
        targetSeconds: Double,
        presentationPTSByPosition: [Double],
        presentationOrderDecodeIndices: [Int]
    ) -> Int {
        guard !presentationOrderDecodeIndices.isEmpty else { return 0 }
        if targetSeconds == .infinity { return presentationOrderDecodeIndices.last! }
        guard targetSeconds.isFinite else {
            return 0
        }
        var low = 0
        var high = presentationPTSByPosition.count - 1
        var lastAtOrBeforePosition = -1
        while low <= high {
            let mid = (low + high) / 2
            if presentationPTSByPosition[mid] <= targetSeconds {
                lastAtOrBeforePosition = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let startPosition = lastAtOrBeforePosition >= 0 ? lastAtOrBeforePosition : 0
        return presentationOrderDecodeIndices[startPosition]
    }
}
