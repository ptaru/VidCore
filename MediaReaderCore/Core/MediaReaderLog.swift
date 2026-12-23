import Foundation
import OSLog

public enum MediaDiagnosticsMode: String, Sendable {
    case minimal, detailed, profiling
    public static var defaultMode: Self {
        #if DEBUG
        return .detailed
        #else
        return .minimal
        #endif
    }
}

public enum MediaReaderLog {
    @TaskLocal public static var mode: MediaDiagnosticsMode = .defaultMode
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
}
