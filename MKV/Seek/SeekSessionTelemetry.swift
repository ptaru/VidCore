import Foundation
import OSLog
import MediaReaderCore

/// Session resolve counters and throttled metrics; adaptive continuation state stays with `SeekSession` as it
/// feeds planning.
struct SeekSessionTelemetry {
    private struct Metrics {
        var requestCount: Int = 0
        var coverageCacheHitCount: Int = 0
        var continuationRequestCount: Int = 0
        var boundaryPinnedCount: Int = 0
        var failureCount: Int = 0
        var retryAttemptTotal: Int = 0
        var plannedByteTotal: Int64 = 0
        var loadedByteTotal: Int64 = 0
        var lastSummaryDate: Date = .distantPast
    }

    /// Read-only accounting view for diagnostics and focused tests.
    struct Summary: Equatable {
        let requestCount: Int
        let coverageCacheHitCount: Int
        let continuationRequestCount: Int
        let boundaryPinnedCount: Int
        let failureCount: Int
        let retryAttemptTotal: Int
        let plannedByteTotal: Int64
        let loadedByteTotal: Int64
    }

    struct EvaluationSummary: Sendable, Equatable {
        var evaluationCount = 0
        var reuseCount = 0
        var preparationSeconds: Double = 0
    }

    private(set) var evaluationSummary = EvaluationSummary()
    private var lastEvaluationSummaryDate = Date.distantPast

    mutating func recordEvaluations(_ summary: EvaluationSummary) {
        guard MKVIndexingLog.mode != .minimal else { return }
        evaluationSummary.evaluationCount += summary.evaluationCount
        evaluationSummary.reuseCount += summary.reuseCount
        evaluationSummary.preparationSeconds += summary.preparationSeconds
        let now = Date()
        guard now.timeIntervalSince(lastEvaluationSummaryDate) >= 10 else { return }
        lastEvaluationSummaryDate = now
        let count = evaluationSummary.evaluationCount
        let reused = evaluationSummary.reuseCount
        let preparationMs = evaluationSummary.preparationSeconds * 1000
        MKVIndexingLog.seek.info("[Seek] Evaluation Metrics | evaluationCount: \(count, privacy: .public) | reuseCount: \(reused, privacy: .public) | preparationMs: \(preparationMs, privacy: .public)")
    }

    private var metrics = Metrics()
    private var resolveCounter: Int64 = 0

    var summary: Summary {
        Summary(
            requestCount: metrics.requestCount,
            coverageCacheHitCount: metrics.coverageCacheHitCount,
            continuationRequestCount: metrics.continuationRequestCount,
            boundaryPinnedCount: metrics.boundaryPinnedCount,
            failureCount: metrics.failureCount,
            retryAttemptTotal: metrics.retryAttemptTotal,
            plannedByteTotal: metrics.plannedByteTotal,
            loadedByteTotal: metrics.loadedByteTotal
        )
    }

    mutating func beginResolve(for request: SeekRequest) -> Int64 {
        resolveCounter &+= 1
        metrics.requestCount += 1
        if request.continuationDirection != nil {
            metrics.continuationRequestCount += 1
        }
        return resolveCounter
    }

    mutating func recordSuccess(
        resolveID: Int64,
        request: SeekRequest,
        startDate: Date,
        usedCoverageCache: Bool,
        plannedRanges: [Range<Int64>],
        result: SeekResult,
        windowSampleCount: Int
    ) {
        if usedCoverageCache {
            metrics.coverageCacheHitCount += 1
        }
        if result.proof.status == .boundaryPinned {
            metrics.boundaryPinnedCount += 1
        }
        metrics.retryAttemptTotal += max(0, result.attempts)
        metrics.plannedByteTotal += SeekProbePlanner.totalBytes(plannedRanges)
        metrics.loadedByteTotal += SeekProbePlanner.totalBytes(result.loadedRanges)

        let elapsedMs = Date().timeIntervalSince(startDate) * 1000
        let loadedBytes = SeekProbePlanner.totalBytes(result.loadedRanges)
        let plannedBytes = SeekProbePlanner.totalBytes(plannedRanges)
        if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug(
            "[Seek] Resolve Complete | id: \(resolveID, privacy: .public) | track: \(request.trackIndex, privacy: .public) | timeline: \(String(describing: request.timeline), privacy: .public) | targetSeconds: \(String(describing: request.targetSeconds), privacy: .public) | continuation: \(String(describing: request.continuationDirection), privacy: .public) | forceReload: \(request.forceReload, privacy: .public) | usedCoverageCache: \(usedCoverageCache, privacy: .public) | plannedRangeCount: \(plannedRanges.count, privacy: .public) | plannedBytes: \(plannedBytes, privacy: .public) | loadedRangeCount: \(result.loadedRanges.count, privacy: .public) | loadedBytes: \(loadedBytes, privacy: .public) | attempts: \(result.attempts, privacy: .public) | proofStatus: \(String(describing: result.proof.status), privacy: .public) | proofReason: \(result.proof.reason, privacy: .public) | sampledCount: \(result.proof.sampledCount, privacy: .public) | windowSampleCount: \(windowSampleCount, privacy: .public) | elapsedMs: \(elapsedMs, privacy: .public)"
        ) }
        emitSummaryIfDue()
    }

    mutating func recordFailure(
        resolveID: Int64,
        request: SeekRequest,
        startDate: Date,
        plannedRanges: [Range<Int64>],
        loadedRanges: [Range<Int64>],
        attempts: Int,
        error: Error
    ) {
        metrics.failureCount += 1
        metrics.retryAttemptTotal += max(0, attempts)
        metrics.plannedByteTotal += SeekProbePlanner.totalBytes(plannedRanges)
        metrics.loadedByteTotal += SeekProbePlanner.totalBytes(loadedRanges)

        let elapsedMs = Date().timeIntervalSince(startDate) * 1000
        let loadedBytes = SeekProbePlanner.totalBytes(loadedRanges)
        let plannedBytes = SeekProbePlanner.totalBytes(plannedRanges)
        MKVIndexingLog.seek.error(
            "[Seek] Resolve Failed | id: \(resolveID, privacy: .public) | track: \(request.trackIndex, privacy: .public) | timeline: \(String(describing: request.timeline), privacy: .public) | targetSeconds: \(String(describing: request.targetSeconds), privacy: .public) | continuation: \(String(describing: request.continuationDirection), privacy: .public) | forceReload: \(request.forceReload, privacy: .public) | plannedRangeCount: \(plannedRanges.count, privacy: .public) | plannedBytes: \(plannedBytes, privacy: .public) | loadedRangeCount: \(loadedRanges.count, privacy: .public) | loadedBytes: \(loadedBytes, privacy: .public) | attempts: \(attempts, privacy: .public) | elapsedMs: \(elapsedMs, privacy: .public) | error: \(String(describing: error), privacy: .public)"
        )
        emitSummaryIfDue(force: true)
    }

    func logRetryDecision(
        resolveID: Int64,
        request: SeekRequest,
        attempt: Int,
        loadedRange: Range<Int64>?,
        proof: CoverageProof?,
        remainingPlannedRangeCount: Int,
        mode: String
    ) {
        let loadedRangeLower = loadedRange?.lowerBound ?? -1
        let loadedRangeUpper = loadedRange?.upperBound ?? -1
        let loadedBytes = loadedRange.map { max(Int64(0), $0.upperBound - $0.lowerBound) } ?? 0
        let proofStatus = proof.map { String(describing: $0.status) } ?? "nil"
        let proofReason = proof?.reason ?? "no proof"
        let observedGapSeconds = proof?.observedGapSeconds ?? -1
        let acceptedGapSeconds = proof?.acceptedGapSeconds ?? -1
        let sampledCount = proof?.sampledCount ?? 0

        if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug(
            "[Seek] Retry Decision | id: \(resolveID, privacy: .public) | track: \(request.trackIndex, privacy: .public) | timeline: \(String(describing: request.timeline), privacy: .public) | targetSeconds: \(String(describing: request.targetSeconds), privacy: .public) | continuation: \(String(describing: request.continuationDirection), privacy: .public) | mode: \(mode, privacy: .public) | attempt: \(attempt, privacy: .public) | remainingPlannedRangeCount: \(remainingPlannedRangeCount, privacy: .public) | loadedRangeStart: \(loadedRangeLower, privacy: .public) | loadedRangeEnd: \(loadedRangeUpper, privacy: .public) | loadedBytes: \(loadedBytes, privacy: .public) | proofStatus: \(proofStatus, privacy: .public) | proofReason: \(proofReason, privacy: .public) | observedGapSeconds: \(observedGapSeconds, privacy: .public) | acceptedGapSeconds: \(acceptedGapSeconds, privacy: .public) | sampledCount: \(sampledCount, privacy: .public)"
        ) }
    }

    mutating func emitSummaryIfDue(force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(metrics.lastSummaryDate) < 10 {
            return
        }
        metrics.lastSummaryDate = now

        let requestCount = max(1, metrics.requestCount)
        let coverageCacheHitRate = Double(metrics.coverageCacheHitCount) / Double(requestCount)
        let boundaryPinRate = Double(metrics.boundaryPinnedCount) / Double(requestCount)
        let failureRate = Double(metrics.failureCount) / Double(requestCount)
        let avgAttempts = Double(metrics.retryAttemptTotal) / Double(requestCount)
        let avgPlannedBytes = Double(metrics.plannedByteTotal) / Double(requestCount)
        let avgLoadedBytes = Double(metrics.loadedByteTotal) / Double(requestCount)
        let totalRequestCount = metrics.requestCount
        let continuationRequestCount = metrics.continuationRequestCount

        if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug(
            "[Seek] Session Metrics | requestCount: \(totalRequestCount, privacy: .public) | continuationRequestCount: \(continuationRequestCount, privacy: .public) | coverageCacheHitRate: \(coverageCacheHitRate, privacy: .public) | boundaryPinRate: \(boundaryPinRate, privacy: .public) | failureRate: \(failureRate, privacy: .public) | avgAttempts: \(avgAttempts, privacy: .public) | avgPlannedBytes: \(avgPlannedBytes, privacy: .public) | avgLoadedBytes: \(avgLoadedBytes, privacy: .public)"
        ) }
    }
}
