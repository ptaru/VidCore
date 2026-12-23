import Foundation
import MediaExtension
import MKV
import OSLog

/// Owned by the format reader under its state lock; sessions get value copies, so enrichment cannot affect
/// another's map.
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

enum TrackCursorFactory {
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
        let snapshot: MediaCursorCacheSnapshot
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

    private static func presentationBootstrapKey(track: any SampleCursorTrack, format: any SampleCursorHost,
                                                  trackIndex: Int, target: Double) -> PresentationBootstrapKey? {
        guard target.isFinite, let structuralRevision = format.cursorStructuralRevision else { return nil }
        let state = track.cursorPreparationState()
        return .init(source: ObjectIdentifier(format.byteSource),
            projectionSource: track.cursorHost.map { ObjectIdentifier($0.byteSource) }, sourceLength: format.sourceFileLength,
            trackReader: ObjectIdentifier(track), trackIndex: trackIndex, structuralRevision: structuralRevision,
            trackRevision: state.revision, targetSeconds: target,
            scale: state.model.audioSampleClock ?? max(1, state.model.timescale),
            configuration: .init(model: state.model))
    }

    private static func preparePresentationBootstrapErased(
        trackReader: any SampleCursorTrack, requestedPTS: Double, key: PresentationBootstrapKey?,
        previous: PresentationBootstrap?, makeSession: () -> any SampleCursorSession,
        currentKey: (() -> PresentationBootstrapKey?)? = nil,
        bootstrap: (any SampleCursorSession) async throws -> MediaCursorCacheSnapshot
    ) async throws -> (session: any SampleCursorSession, prepared: PresentationBootstrap, reused: Bool) {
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

    /// Session creation stays per request even on reuse; a fresh session refills beside its exact cursor
    /// anchor, like a copied cursor.
    static func preparePresentationBootstrap<Session: SampleCursorSession>(
        trackReader: any SampleCursorTrack, requestedPTS: Double, key: PresentationBootstrapKey?,
        previous: PresentationBootstrap?, makeSession: () -> Session,
        currentKey: (() -> PresentationBootstrapKey?)? = nil,
        bootstrap: (Session) async throws -> MediaCursorCacheSnapshot
    ) async throws -> (session: Session, prepared: PresentationBootstrap, reused: Bool) {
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
        trackReader: any SampleCursorTrack,
        formatReader: (any SampleCursorHost)?,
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
        trackReader: any SampleCursorTrack, formatReader: any SampleCursorHost, trackIndex: Int,
        requestedPTS: Double, previous: PresentationBootstrap?, operationID: String,
        requestedAt: ContinuousClock.Instant?,
        completionHandler: HostCompletion<(any MESampleCursor)?>
    ) async -> PresentationBootstrap? {
        await MediaReaderLog.$mode.withValue(formatReader.diagnosticsMode) {
            let queueMs = requestedAt.map { milliseconds($0.duration(to: .now)) } ?? 0
            do {
                guard let session = trackReader.makeCursorSession() else {
                    completionHandler(nil, formatReader.mapIndexingError(MEError(.internalFailure)))
                    return nil
                }
                let preparationStart = MediaReaderLog.detailed ? ContinuousClock.now : nil
                let key = presentationBootstrapKey(track: trackReader, format: formatReader, trackIndex: trackIndex, target: requestedPTS)
                let result = try await preparePresentationBootstrapErased(trackReader: trackReader, requestedPTS: requestedPTS,
                    key: key, previous: previous,
                    makeSession: { session },
                    currentKey: { presentationBootstrapKey(track: trackReader, format: formatReader, trackIndex: trackIndex, target: requestedPTS) },
                    bootstrap: { session in
                        try await session.bootstrap(timeline: .presentation, targetSeconds: requestedPTS,
                            snapshotAnchorSeconds: requestedPTS, forceWindowReload: false,
                            continuationDirection: nil, anchorOffset: nil, operationID: operationID,
                            remainingCount: nil, targetSelection: .floor)
                    })
                let preparationMs = preparationStart.map { milliseconds($0.duration(to: .now)) } ?? 0
                formatReader.diagnostics.record(result.reused ? "bootstrapReuse" : "bootstrapPreparation")
                let prepared = result.prepared
                // Publication/conversion changes during an await prevent further reuse; the completed cursor keeps its immutable proven view.
                let retainedKey = prepared.key == presentationBootstrapKey(track: trackReader, format: formatReader, trackIndex: trackIndex, target: requestedPTS) ? prepared.key : nil
                let cursor = SampleCursor(trackReader: trackReader, startIndex: prepared.startIndex,
                    cursorSession: result.session, initialCache: prepared.snapshot, preparedView: prepared.view)
                if MediaReaderLog.detailed { MediaReaderLog.seek.debug("cursor preparation operation=\(operationID, privacy: .public) track=\(trackIndex) queueMs=\(queueMs) preparationMs=\(preparationMs) reused=\(result.reused) totalMs=\(requestedAt.map { milliseconds($0.duration(to: .now)) } ?? 0) samples=\(prepared.snapshot.samples.count)") }
                completionHandler(cursor, nil)
                return PresentationBootstrap(key: retainedKey, snapshot: prepared.snapshot,
                    startIndex: prepared.startIndex, view: prepared.view)
            } catch {
                if MediaReaderLog.detailed { MediaReaderLog.seek.debug("cursor preparation failed operation=\(operationID, privacy: .public) track=\(trackIndex) queueMs=\(queueMs) totalMs=\(requestedAt.map { milliseconds($0.duration(to: .now)) } ?? 0)") }
                completionHandler(nil, formatReader.mapIndexingError(error))
                return nil
            }
        }
    }

    static func generateBootstrapCursor(
        trackReader: any SampleCursorTrack,
        formatReader: (any SampleCursorHost)?,
        trackIndex: Int,
        timeline: MediaSampleCoverageTimeline = .presentation,
        targetPresentationSeconds: Double?,
        snapshotAnchorPTS: Double?,
        startIndexResolver: @escaping @Sendable (MediaCursorCacheSnapshot) -> Int,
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
        trackReader: any SampleCursorTrack,
        formatReader: any SampleCursorHost,
        trackIndex: Int,
        timeline: MediaSampleCoverageTimeline,
        targetPresentationSeconds: Double?,
        snapshotAnchorPTS: Double?,
        startIndexResolver: @escaping @Sendable (MediaCursorCacheSnapshot) -> Int,
        completionHandler: HostCompletion<(any MESampleCursor)?>
    ) async {
        await MediaReaderLog.$mode.withValue(formatReader.diagnosticsMode) {
            do {
                guard let cursorSession = trackReader.makeCursorSession() else {
                    completionHandler(nil, formatReader.mapIndexingError(MEError(.internalFailure)))
                    return
                }
                let cacheSnapshot = try await cursorSession.bootstrap(
                    timeline: timeline,
                    targetSeconds: targetPresentationSeconds,
                    snapshotAnchorSeconds: snapshotAnchorPTS,
                    forceWindowReload: false,
                    continuationDirection: nil,
                    anchorOffset: nil,
                    operationID: nil,
                    remainingCount: nil,
                    targetSelection: .floor
                )
                let samples = cacheSnapshot.samples
                guard !samples.isEmpty else {
                    completionHandler(nil, MEError(.noSamples))
                    return
                }

                let startIndex = startIndexResolver(cacheSnapshot)
                let cursor = SampleCursor(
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
        snapshot: MediaCursorCacheSnapshot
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

typealias MKVTrackCursorFactory = TrackCursorFactory
