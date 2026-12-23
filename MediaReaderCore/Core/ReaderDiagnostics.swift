import Foundation
import OSLog

public extension MediaDiagnosticsMode {
    // The harness uses hard links: no process-global preference changes or media copies.
    static func allForBenchmark(fileName: String) -> Self {
        for mode in [Self.minimal, .detailed, .profiling] {
            if ["mkv", "webm"].contains(where: { fileName.hasSuffix(".reader-\(mode.rawValue)." + $0) }) { return mode }
        }
        return .defaultMode
    }
}

public final class ReaderDiagnostics: @unchecked Sendable {
    public let mode: MediaDiagnosticsMode
    private let lock = NSLock()
    private var counts: [String: Int64] = [:]
    public init(mode: MediaDiagnosticsMode) { self.mode = mode }
    public func record(_ name: String, value: Int64 = 1) {
        guard mode == .profiling else { return }
        lock.lock()
        counts[name, default: 0] += value
        let report = name == "getter" && counts[name, default: 0] % 8192 == 0
        lock.unlock()
        if report { emit() }
    }
    public func observeMaximum(_ name: String, value: Int64) {
        guard mode == .profiling else { return }
        lock.lock(); counts[name] = max(counts[name, default: 0], value); lock.unlock()
    }
    public func snapshot() -> [String: Int64] {
        lock.lock(); defer { lock.unlock() }
        return counts
    }
    public func emit() {
        guard mode == .profiling else { return }
        let values = snapshot().sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        MediaReaderLog.seek.info("Reader profile methodEntries=\(values, privacy: .public)")
    }
}
