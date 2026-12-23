import Foundation
import OSLog
import MediaReaderCore

public enum IndexingEvent {
    case readinessRequested(fileName: String, intent: IndexingIntent)
    case structuralParseStarted(includeSamples: Bool)
    case structuralParseCompleted(durationSeconds: Double, trackCount: Int)
    case firstFrameReady(source: String)
    case cancellationObserved(requestID: String, intent: IndexingIntent)
    case parallelClusterParseStarted(clusterCount: Int, workerCount: Int)
    case parallelClusterParseCompleted(clusterCount: Int)
    case cueSummary(entries: Int, timeSpanSeconds: Double, trackCoverage: Int)
    case cueFallback(reason: String)
}

public typealias MKVIndexingLog = MediaReaderLog
public typealias MKVDiagnosticsMode = MediaDiagnosticsMode

public extension MediaReaderLog {
    static func emit(_ event: IndexingEvent) {
        guard detailed else { return }
        switch event {
        case let .readinessRequested(fileName, intent):
            readiness.debug(
                "readiness requested file=\(fileName, privacy: .public) intent=\(String(describing: intent), privacy: .public)"
            )
        case let .structuralParseStarted(includeSamples):
            readiness.debug(
                "structural parse started includeSamples=\(includeSamples, privacy: .public)"
            )
        case let .structuralParseCompleted(durationSeconds, trackCount):
            readiness.debug(
                "structural parse completed durationSeconds=\(durationSeconds, privacy: .public) trackCount=\(trackCount, privacy: .public)"
            )
        case let .firstFrameReady(source):
            readiness.debug("first frame ready source=\(source, privacy: .public)")
        case let .cancellationObserved(requestID, intent):
            concurrency.debug(
                "cancellation observed requestID=\(requestID, privacy: .public) intent=\(String(describing: intent), privacy: .public)"
            )
        case let .parallelClusterParseStarted(clusterCount, workerCount):
            indexing.debug(
                "parallel cluster parse started clusterCount=\(clusterCount, privacy: .public) workerCount=\(workerCount, privacy: .public)"
            )
        case let .parallelClusterParseCompleted(clusterCount):
            indexing.debug("parallel cluster parse completed clusterCount=\(clusterCount, privacy: .public)")
        case let .cueSummary(entries, timeSpanSeconds, trackCoverage):
            cues.debug(
                "cue summary entries=\(entries, privacy: .public) timeSpanSeconds=\(timeSpanSeconds, privacy: .public) trackCoverage=\(trackCoverage, privacy: .public)"
            )
        case let .cueFallback(reason):
            cues.info("cue fallback reason=\(reason, privacy: .public)")
        }
    }
}
