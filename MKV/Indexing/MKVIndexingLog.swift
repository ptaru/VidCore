import Foundation
import OSLog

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

public enum MKVDiagnosticsMode: String, Sendable {
    case minimal, detailed, profiling
    public static var defaultMode: Self {
        #if DEBUG
        return .detailed
        #else
        return .minimal
        #endif
    }
}

public enum MKVIndexingLog {
    @TaskLocal public static var mode: MKVDiagnosticsMode = .defaultMode
    public static var detailed: Bool { mode == .detailed }
    /// Instrumentation clocks are disabled independently of scheduling clocks.
    public static var diagnosticDate: Date { detailed ? Date() : Date(timeIntervalSinceReferenceDate: 0) }

    public static let subsystem = "uk.tarun.vidcore"
    public static let indexing = Logger(subsystem: subsystem, category: "MKVIndexing")
    public static let readiness = Logger(subsystem: subsystem, category: "MKVIndexing.Readiness")
    public static let seek = Logger(subsystem: subsystem, category: "MKVIndexing.Seek")
    public static let cues = Logger(subsystem: subsystem, category: "MKVIndexing.Cues")
    public static let cache = Logger(subsystem: subsystem, category: "MKVIndexing.Cache")
    public static let concurrency = Logger(subsystem: subsystem, category: "MKVIndexing.Concurrency")
    public static func emit(_ event: IndexingEvent) {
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
