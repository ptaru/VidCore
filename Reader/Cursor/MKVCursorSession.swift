import Foundation
import MediaExtension
import MKV

actor MKVCursorSession: SeekChunkProvider, SampleCursorSession {
    private weak var formatReader: MKVFormatReader?
    private let trackIndex: Int
    private var seekSession: SeekSession?

    init(
        formatReader: MKVFormatReader,
        trackIndex: Int
    ) {
        self.formatReader = formatReader
        self.trackIndex = trackIndex
    }

    /// Supply an existing seek engine for deterministic cursor integration tests.
    init(seekSession: SeekSession, trackIndex: Int) {
        self.formatReader = nil
        self.trackIndex = trackIndex
        self.seekSession = seekSession
    }

    private func makeSeekRequest(
        timeline: MKVTrackReader.SampleCoverageTimeline,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double?,
        forceWindowReload: Bool,
        continuationDirection: SeekContinuationDirection?,
        anchorOffset: Int64?,
        operationID: String?,
        remainingCount: Int64?,
        targetSelection: SeekTargetSelection
    ) -> SeekRequest {
        SeekRequest(
            trackIndex: trackIndex,
            timeline: timeline,
            targetSeconds: targetSeconds,
            snapshotAnchorSeconds: snapshotAnchorSeconds,
            forceReload: forceWindowReload,
            continuationDirection: continuationDirection,
            anchorOffset: anchorOffset, operationID: operationID, remainingCount: remainingCount, targetSelection: targetSelection
        )
    }

    func bootstrap(
        timeline: MKVTrackReader.SampleCoverageTimeline,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double?,
        forceWindowReload: Bool,
        continuationDirection: SeekContinuationDirection? = nil,
        anchorOffset: Int64? = nil,
        operationID: String? = nil,
        remainingCount: Int64? = nil,
        targetSelection: SeekTargetSelection = .floor
    ) async throws -> MKVTrackReader.CursorCacheSnapshot {
        let session = try await ensureSeekSession(operationID: operationID)
        let result = try await session.bootstrap(
            makeSeekRequest(
                timeline: timeline, targetSeconds: targetSeconds, snapshotAnchorSeconds: snapshotAnchorSeconds,
                forceWindowReload: forceWindowReload,
                continuationDirection: continuationDirection, anchorOffset: anchorOffset,
                operationID: operationID, remainingCount: remainingCount, targetSelection: targetSelection
            )
        )
        return result.snapshot
    }

    func expand(
        timeline: MKVTrackReader.SampleCoverageTimeline,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double?,
        forceWindowReload: Bool,
        continuationDirection: SeekContinuationDirection? = nil,
        anchorOffset: Int64? = nil,
        operationID: String? = nil,
        remainingCount: Int64? = nil,
        targetSelection: SeekTargetSelection = .floor
    ) async throws -> MKVTrackReader.CursorCacheSnapshot {
        let session = try await ensureSeekSession(operationID: operationID)
        let result = try await session.expand(
            makeSeekRequest(
                timeline: timeline, targetSeconds: targetSeconds, snapshotAnchorSeconds: snapshotAnchorSeconds,
                forceWindowReload: forceWindowReload,
                continuationDirection: continuationDirection, anchorOffset: anchorOffset,
                operationID: operationID, remainingCount: remainingCount, targetSelection: targetSelection
            )
        )
        return result.snapshot
    }

    private func ensureSeekSession(operationID: String?) async throws -> SeekSession {
        if let seekSession {
            return seekSession
        }
        guard let formatReader else { throw MEError(.internalFailure) }
        let seekMap = try await formatReader.ensureStructuralSeekMap(operationID: operationID)
        if let seekSession { return seekSession }
        let fileLength = seekMap.fileLength
        let session = SeekSession(
            seekMap: seekMap,
            trackIndex: trackIndex,
            fileLength: fileLength,
            chunkProvider: self,
            seededSamples: [],
            analysisCache: formatReader.cursorAnalysisCache
        )
        self.seekSession = session
        return session
    }

    func cachedAdjacentChunk(trackIndex: Int, anchorOffset: Int64, direction: SeekContinuationDirection) async throws -> MKVSampleChunk? {
        guard let formatReader else { return nil }
        return await formatReader.cachedAdjacentChunk(trackIndex: trackIndex, anchorOffset: anchorOffset, direction: direction)
    }

    func endSequentialInterest(cursorID: String) async {
        await formatReader?.endSequentialInterest(cursorID: cursorID)
    }

    func observeSequential(cursorID: String, offset: Int64, seconds: Double, direction: SeekContinuationDirection) async {
        await formatReader?.observeSequential(cursorID: cursorID, trackIndex: trackIndex, offset: offset, seconds: seconds, direction: direction)
    }

    func requestChunk(for request: SeekRequest, range: Range<Int64>) async throws -> MKVSampleChunk {
        guard let formatReader else { throw MEError(.internalFailure) }
        return try await formatReader.requestSampleChunk(for: request, range: range)
    }

    func requestChunk(
        range: Range<Int64>,
        trackIndex: Int,
        targetPTS: Double?,
        targetSeconds: Double?,
        timeline: MKVTrackReader.SampleCoverageTimeline,
        continuationDirection: SeekContinuationDirection?
    ) async throws -> MKVSampleChunk {
        guard let formatReader else { throw MEError(.internalFailure) }
        let request = SeekRequest(trackIndex: trackIndex, timeline: timeline, targetSeconds: targetSeconds,
            snapshotAnchorSeconds: targetSeconds, forceReload: false,
            continuationDirection: continuationDirection)
        return try await formatReader.requestSampleChunk(for: request, range: range)
    }
}
