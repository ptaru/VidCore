import Foundation
import MediaExtension
import MKV
import OSLog

/// Sendable: every counter is read and written under `lock`.
private final class AdapterReadTelemetry: @unchecked Sendable {
    static let shared = AdapterReadTelemetry()

    private let lock = NSLock()
    private var readCount = 0
    private var totalBytes: Int64 = 0
    private var totalElapsedMs = 0.0
    private var maxElapsedMs = 0.0
    private var slowReadCount = 0
    private var lastSummaryReadCount = 0

    private static let summaryReadStride = 128
    private static let slowReadThresholdMs = 2.0

    func record(fileName: String, requestedLength: Int, deliveredLength: Int, offset: Int64, elapsedMs: Double) {
        var shouldEmitSummary = false
        var summaryReadCount = 0
        var summaryTotalBytes: Int64 = 0
        var summaryTotalMs = 0.0
        var summaryMaxMs = 0.0
        var summarySlowReadCount = 0

        lock.lock()
        readCount += 1
        totalBytes += Int64(max(0, deliveredLength))
        totalElapsedMs += max(0.0, elapsedMs)
        maxElapsedMs = max(maxElapsedMs, elapsedMs)
        if elapsedMs >= Self.slowReadThresholdMs {
            slowReadCount += 1
        }
        if (readCount - lastSummaryReadCount) >= Self.summaryReadStride {
            shouldEmitSummary = true
            lastSummaryReadCount = readCount
            summaryReadCount = readCount
            summaryTotalBytes = totalBytes
            summaryTotalMs = totalElapsedMs
            summaryMaxMs = maxElapsedMs
            summarySlowReadCount = slowReadCount
        }
        lock.unlock()

        if shouldEmitSummary {
            let avgMs = summaryReadCount > 0 ? (summaryTotalMs / Double(summaryReadCount)) : 0.0
            MKVIndexingLog.seek.debug(
                "byteSource.read.summary file=\(fileName, privacy: .public) readCount=\(summaryReadCount, privacy: .public) totalBytes=\(summaryTotalBytes, privacy: .public) totalMs=\(summaryTotalMs, privacy: .public) avgMs=\(avgMs, privacy: .public) maxMs=\(summaryMaxMs, privacy: .public) slowReadCount=\(summarySlowReadCount, privacy: .public) slowThresholdMs=\(Self.slowReadThresholdMs, privacy: .public)"
            )
        }

        if elapsedMs >= 10.0 {
            MKVIndexingLog.seek.debug(
                "byteSource.read.slow offset=\(offset, privacy: .public) requestedLength=\(requestedLength, privacy: .public) deliveredLength=\(deliveredLength, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
            )
        }
    }
}

struct MEByteSourceAdapter: MKVByteSource {
    let base: MEByteSource

    // Source name and length are immutable; fetching them from the host per read adds IPC overhead
    // before the parsing worker resumes. Reader uses a fixed source, so retain this adapter for its lifetime.
    let diagnosticsMode: MKVDiagnosticsMode
    let fileName: String
    let fileLength: Int64

    init(base: MEByteSource) {
        self.base = base
        self.fileName = base.fileName
        self.fileLength = base.fileLength
        self.diagnosticsMode = MKVDiagnosticsMode.allForBenchmark(fileName: self.fileName)
    }

    func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
        guard diagnosticsMode == .detailed else {
            base.read(length: length, from: offset, completionHandler: completionHandler)
            return
        }
        let startedAt = DispatchTime.now().uptimeNanoseconds
        base.read(length: length, from: offset) { data, error in
            let finishedAt = DispatchTime.now().uptimeNanoseconds
            let elapsedNs = finishedAt >= startedAt ? (finishedAt - startedAt) : 0
            let elapsedMs = Double(elapsedNs) / 1_000_000.0
            AdapterReadTelemetry.shared.record(
                fileName: self.fileName,
                requestedLength: length,
                deliveredLength: data?.count ?? 0,
                offset: offset,
                elapsedMs: elapsedMs
            )
            completionHandler(data, error)
        }
    }
}
