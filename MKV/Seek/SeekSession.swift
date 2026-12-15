import Foundation
import OSLog

public enum SeekContinuationDirection: Int, Sendable {
    case backward = -1
    case forward = 1
}

public enum SeekTargetSelection: Sendable { case floor, ceiling }

public struct SeekRequest: Sendable {
    public let targetSelection: SeekTargetSelection
    public let anchorOffset: Int64?
    public let operationID: String?
    public let remainingCount: Int64?
    public let trackIndex: Int
    public let timeline: MKVSampleCoverageTimeline
    public let targetSeconds: Double?
    public let snapshotAnchorSeconds: Double?

    public let forceReload: Bool
    public let continuationDirection: SeekContinuationDirection?

    public init(trackIndex: Int, timeline: MKVSampleCoverageTimeline, targetSeconds: Double?, snapshotAnchorSeconds: Double?, forceReload: Bool, continuationDirection: SeekContinuationDirection?, anchorOffset: Int64? = nil, operationID: String? = nil, remainingCount: Int64? = nil, targetSelection: SeekTargetSelection = .floor) {
        self.targetSelection = targetSelection
        self.anchorOffset = anchorOffset
        self.operationID = operationID
        self.remainingCount = remainingCount
        self.trackIndex = trackIndex
        self.timeline = timeline
        self.targetSeconds = targetSeconds
        self.snapshotAnchorSeconds = snapshotAnchorSeconds

        self.forceReload = forceReload
        self.continuationDirection = continuationDirection
    }
}

public struct SeekResult: Sendable {
    public let operationProof: SeekOperationProof
    public var snapshot: MKVCursorCacheSnapshot { operationProof.snapshot }
    public var proof: CoverageProof { operationProof.coverage }
    public let attempts: Int
    public let loadedRanges: [Range<Int64>]
}

public protocol SeekChunkProvider: AnyObject, Sendable {
    func requestChunk(for request: SeekRequest, range: Range<Int64>) async throws -> MKVSampleChunk
    func cachedAdjacentChunk(trackIndex: Int, anchorOffset: Int64, direction: SeekContinuationDirection) async throws -> MKVSampleChunk?

    func requestChunk(
        range: Range<Int64>,
        trackIndex: Int,
        targetPTS: Double?,
        targetSeconds: Double?,
        timeline: MKVSampleCoverageTimeline,
        continuationDirection: SeekContinuationDirection?
    ) async throws -> MKVSampleChunk
}

public extension SeekChunkProvider {
    func requestChunk(for request: SeekRequest, range: Range<Int64>) async throws -> MKVSampleChunk {
        try await requestChunk(range: range, trackIndex: request.trackIndex, targetPTS: request.timeline == .presentation ? request.targetSeconds : nil,
                               targetSeconds: request.targetSeconds, timeline: request.timeline, continuationDirection: request.continuationDirection)
    }
    func cachedAdjacentChunk(trackIndex: Int, anchorOffset: Int64, direction: SeekContinuationDirection) async throws -> MKVSampleChunk? { nil }
}

public actor SeekSession {
    private static let continuationAdaptiveScaleMax: Double = 2.4
    private static let continuationAdaptiveScaleStepUp: Double = 0.18
    private static let continuationAdaptiveScaleStepDownSoft: Double = 0.16
    private static let continuationAdaptiveScaleStepDownHard: Double = 0.35
    private static let continuationAdaptiveStreakThreshold: Int = 3
    private static let continuationAdaptiveNonMonotonicToleranceSeconds: Double = 0.250

    /// Bound to one immutable request and owned by one resolve, including terminal probes.
    /// A revision change invalidates records and all boundary/reorder evidence even if ingestion adds no samples.
    struct ResolveEvaluation {
        let request: SeekRequest
        private var entry: (revision: Int, loadedRange: Range<Int64>?, outcome: SeekOperationOutcome)?
        private(set) var metrics = SeekSessionTelemetry.EvaluationSummary()
        private let diagnosticsEnabled = MKVIndexingLog.mode != .minimal

        init(request: SeekRequest) { self.request = request }

        mutating func outcome(revision: Int, loadedRange: Range<Int64>?,
                              prepare: (SeekRequest) -> SeekOperationOutcome) -> SeekOperationOutcome {
            if let entry, entry.revision == revision, entry.loadedRange == loadedRange {
                if diagnosticsEnabled { metrics.reuseCount += 1 }
                return entry.outcome
            }
            let start = diagnosticsEnabled ? DispatchTime.now().uptimeNanoseconds : 0
            let outcome = prepare(request)
            if diagnosticsEnabled {
                metrics.evaluationCount += 1
                metrics.preparationSeconds += Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            }
            entry = (revision, loadedRange, outcome)
            return outcome
        }
    }

    /// Diagnostics accounting only; minimal mode does not collect clocks/counters.
    var evaluationSummary: SeekSessionTelemetry.EvaluationSummary { telemetry.evaluationSummary }

    private struct ContinuationAdaptiveState {
        var scale: Double = SeekProbePlanner.continuationAdaptiveScaleMin
        var stableForwardStreak: Int = 0
        var lastForwardTargetSeconds: Double?
    }

    private let seekMap: SeekMap
    private let trackIndex: Int
    private let fileLength: Int64
    private var seededTimingError: Error?
    private weak var chunkProvider: (any SeekChunkProvider)?
    private let windowStore: MKVCursorWindowStore
    private let analysisCache: MKVCursorAnalysisCache?
    private let snapshotCache = MKVSnapshotAssembler.Cache()
    private let probePlanner: SeekProbePlanner
    private var localRevision: Int
    private var telemetry = SeekSessionTelemetry()
    private var continuationAdaptiveState = ContinuationAdaptiveState()

    public init(
        seekMap: SeekMap,
        trackIndex: Int,
        fileLength: Int64,
        chunkProvider: any SeekChunkProvider,
        seededSamples: [MKVSampleModel] = [],
        analysisCache: MKVCursorAnalysisCache? = nil
    ) {
        self.seekMap = seekMap
        self.trackIndex = trackIndex
        self.fileLength = max(1, fileLength)
        self.chunkProvider = chunkProvider
        self.windowStore = MKVCursorWindowStore()
        self.analysisCache = analysisCache
        self.probePlanner = SeekProbePlanner(
            seekMap: seekMap,
            trackIndex: trackIndex,
            fileLength: max(1, fileLength),
            probeBudget: MKVProbeBudgetPolicy.default
        )
        self.localRevision = seekMap.revision
        if !seededSamples.isEmpty {
            let seedChunk = MKVSampleChunk(
                source: .parsed,
                tracks: [MKVSampleChunk.TrackSlice(trackIndex: trackIndex, samples: seededSamples)]
            )
            do {
                try MKVSampleTimingValidation.validateChunk(seedChunk)
                self.windowStore.ingest(seedChunk, requestedTrackIndex: trackIndex)
                self.localRevision &+= 1
            } catch { self.seededTimingError = error }
        }
    }

    public func bootstrap(_ request: SeekRequest) async throws -> SeekResult {
        try await resolve(request)
    }

    public func expand(_ request: SeekRequest) async throws -> SeekResult {
        try await resolve(request)
    }

    private func checkCancellation() throws {
        if Task.isCancelled {
            throw SeekError.cancelled
        }
    }

    private func totalBytes(_ ranges: [Range<Int64>]) -> Int64 {
        SeekProbePlanner.totalBytes(ranges)
    }

    private func beginResolveTelemetry(for request: SeekRequest) -> Int64 {
        MKVIndexingLog.detailed ? telemetry.beginResolve(for: request) : 0
    }

    private func recordResolveSuccess(
        resolveID: Int64,
        request: SeekRequest,
        startDate: Date,
        usedCoverageCache: Bool,
        plannedRanges: [Range<Int64>],
        result: SeekResult
    ) {
        updateContinuationAdaptiveStateForSuccess(request: request, result: result)
        guard MKVIndexingLog.detailed else { return }
        telemetry.recordSuccess(
            resolveID: resolveID,
            request: request,
            startDate: startDate,
            usedCoverageCache: usedCoverageCache,
            plannedRanges: plannedRanges,
            result: result,
            windowSampleCount: windowStore.window(for: trackIndex)?.count ?? 0
        )
    }

    private func recordResolveFailure(
        resolveID: Int64,
        request: SeekRequest,
        startDate: Date,
        plannedRanges: [Range<Int64>],
        loadedRanges: [Range<Int64>],
        attempts: Int,
        error: Error
    ) {
        updateContinuationAdaptiveStateForFailure(request: request)
        guard MKVIndexingLog.detailed else {
            MKVIndexingLog.seek.error("[Seek] Resolve Failed | track: \(self.trackIndex) | error: \(String(describing: error), privacy: .public)")
            return
        }
        telemetry.recordFailure(
            resolveID: resolveID,
            request: request,
            startDate: startDate,
            plannedRanges: plannedRanges,
            loadedRanges: loadedRanges,
            attempts: attempts,
            error: error
        )
    }

    private func recordRetryDecision(
        resolveID: Int64,
        request: SeekRequest,
        attempt: Int,
        loadedRange: Range<Int64>?,
        proof: CoverageProof?,
        remainingPlannedRangeCount: Int,
        mode: String
    ) {
        guard MKVIndexingLog.detailed else { return }
        telemetry.logRetryDecision(
            resolveID: resolveID,
            request: request,
            attempt: attempt,
            loadedRange: loadedRange,
            proof: proof,
            remainingPlannedRangeCount: remainingPlannedRangeCount,
            mode: mode
        )
    }

    private func resolve(_ request: SeekRequest) async throws -> SeekResult {
        if let seededTimingError { throw seededTimingError }
        let resolveID = beginResolveTelemetry(for: request)
        let startDate = MKVIndexingLog.detailed ? Date() : Date(timeIntervalSinceReferenceDate: 0)
        var plannedProbeRanges: [Range<Int64>] = []
        var loadedRanges: [Range<Int64>] = []
        var attempts = 0
        var accounting = SeekProbeAccounting(limit: probePlanner.probeBudget.maxProbeWindowBytes)
        var latestEvidence: MKVTimingReconstructionEvidence?
        var priorRecords: [MKVSampleModel] = []
        var priorEvidence: MKVTimingReconstructionEvidence?
        var repairContextBytes = SeekReconstructionPlanner.initialContextBytes
        var evaluation = ResolveEvaluation(request: request)
        defer { telemetry.recordEvaluations(evaluation.metrics) }

        do {
            try checkCancellation()
            if let anchor = request.anchorOffset, let direction = request.continuationDirection,
               let chunk = try await chunkProvider?.cachedAdjacentChunk(trackIndex: trackIndex, anchorOffset: anchor, direction: direction) {
                try ingest(chunk, for: request)
            }
            let canUseCoverageCache = request.targetSeconds?.isFinite == true
            if canUseCoverageCache,
               !request.forceReload,
               case .satisfied(let operationProof) = currentOperationOutcome(using: &evaluation) {
                let result = SeekResult(
                    operationProof: operationProof,
                    attempts: 0,
                    loadedRanges: []
                )
                recordResolveSuccess(
                    resolveID: resolveID,
                    request: request,
                    startDate: startDate,
                    usedCoverageCache: true,
                    plannedRanges: [],
                    result: result
                )
                return result
            }

            plannedProbeRanges = plannedRanges(for: request)
            guard !plannedProbeRanges.isEmpty else {
                throw SeekError.noAnchor(trackIndex: trackIndex, targetSeconds: request.targetSeconds ?? 0)
            }

            let plannedBytes = totalBytes(plannedProbeRanges)
            let firstRangeLower = plannedProbeRanges.first?.lowerBound ?? -1
            let firstRangeUpper = plannedProbeRanges.first?.upperBound ?? -1
            let lastRangeLower = plannedProbeRanges.last?.lowerBound ?? -1
            let lastRangeUpper = plannedProbeRanges.last?.upperBound ?? -1
            if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug(
                "[Seek] Resolve Plan | id: \(resolveID, privacy: .public) | track: \(request.trackIndex, privacy: .public) | timeline: \(String(describing: request.timeline), privacy: .public) | targetSeconds: \(String(describing: request.targetSeconds), privacy: .public) | continuation: \(String(describing: request.continuationDirection), privacy: .public) | forceReload: \(request.forceReload, privacy: .public) | rangeCount: \(plannedProbeRanges.count, privacy: .public) | plannedBytes: \(plannedBytes, privacy: .public) | firstRangeStart: \(firstRangeLower, privacy: .public) | firstRangeEnd: \(firstRangeUpper, privacy: .public) | lastRangeStart: \(lastRangeLower, privacy: .public) | lastRangeEnd: \(lastRangeUpper, privacy: .public)"
            ) }

            var loadedLower = Int64.max
            var loadedUpper = Int64.min
            var stageIndex = 0
            while stageIndex < plannedProbeRanges.count {
                let range = plannedProbeRanges[stageIndex]
                stageIndex += 1
                try checkCancellation()
                guard accounting.reserve(range) else {
                    throw SeekError.ioBudgetExceeded(trackIndex: trackIndex, targetSeconds: request.targetSeconds ?? 0,
                                                     loadedBytes: accounting.requestedBytes)
                }
                attempts += 1
                guard let chunkProvider else {
                    throw SeekError.cancelled
                }
                let chunk = try await chunkProvider.requestChunk(for: request, range: range)
                if chunk.source == .reusedRangeCache { accounting.noteReuse(range) }
                latestEvidence = chunk.tracks.first { $0.trackIndex == trackIndex }?.reconstructionEvidence
                try ingest(chunk, for: request)
                loadedRanges.append(range)
                loadedLower = min(loadedLower, range.lowerBound)
                loadedUpper = max(loadedUpper, range.upperBound)

                if case .satisfied(let operationProof) = currentOperationOutcome(
                    using: &evaluation, overrideLoadedRange: (loadedLower <= loadedUpper) ? (loadedLower..<loadedUpper) : nil
                ) {
                    let result = SeekResult(
                        operationProof: operationProof,
                        attempts: attempts,
                        loadedRanges: loadedRanges
                    )
                    recordResolveSuccess(
                        resolveID: resolveID,
                        request: request,
                        startDate: startDate,
                        usedCoverageCache: false,
                        plannedRanges: plannedProbeRanges,
                        result: result
                    )
                    return result
                }

                let loadedRange = (loadedLower <= loadedUpper) ? (loadedLower..<loadedUpper) : nil
                let proof = try currentCoverageProof(
                    using: &evaluation,
                    overrideLoadedRange: loadedRange
                )
                recordRetryDecision(
                    resolveID: resolveID,
                    request: request,
                    attempt: attempts,
                    loadedRange: loadedRange,
                    proof: proof,
                    remainingPlannedRangeCount: max(0, plannedProbeRanges.count - attempts),
                    mode: "planned-range"
                )

                if MKVIndexingLog.detailed {
                    let records = windowStore.samples(for: trackIndex)
                    let addedEvidence = records != priorRecords || latestEvidence != priorEvidence
                    priorRecords = records; priorEvidence = latestEvidence
                    MKVIndexingLog.seek.debug("reconstruction attempt=\(attempts) addedEvidence=\(addedEvidence) requestedBytes=\(accounting.requestedBytes) unionBytes=\(accounting.unionBytes) reusedBytes=\(accounting.reusedBytes)")
                }
                let reusedWithoutProof = chunk.source == .reusedRangeCache && latestEvidence != nil
                if (stageIndex == plannedProbeRanges.count || reusedWithoutProof),
                   case .needsReconstruction(let missing) = currentOperationOutcome(using: &evaluation, overrideLoadedRange: loadedRange),
                   let repair = SeekReconstructionPlanner().repair(request: request, requirement: missing,
                       evidence: latestEvidence, anchor: request.anchorOffset ?? selectedAnchor(for: request).estimatedOffset,
                       fileLength: fileLength, accounting: accounting, contextBytes: repairContextBytes) {
                    if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug("reconstruction stage=\(repair.purpose.rawValue, privacy: .public) requirement=\(repair.requirement.rawValue, privacy: .public)") }
                    // Pending probes inside this raw page cannot resolve its unpublished edge; replace them with operation repair.
                    plannedProbeRanges.removeSubrange(stageIndex...)
                    plannedProbeRanges.append(repair.range)
                    repairContextBytes = min(probePlanner.probeBudget.maxProbeWindowBytes,
                                             repairContextBytes * 2)
                }

            }

            let finalLoadedRange = (loadedLower <= loadedUpper) ? (loadedLower..<loadedUpper) : nil
            let finalProof = try currentCoverageProof(
                using: &evaluation,
                overrideLoadedRange: finalLoadedRange
            )
            recordRetryDecision(
                resolveID: resolveID,
                request: request,
                attempt: attempts,
                loadedRange: finalLoadedRange,
                proof: finalProof,
                remainingPlannedRangeCount: 0,
                mode: "post-plan"
            )
            if let terminalResult = try await resolveTerminalTailIfNeeded(
                resolveID: resolveID,
                for: request,
                attempts: attempts,
                loadedRanges: &loadedRanges,
                loadedLower: &loadedLower,
                loadedUpper: &loadedUpper,
                existingProof: finalProof,
                accounting: &accounting,
                evaluation: &evaluation
            ) {
                recordResolveSuccess(
                    resolveID: resolveID,
                    request: request,
                    startDate: startDate,
                    usedCoverageCache: false,
                    plannedRanges: plannedProbeRanges,
                    result: terminalResult
                )
                return terminalResult
            }
            if let finalProof {
                throw SeekError.insufficientCoverage(trackIndex: trackIndex, proof: finalProof)
            }
            throw SeekError.internalFailure("No samples available after seek resolution")
        } catch {
            recordResolveFailure(
                resolveID: resolveID,
                request: request,
                startDate: startDate,
                plannedRanges: plannedProbeRanges,
                loadedRanges: loadedRanges,
                attempts: attempts,
                error: error
            )
            throw error
        }
    }

    private func resolveTerminalTailIfNeeded(
        resolveID: Int64,
        for request: SeekRequest,
        attempts: Int,
        loadedRanges: inout [Range<Int64>],
        loadedLower: inout Int64,
        loadedUpper: inout Int64,
        existingProof: CoverageProof?,
        accounting: inout SeekProbeAccounting,
        evaluation: inout ResolveEvaluation
    ) async throws -> SeekResult? {
        guard shouldAttemptTerminalTailResolution(for: request, existingProof: existingProof) else {
            recordRetryDecision(
                resolveID: resolveID,
                request: request,
                attempt: attempts,
                loadedRange: loadedLower <= loadedUpper ? (loadedLower..<loadedUpper) : nil,
                proof: existingProof,
                remainingPlannedRangeCount: 0,
                mode: "terminal-tail-skipped"
            )
            return nil
        }

        var totalAttempts = attempts
        for range in probePlanner.terminalTailProbeRanges(budget: accounting.remainingBytes) {
            try checkCancellation()
            guard accounting.reserve(range) else { break }
            guard let chunkProvider else {
                throw SeekError.cancelled
            }
            totalAttempts += 1
            let chunk = try await chunkProvider.requestChunk(for: request, range: range)
            try ingest(chunk, for: request)
            loadedRanges.append(range)
            loadedLower = min(loadedLower, range.lowerBound)
            loadedUpper = max(loadedUpper, range.upperBound)

            let loadedRange = loadedLower <= loadedUpper ? (loadedLower..<loadedUpper) : range
            if case .satisfied(let operationProof) = currentOperationOutcome(using: &evaluation, overrideLoadedRange: loadedRange) {
                return SeekResult(
                    operationProof: operationProof,
                    attempts: totalAttempts,
                    loadedRanges: loadedRanges
                )
            }

            let proof = try currentCoverageProof(using: &evaluation, overrideLoadedRange: loadedRange)
            recordRetryDecision(
                resolveID: resolveID,
                request: request,
                attempt: totalAttempts,
                loadedRange: loadedRange,
                proof: proof,
                remainingPlannedRangeCount: 0,
                mode: "terminal-tail"
            )

        }

        return nil
    }

    private func shouldAttemptTerminalTailResolution(
        for request: SeekRequest,
        existingProof: CoverageProof?
    ) -> Bool {
        guard request.continuationDirection == nil else { return false }
        guard let target = request.targetSeconds, !target.isNaN, target != -.infinity else { return false }
        if let existingProof, existingProof.status != .insufficient {
            return false
        }
        guard let window = windowStore.window(for: trackIndex) else { return true }
        let observedEnd = (request.timeline == .presentation) ? window.maxEndPTS : window.maxEndDTS
        return target >= observedEnd
    }

    private func ingest(_ chunk: MKVSampleChunk, for request: SeekRequest) throws {
        try MKVSampleTimingValidation.validateChunk(chunk)
        windowStore.ingest(chunk, requestedTrackIndex: request.trackIndex, anchorOffset: request.anchorOffset,
            targetSeconds: request.targetSeconds, timeline: request.timeline)
        localRevision &+= 1
    }

    private func currentOperationOutcome(
        using evaluation: inout ResolveEvaluation,
        overrideLoadedRange: Range<Int64>? = nil
    ) -> SeekOperationOutcome {
        evaluation.outcome(revision: localRevision, loadedRange: overrideLoadedRange) { request in
            let view = snapshot(around: request.snapshotAnchorSeconds ?? request.targetSeconds,
                                timeline: request.timeline, anchorOffset: request.anchorOffset,
                                direction: request.continuationDirection)
            let range = overrideLoadedRange ?? (view.samples.first?.offset ?? 0)..<(view.samples.last.map { $0.offset + Int64($0.size) } ?? 0)
            return SeekOperationEvaluator().evaluate(request: request, snapshot: view,
                reorderDepth: max(0, windowStore.reorderDepth(for: trackIndex) ?? seekMap.statsByTrack[trackIndex]?.maxReorderFrames ?? 0), loadedRange: range)
        }
    }

    private func currentCoverageProof(using evaluation: inout ResolveEvaluation, overrideLoadedRange: Range<Int64>? = nil) throws -> CoverageProof? {
        let outcome = currentOperationOutcome(using: &evaluation, overrideLoadedRange: overrideLoadedRange)
        let range = overrideLoadedRange ?? 0..<0
        switch outcome {
        case .satisfied(let proof): return proof.coverage
        case .needsReconstruction(let missing):
            return CoverageProof(status: .insufficient,
                lowerBoundSeconds: nil, upperBoundSeconds: nil, acceptedGapSeconds: 0,
                observedGapSeconds: nil, loadedByteRange: range, sampledCount: windowStore.samples(for: trackIndex).count,
                reason: missing.rawValue)
        case .unsupported(let reason):
            throw MKVProviderError.unsupported(reason)
        }
    }

    private func plannedRanges(for request: SeekRequest) -> [Range<Int64>] {
        let observedBytesPerSecond = request.continuationDirection != nil
            ? observedWindowBytesPerSecondEstimate(for: request.timeline)
            : nil
        return probePlanner.plannedRanges(
            for: request,
            contiguousLoadedRange: contiguousLoadedRange(for: request),
            observedWindowBytesPerSecond: observedBytesPerSecond,
            adaptiveScale: continuationAdaptiveState.scale
        )
    }

    /// Session-owned contiguous window; the planner only needs the range to reconstruct beside a copied cursor's anchor.
    private func contiguousLoadedRange(for request: SeekRequest) -> Range<Int64>? {
        guard request.continuationDirection != nil,
              let window = windowStore.contiguousWindow(
                for: trackIndex,
                around: request.snapshotAnchorSeconds ?? request.targetSeconds,
                timeline: request.timeline,
                anchorOffset: request.anchorOffset
              ),
              !window.isEmpty else {
            return nil
        }
        return window.minOffset..<window.maxEndOffset
    }

    private func selectedAnchor(for request: SeekRequest) -> SeekProbePlanner.AnchorSelection {
        probePlanner.selectedAnchor(for: request)
    }

    private func updateContinuationAdaptiveStateForSuccess(
        request: SeekRequest,
        result: SeekResult
    ) {
        guard request.continuationDirection == .forward else {
            return
        }

        let monotonicForward = isMonotonicForwardContinuationTarget(request.targetSeconds)
        let isStableProof = result.proof.status != .insufficient
        let hadRetries = result.attempts > 1

        if monotonicForward && isStableProof && !hadRetries {
            continuationAdaptiveState.stableForwardStreak += 1
            if continuationAdaptiveState.stableForwardStreak >= SeekSession.continuationAdaptiveStreakThreshold {
                continuationAdaptiveState.scale = min(
                    SeekSession.continuationAdaptiveScaleMax,
                    continuationAdaptiveState.scale + SeekSession.continuationAdaptiveScaleStepUp
                )
            }
        } else {
            continuationAdaptiveState.stableForwardStreak = 0
            let stepDown = hadRetries ? SeekSession.continuationAdaptiveScaleStepDownHard : SeekSession.continuationAdaptiveScaleStepDownSoft
            continuationAdaptiveState.scale = max(
                SeekProbePlanner.continuationAdaptiveScaleMin,
                continuationAdaptiveState.scale - stepDown
            )
        }
        continuationAdaptiveState.lastForwardTargetSeconds = request.targetSeconds
    }

    private func updateContinuationAdaptiveStateForFailure(
        request: SeekRequest
    ) {
        guard request.continuationDirection == .forward else { return }
        continuationAdaptiveState.stableForwardStreak = 0
        continuationAdaptiveState.scale = max(
            SeekProbePlanner.continuationAdaptiveScaleMin,
            continuationAdaptiveState.scale - SeekSession.continuationAdaptiveScaleStepDownHard
        )
        continuationAdaptiveState.lastForwardTargetSeconds = request.targetSeconds
    }

    private func isMonotonicForwardContinuationTarget(_ targetSeconds: Double?) -> Bool {
        guard let targetSeconds, targetSeconds.isFinite else { return false }
        guard let last = continuationAdaptiveState.lastForwardTargetSeconds else { return true }
        return targetSeconds + SeekSession.continuationAdaptiveNonMonotonicToleranceSeconds >= last
    }


    private func observedWindowBytesPerSecondEstimate(
        for timeline: MKVSampleCoverageTimeline
    ) -> Double? {
        guard let window = windowStore.window(for: trackIndex), !window.isEmpty else { return nil }
        let timeSpan: Double = {
            switch timeline {
            case .presentation:
                return window.maxEndPTS - window.minPTS
            case .decode:
                return window.maxEndDTS - window.minDTS
            }
        }()
        let byteSpan = window.maxEndOffset - window.minOffset
        guard timeSpan.isFinite, timeSpan > 0, byteSpan > 0 else { return nil }
        return Double(byteSpan) / timeSpan
    }


    private func snapshot(
        around anchorSeconds: Double?,
        timeline: MKVSampleCoverageTimeline, anchorOffset: Int64? = nil, direction: SeekContinuationDirection? = nil
    ) -> MKVCursorCacheSnapshot {
        snapshotCache.makeSnapshot(
            windowRevision: windowStore.revision,
            trackIndex: trackIndex,
            trackBounds: .init(
                firstOffset: windowStore.firstIngestedOffset(for: trackIndex),
                lastOffset: windowStore.lastIngestedOffset(for: trackIndex)
            ),
            reorderDepth: windowStore.reorderDepth(for: trackIndex),
            revision: localRevision,
            anchorSeconds: anchorSeconds,
            anchorOffset: anchorOffset,
            timeline: timeline,
            direction: direction,
            analysisCache: analysisCache,
            window: { windowStore.contiguousWindow(for: trackIndex, around: anchorSeconds, timeline: timeline, anchorOffset: anchorOffset) }
        )
    }
}
