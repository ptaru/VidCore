import Foundation
import CoreMedia
import AVFoundation
import MediaExtension
import MKV

protocol SampleCursorHost: AnyObject, Sendable {
    var byteSource: MEByteSource { get }
    var sourceFileLength: Int64 { get }
    var diagnosticsMode: MediaDiagnosticsMode { get }
    var diagnostics: ReaderDiagnostics { get }
    var cursorMailbox: SequentialObservationMailbox? { get }
    var preparedCursorCache: PreparedCursorViewCache { get }
    var cursorAnalysisCache: MediaCursorAnalysisCache { get }
    var cursorStructuralRevision: Int? { get }

    func endSequentialInterest(cursorID: String) async
    func observeSequential(cursorID: String, trackIndex: Int, offset: Int64, seconds: Double, direction: SeekContinuationDirection) async
    func mapIndexingError(_ error: Error) -> Error
}

protocol SampleCursorTrack: AnyObject, Sendable {
    var modelIndex: Int { get }
    var trackID: CMPersistentTrackID { get }
    var mediaType: CMMediaType { get }
    var formatDescription: CMFormatDescription? { get }
    var latestTrackModel: MediaTrackModel { get }
    var timescaleValue: Int { get }
    var frameDurationValue: Int64 { get }
    var samplesPerFrameValue: Int { get }
    var sampleRateValue: Double { get }
    var hasNonTrivialFrameReordering: Bool { get }
    var cursorHost: (any SampleCursorHost)? { get }

    func cursorPreparationState() -> (model: MediaTrackModel, revision: Int)
    func cursorCacheSnapshot() -> MediaCursorCacheSnapshot
    func prepareCursorView(_ snapshot: MediaCursorCacheSnapshot) throws -> PreparedCursorView?
    func expandCursorCache(
        timeline: MediaSampleCoverageTimeline,
        targetSeconds: Double?,
        snapshotAnchorSeconds: Double?,
        forceWindowReload: Bool,
        continuationDirection: SeekContinuationDirection?,
        targetSelection: SeekTargetSelection
    ) async throws -> MediaCursorCacheSnapshot
    func makeCursorSession() -> (any SampleCursorSession)?
    var providesChunkDetails: Bool { get }
    func chunkDetails(forSampleKey key: Int64) -> MESampleCursorChunk?
    /// Resolves a sample step without walking the samples between, or nil when the container cannot prove them.
    func directStep(from key: Int64, by count: Int64, timeline: MediaSampleCoverageTimeline) throws -> DirectCursorStep?
}

/// Direct step result: destination window, landing key and signed distance.
struct DirectCursorStep {
    let snapshot: MediaCursorCacheSnapshot
    let key: Int64
    let moved: Int64
}

extension SampleCursorTrack {
    var providesChunkDetails: Bool { false }
    func chunkDetails(forSampleKey key: Int64) -> MESampleCursorChunk? { nil }
    func directStep(from key: Int64, by count: Int64, timeline: MediaSampleCoverageTimeline) throws -> DirectCursorStep? { nil }
}

/// `anchorOffset` is the anchor's `MediaSample.decodeOrderKey`.
protocol SampleCursorSession: AnyObject, Sendable {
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
    ) async throws -> MediaCursorCacheSnapshot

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
    ) async throws -> MediaCursorCacheSnapshot
}

extension SampleCursorTrack {
    func prepareCursorView(_ snapshot: MediaCursorCacheSnapshot) throws -> PreparedCursorView? {
        try (cursorHost?.preparedCursorCache ?? PreparedCursorViewCache(maximumBytes: 0))
            .prepare(snapshot: snapshot, track: self)
    }
}

extension MKVFormatReader: SampleCursorHost {
    var cursorMailbox: SequentialObservationMailbox? { sequentialMailbox }
    var cursorStructuralRevision: Int? { structuralStateSnapshot()?.revision }
}

extension MKVTrackReader: SampleCursorTrack {
    var cursorHost: (any SampleCursorHost)? { formatReader }

    func makeCursorSession() -> (any SampleCursorSession)? {
        guard let formatReader else { return nil }
        return MKVCursorSession(formatReader: formatReader, trackIndex: modelIndex)
    }
}
