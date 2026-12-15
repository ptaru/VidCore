import Foundation
import OSLog

/// Owns range selection, continuation budget/overlap policy and anchor selection. Holds only
/// immutable inputs; mutable navigation state stays in `SeekSession`, which passes per-request values.
struct SeekProbePlanner {
    struct AnchorSelection {
        let sourceTrackIndex: Int?
        let anchorIndex: Int?
        let anchor: SeekMap.Anchor?
        let estimatedOffset: Int64
        let reason: String
    }

    private static let conservativeTargetedCueBudgetFloorBytes: Int64 = 64 * 1024 * 1024
    private struct ContinuationPolicy {
        let minimum: Int64
        let fallback: Int64
        let cap: Int64
        let budgetFloor: Int64
        let minimumOverlap: Int64
        let maximumOverlap: Int64
        let overlapDivisor: Int64
        static func forTimeline(_ timeline: MKVSampleCoverageTimeline) -> Self {
            switch timeline {
            case .presentation: return Self(minimum: 1 << 20, fallback: 2 << 20, cap: 20 << 20,
                budgetFloor: 4 << 20, minimumOverlap: 64 << 10, maximumOverlap: 512 << 10, overlapDivisor: 16)
            case .decode: return Self(minimum: 8 << 20, fallback: 16 << 20, cap: 32 << 20,
                budgetFloor: 32 << 20, minimumOverlap: 512 << 10, maximumOverlap: 2 << 20, overlapDivisor: 8)
            }
        }
    }
    private static let continuationSafetyFactor: Double = 1.9
    private static let continuationForceReloadScale: Double = 1.5
    private static let continuationMaxStages: Int = 3
    private static let decodeContinuationSeamSafetyFactor: Double = 1.5
    static let continuationAdaptiveScaleMin: Double = 1.0

    let seekMap: SeekMap
    let trackIndex: Int
    let fileLength: Int64
    let probeBudget: MKVProbeBudgetPolicy

    static func totalBytes(_ ranges: [Range<Int64>]) -> Int64 {
        ranges.reduce(Int64(0)) { partial, range in
            partial + max(Int64(0), range.upperBound - range.lowerBound)
        }
    }

    func terminalTailProbeRanges(budget remainingBytes: Int64) -> [Range<Int64>] {
        let budget = min(fileLength, remainingBytes)
        guard budget > 0 else { return [] }
        let baseWindow = min(
            budget,
            max(
                probeBudget.minProbeWindowBytes,
                probeBudget.adaptiveProbeWindowBytes(
                    fileLength: fileLength,
                    durationSeconds: seekMap.durationSeconds,
                    trackCount: max(1, seekMap.anchorsByTrack.count)
                )
            )
        )
        guard baseWindow > 0 else { return [] }

        let maxStages = 6
        var ranges: [Range<Int64>] = []
        var consumed: Int64 = 0
        var upper = fileLength
        var span = baseWindow

        while consumed < budget && ranges.count < maxStages && upper > 0 {
            let remainingBudget = budget - consumed
            guard remainingBudget > 0 else { break }
            let length = min(span, remainingBudget, upper)
            let lower = max(Int64(0), upper - length)
            let range = lower..<upper
            guard range.upperBound > range.lowerBound else { break }
            if ranges.last != range {
                ranges.append(range)
                consumed += (range.upperBound - range.lowerBound)
            }
            if lower == 0 { break }
            upper = lower
            span = min(probeBudget.maxProbeWindowBytes, max(baseWindow, span * 2))
        }
        if !ranges.isEmpty {
            if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug(
                "[Seek] Terminal Tail Plan | track: \(self.trackIndex, privacy: .public) | baseWindowBytes: \(baseWindow, privacy: .public) | budgetBytes: \(budget, privacy: .public) | rangeCount: \(ranges.count, privacy: .public) | plannedBytes: \(Self.totalBytes(ranges), privacy: .public)"
            ) }
        }
        return ranges
    }

    func plannedRanges(
        for request: SeekRequest,
        contiguousLoadedRange: Range<Int64>?,
        observedWindowBytesPerSecond: Double?,
        adaptiveScale: Double
    ) -> [Range<Int64>] {
        let hasCueAnchors = hasSeekAnchors(for: request)
        let base = min(
            fileLength,
            max(
                hasCueAnchors ? probeBudget.minProbeWindowBytes : probeBudget.defaultProbeWindowBytes,
                probeBudget.adaptiveProbeWindowBytes(
                    fileLength: fileLength,
                    durationSeconds: seekMap.durationSeconds,
                    trackCount: max(1, seekMap.anchorsByTrack.count)
                )
            )
        )
        guard base > 0 else { return [] }

        let anchorSelection = selectedAnchor(for: request)

        if let direction = request.continuationDirection {
            let continuationPlanning = continuationPlanningParameters(
                for: request,
                anchorSelection: anchorSelection,
                adaptiveScale: adaptiveScale,
                contiguousLoadedRange: contiguousLoadedRange,
                observedWindowBytesPerSecond: observedWindowBytesPerSecond
            )
            let directionalRanges = plannedContinuationRanges(
                timeline: request.timeline,
                direction: direction,
                anchorOffset: request.anchorOffset,
                anchorSeconds: request.snapshotAnchorSeconds ?? request.targetSeconds,
                baseWindow: continuationPlanning.baseWindowBytes,
                budget: continuationPlanning.budgetBytes,
                contiguousLoadedRange: contiguousLoadedRange,
                observedWindowBytesPerSecond: observedWindowBytesPerSecond
            )
            if !directionalRanges.isEmpty {
                if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug(
                    "[Seek] Continuation Planner | track: \(self.trackIndex, privacy: .public) | direction: \(direction.rawValue, privacy: .public) | targetSeconds: \(String(describing: request.targetSeconds), privacy: .public) | adaptiveScale: \(continuationPlanning.adaptiveScale, privacy: .public) | baseWindowBytes: \(continuationPlanning.baseWindowBytes, privacy: .public) | budgetBytes: \(continuationPlanning.budgetBytes, privacy: .public) | rangeCount: \(directionalRanges.count, privacy: .public) | plannedBytes: \(Self.totalBytes(directionalRanges), privacy: .public)"
                ) }
                #if DEBUG
                assertRangePlannerInvariants(
                    directionalRanges,
                    budget: continuationPlanning.budgetBytes,
                    context: "continuation",
                    direction: direction
                )
                #endif
                return directionalRanges
            }
        }

        let anchor = anchorSelection.estimatedOffset
        let fallbackBudget = targetedPlanningBudgetBytes(
            for: request,
            hasCueAnchors: hasCueAnchors,
            baseWindowBytes: base,
            anchorSelection: anchorSelection
        )
        let globalBudget = min(fileLength, probeBudget.maxProbeWindowBytes)
        let cueMaxSpan = globalBudget > fallbackBudget
            ? min(globalBudget - fallbackBudget, max(base * 4, 64 * 1024 * 1024))
            : (base * 3 / 4)
        var initialCueRange = cueBoundedInitialRange(for: request, maximumSpan: cueMaxSpan)
        if let candidate = initialCueRange,
           candidate.upperBound - candidate.lowerBound > globalBudget - fallbackBudget {
            initialCueRange = nil
        }
        var span = base
        var ranges: [Range<Int64>] = initialCueRange.map { [$0] } ?? []
        var consumed: Int64 = Self.totalBytes(ranges)
        // Reserve the original fallback budget in full. A bad cue must not
        // truncate an otherwise successful broad plan; total work stays bounded.
        var budget = fallbackBudget + consumed
        let maxStages = initialCueRange == nil ? 6 : 7
        var lastRange: Range<Int64>? = initialCueRange

        while consumed < budget && ranges.count < maxStages {
            if Task.isCancelled { return [] }
            // Spend a final partial stage on a centered neighborhood. Clipping
            // a larger stage's upper bound spends the remainder entirely before
            // the target and can never close a long successor timing unit.
            let remaining = budget - consumed
            if remaining < span * 3 { span = remaining }
            let half = span / 2
            let lower = max(Int64(0), anchor - half)
            let upper = min(fileLength, max(lower + 1, anchor + half))
            var appended = false
            if upper > lower {
                let remainingBudget = budget - consumed
                guard remainingBudget > 0 else { break }
                let boundedUpper = min(upper, lower + remainingBudget)
                let range = lower..<boundedUpper
                guard range.upperBound > range.lowerBound else { break }
                if range == lastRange {
                    break
                }
                if !ranges.contains(range) {
                    ranges.append(range)
                    consumed += range.upperBound - range.lowerBound
                    appended = true
                }
                lastRange = range
            }
            if lower == 0 && upper == fileLength { break }
            if !appended && span >= probeBudget.maxProbeWindowBytes {
                break
            }
            span = min(probeBudget.maxProbeWindowBytes, max(span * 2, base))
        }

        budget = Self.totalBytes(ranges)
        #if DEBUG
        assertRangePlannerInvariants(ranges, budget: budget, context: "targeted")
        #endif
        if !ranges.isEmpty {
            if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug(
                "[Seek] Targeted Planner | track: \(self.trackIndex, privacy: .public) | timeline: \(String(describing: request.timeline), privacy: .public) | targetSeconds: \(String(describing: request.targetSeconds), privacy: .public) | hasCueAnchors: \(hasCueAnchors, privacy: .public) | baseWindowBytes: \(base, privacy: .public) | budgetBytes: \(budget, privacy: .public) | anchorOffset: \(anchorSelection.estimatedOffset, privacy: .public) | anchorReason: \(anchorSelection.reason, privacy: .public) | rangeCount: \(ranges.count, privacy: .public) | plannedBytes: \(Self.totalBytes(ranges), privacy: .public)"
            ) }
        }
        return ranges
    }

    /// Cues narrow only the first I/O attempt, never timing/coverage proof. The indexer supplies
    /// neighbouring units; an insufficient result escalates to the broader plan. Use structural cues,
    /// not enriched sample offsets.
    private func cueBoundedInitialRange(for request: SeekRequest, maximumSpan: Int64) -> Range<Int64>? {
        guard request.timeline == .presentation, request.continuationDirection == nil,
              !request.forceReload,
              let target = request.targetSeconds, target.isFinite,
              let cues = seekMap.anchorsByTrack[-1],
              let lowerPosition = anchorBracket(for: target, anchors: cues).lower,
              let upperPosition = anchorBracket(for: target, anchors: cues).upper,
              upperPosition.index + 1 < cues.count,
              lowerPosition.index > 0,
              target > cues[0].timeSeconds,
              lowerPosition.anchor.isKeyframeAligned, upperPosition.anchor.isKeyframeAligned,
              upperPosition.anchor.clusterOffset > lowerPosition.anchor.clusterOffset else { return nil }
        // The indexer supplies the preceding interval; include one closing cue so the following timing unit is provable.
        let lower = lowerPosition.anchor
        let closing = cues[upperPosition.index + 1]
        guard closing.isKeyframeAligned, closing.clusterOffset > upperPosition.anchor.clusterOffset,
              closing.clusterOffset < fileLength else { return nil }
        let end = closing.clusterOffset + 1
        guard lower.isKeyframeAligned, lower.clusterOffset >= 0,
              end - lower.clusterOffset <= maximumSpan else { return nil }
        return lower.clusterOffset..<end
    }

    private func targetedPlanningBudgetBytes(
        for request: SeekRequest,
        hasCueAnchors: Bool,
        baseWindowBytes: Int64,
        anchorSelection: AnchorSelection
    ) -> Int64 {
        let globalBudget = min(fileLength, probeBudget.maxProbeWindowBytes)
        guard globalBudget > 0 else { return 0 }

        guard request.timeline == .presentation,
              hasCueAnchors,
              let targetSeconds = request.targetSeconds,
              targetSeconds.isFinite else {
            return globalBudget
        }

        let localCueSpanBytes = cueLocalSpanBytes(
            targetSeconds: targetSeconds,
            anchorSelection: anchorSelection
        )
        let conservativeBudget = max(
            baseWindowBytes * 3,
            localCueSpanBytes.map { max($0 * 2, Self.conservativeTargetedCueBudgetFloorBytes) }
                ?? Self.conservativeTargetedCueBudgetFloorBytes
        )
        let resolved = min(globalBudget, max(baseWindowBytes, conservativeBudget))
        return max(Int64(1), resolved)
    }

    private func hasSeekAnchors(for request: SeekRequest) -> Bool {
        guard request.timeline == .presentation else { return false }
        guard request.targetSeconds?.isFinite == true else { return false }
        if let anchors = seekMap.anchorsByTrack[trackIndex], !anchors.isEmpty {
            return true
        }
        if let anchors = seekMap.anchorsByTrack[-1], !anchors.isEmpty { return true }
        return false
    }

    private func plannedContinuationRanges(
        timeline: MKVSampleCoverageTimeline,
        direction: SeekContinuationDirection,
        anchorOffset: Int64?,
        anchorSeconds: Double?,
        baseWindow: Int64,
        budget: Int64,
        contiguousLoadedRange: Range<Int64>?,
        observedWindowBytesPerSecond: Double?
    ) -> [Range<Int64>] {
        let loadedRange: Range<Int64>
        if let contiguousLoadedRange {
            loadedRange = contiguousLoadedRange
        } else if let anchorOffset, (0..<fileLength).contains(anchorOffset) {
            // A copied cursor can outlive its shared page; reconstruct beside the exact sample identity even with an empty session.
            loadedRange = anchorOffset..<(anchorOffset + 1)
        } else { return [] }
        guard loadedRange.upperBound > loadedRange.lowerBound else { return [] }
        guard budget > 0 else { return [] }

        let overlap = continuationOverlapBytes(
            for: timeline,
            baseWindow: baseWindow,
            observedWindowBytesPerSecond: observedWindowBytesPerSecond
        )
        let maxStages = Self.continuationMaxStages
        var ranges: [Range<Int64>] = []
        var consumed: Int64 = 0
        var span = min(baseWindow, budget)
        var frontier: Int64 = {
            switch direction {
            case .forward:
                return min(fileLength, max(Int64(0), loadedRange.upperBound - overlap))
            case .backward:
                return max(Int64(0), min(fileLength, loadedRange.lowerBound + overlap))
            }
        }()

        while consumed < budget && ranges.count < maxStages {
            if Task.isCancelled { return [] }
            let previousFrontier = frontier
            let previousSpan = span
            let rawRange: Range<Int64> = {
                switch direction {
                case .forward:
                    let lower = min(max(Int64(0), frontier), fileLength - 1)
                    let upper = min(fileLength, max(lower + 1, lower + span))
                    return lower..<upper
                case .backward:
                    let upper = max(Int64(1), min(fileLength, frontier))
                    let lower = max(Int64(0), upper - span)
                    return lower..<upper
                }
            }()

            if rawRange.upperBound <= rawRange.lowerBound {
                break
            }
            let remainingBudget = budget - consumed
            guard remainingBudget > 0 else { break }
            let range: Range<Int64> = {
                let rawLength = rawRange.upperBound - rawRange.lowerBound
                guard rawLength > remainingBudget else { return rawRange }
                switch direction {
                case .forward:
                    return rawRange.lowerBound..<(rawRange.lowerBound + remainingBudget)
                case .backward:
                    return (rawRange.upperBound - remainingBudget)..<rawRange.upperBound
                }
            }()
            if range.upperBound <= range.lowerBound {
                break
            }
            let fullyInsideLoaded = range.lowerBound >= loadedRange.lowerBound && range.upperBound <= loadedRange.upperBound
            if !fullyInsideLoaded && !ranges.contains(range) {
                ranges.append(range)
                consumed += (range.upperBound - range.lowerBound)
            }

            var reachedBoundary = false
            switch direction {
            case .forward:
                if range.upperBound >= fileLength {
                    reachedBoundary = true
                }
                frontier = range.upperBound
            case .backward:
                if range.lowerBound <= 0 {
                    reachedBoundary = true
                }
                frontier = range.lowerBound
            }
            if reachedBoundary {
                break
            }
            span = min(
                ContinuationPolicy.forTimeline(timeline).cap,
                max(baseWindow, span * 2)
            )
            if frontier == previousFrontier && span == previousSpan {
                break
            }
        }

        #if DEBUG
        assertRangePlannerInvariants(ranges, budget: budget, context: "continuation", direction: direction)
        #endif
        return ranges
    }

    private func continuationPlanningParameters(
        for request: SeekRequest,
        anchorSelection: AnchorSelection,
        adaptiveScale: Double,
        contiguousLoadedRange: Range<Int64>?,
        observedWindowBytesPerSecond: Double?
    ) -> (baseWindowBytes: Int64, budgetBytes: Int64, adaptiveScale: Double) {
        let globalBudget = min(fileLength, probeBudget.maxProbeWindowBytes)
        guard globalBudget > 0 else { return (0, 0, 1.0) }

        var baseWindowBytes = estimatedContinuationBaseWindowBytes(
            timeline: request.timeline,
            targetSeconds: request.targetSeconds,
            anchorSelection: anchorSelection,
            globalBudget: globalBudget
        )
        let resolvedAdaptiveScale = continuationAdaptiveScale(for: request, adaptiveScale: adaptiveScale)
        let scaledBase = Double(baseWindowBytes) * resolvedAdaptiveScale
        if scaledBase.isFinite, scaledBase > 0 {
            baseWindowBytes = Int64(scaledBase.rounded(.awayFromZero))
        }
        if request.forceReload {
            let escalated = Int64((Double(baseWindowBytes) * Self.continuationForceReloadScale).rounded(.awayFromZero))
            baseWindowBytes = min(
                ContinuationPolicy.forTimeline(request.timeline).cap,
                max(ContinuationPolicy.forTimeline(request.timeline).minimum, escalated)
            )
        }
        if request.continuationDirection == .forward {
            let overlap = continuationOverlapBytes(
                for: request.timeline,
                baseWindow: baseWindowBytes,
                observedWindowBytesPerSecond: observedWindowBytesPerSecond
            )
            let effectiveLoadedRange: Range<Int64>? = contiguousLoadedRange
                ?? request.anchorOffset.flatMap { (0..<fileLength).contains($0) ? $0..<($0 + 1) : nil }
            if let cueSpan = forwardCueClosingSpanBytes(
                from: effectiveLoadedRange,
                overlap: overlap,
                globalBudget: globalBudget
            ), cueSpan > baseWindowBytes {
                baseWindowBytes = cueSpan
            }
        }
        baseWindowBytes = min(globalBudget, max(Int64(1), baseWindowBytes))

        let budgetBytes = min(
            globalBudget,
            max(
                baseWindowBytes,
                continuationBudgetBytes(
                    timeline: request.timeline,
                    baseWindowBytes: baseWindowBytes,
                    globalBudget: globalBudget
                )
            )
        )
        return (baseWindowBytes, budgetBytes, resolvedAdaptiveScale)
    }

    private func forwardCueClosingSpanBytes(
        from loadedRange: Range<Int64>?,
        overlap: Int64,
        globalBudget: Int64
    ) -> Int64? {
        guard let loadedRange else { return nil }
        let trackAnchors = seekMap.anchorsByTrack[trackIndex]
        let anchors = (trackAnchors?.isEmpty == false) ? trackAnchors : seekMap.anchorsByTrack[-1]
        guard let anchors, !anchors.isEmpty else { return nil }
        var lower = 0
        var upper = anchors.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if anchors[mid].clusterOffset < loadedRange.upperBound {
                lower = mid + 1
            } else {
                upper = mid
            }
        }
        guard lower < anchors.count, anchors[lower].isKeyframeAligned else { return nil }
        let maxCueSpan = min(globalBudget, 96 * 1024 * 1024)
        let frontier = min(fileLength, max(Int64(0), loadedRange.upperBound - overlap))
        let closing: SeekMap.Anchor = {
            if lower + 2 < anchors.count,
               anchors[lower + 2].isKeyframeAligned,
               anchors[lower].clusterOffset - loadedRange.upperBound < 8 * 1024 * 1024 {
                let twoGOPSpan = min(fileLength, anchors[lower + 2].clusterOffset + 1) - frontier
                if twoGOPSpan > 0, twoGOPSpan <= maxCueSpan {
                    return anchors[lower + 2]
                }
            }
            if lower + 1 < anchors.count, anchors[lower + 1].isKeyframeAligned {
                return anchors[lower + 1]
            }
            return anchors[lower]
        }()
        let end = min(fileLength, closing.clusterOffset + 1)
        let span = end - frontier
        guard span > 0, span <= maxCueSpan else { return nil }
        return span
    }

    private func continuationAdaptiveScale(for request: SeekRequest, adaptiveScale: Double) -> Double {
        guard request.continuationDirection == .forward else {
            return Self.continuationAdaptiveScaleMin
        }
        return adaptiveScale
    }

    private func estimatedContinuationBaseWindowBytes(
        timeline: MKVSampleCoverageTimeline,
        targetSeconds: Double?,
        anchorSelection: AnchorSelection,
        globalBudget: Int64
    ) -> Int64 {
        guard globalBudget > 0 else { return 0 }

        let neighborhood = continuationNeighborhoodSeconds(for: timeline)
        var bytesPerSecondEstimates: [Double] = []
        if let local = localBytesPerSecondEstimate(
            targetSeconds: targetSeconds,
            timeline: timeline,
            anchorSelection: anchorSelection
        ) {
            bytesPerSecondEstimates.append(local)
        }
        if let global = globalBytesPerSecondEstimate() {
            bytesPerSecondEstimates.append(global)
        }

        let candidateBytes: Double? = {
            guard let bytesPerSecond = bytesPerSecondEstimates.max(),
                  bytesPerSecond.isFinite,
                  bytesPerSecond > 0,
                  neighborhood.isFinite,
                  neighborhood > 0 else {
                return nil
            }
            return bytesPerSecond * neighborhood * Self.continuationSafetyFactor
        }()

        return clampContinuationBaseWindowBytes(
            timeline: timeline,
            candidateBytes: candidateBytes,
            globalBudget: globalBudget
        )
    }

    private func continuationNeighborhoodSeconds(
        for timeline: MKVSampleCoverageTimeline
    ) -> Double {
        let stats = seekMap.statsByTrack[trackIndex] ?? seekMap.statsByTrack.values.first
        let median = max(0.001, stats?.medianStepSeconds ?? 0.040)
        let p95 = max(median, stats?.p95StepSeconds ?? median)
        let gop = max(0.5, stats?.estimatedGOPSeconds ?? (median * 24.0))
        switch timeline {
        case .presentation:
            return max(gop, max(p95 * 6.0, median * 24.0))
        case .decode:
            return max(gop, max(p95 * 8.0, median * 32.0))
        }
    }

    private func globalBytesPerSecondEstimate() -> Double? {
        guard let duration = seekMap.durationSeconds, duration.isFinite, duration > 0 else { return nil }
        return Double(fileLength) / duration
    }

    private func localBytesPerSecondEstimate(
        targetSeconds: Double?,
        timeline: MKVSampleCoverageTimeline,
        anchorSelection: AnchorSelection
    ) -> Double? {
        guard timeline == .presentation else { return nil }
        guard let targetSeconds, targetSeconds.isFinite else { return nil }
        guard let sourceTrackIndex = anchorSelection.sourceTrackIndex,
              let anchors = seekMap.anchorsByTrack[sourceTrackIndex],
              !anchors.isEmpty else {
            return nil
        }
        let bracket = anchorBracket(for: targetSeconds, anchors: anchors)
        guard let lower = bracket.lower, let upper = bracket.upper else { return nil }
        let deltaSeconds = upper.anchor.timeSeconds - lower.anchor.timeSeconds
        let deltaBytes = abs(upper.anchor.clusterOffset - lower.anchor.clusterOffset)
        guard deltaSeconds.isFinite, deltaSeconds > 0, deltaBytes > 0 else { return nil }
        return Double(deltaBytes) / deltaSeconds
    }

    private func continuationOverlapBytes(
        for timeline: MKVSampleCoverageTimeline,
        baseWindow: Int64,
        observedWindowBytesPerSecond: Double?
    ) -> Int64 {
        let policy = ContinuationPolicy.forTimeline(timeline)
        let byteOverlap = min(policy.maximumOverlap, max(policy.minimumOverlap, baseWindow / policy.overlapDivisor))
        let seam = continuationSeamSafetyBytes(for: timeline, observedWindowBytesPerSecond: observedWindowBytesPerSecond)
        return min(policy.cap, max(byteOverlap, seam))
    }

    private func continuationSeamSafetyBytes(
        for timeline: MKVSampleCoverageTimeline,
        observedWindowBytesPerSecond: Double?
    ) -> Int64 {
        guard timeline == .decode else { return 0 }
        guard let bytesPerSecond = observedWindowBytesPerSecond ?? globalBytesPerSecondEstimate(),
              bytesPerSecond.isFinite,
              bytesPerSecond > 0 else {
            return 0
        }
        let seamSafetySeconds = continuationSeamSafetySeconds(for: timeline)
        guard seamSafetySeconds.isFinite, seamSafetySeconds > 0 else { return 0 }
        let estimated = bytesPerSecond * seamSafetySeconds * Self.decodeContinuationSeamSafetyFactor
        guard estimated.isFinite, estimated > 0 else { return 0 }
        return Int64(estimated.rounded(.awayFromZero))
    }

    private func continuationSeamSafetySeconds(
        for timeline: MKVSampleCoverageTimeline
    ) -> Double {
        let stats = seekMap.statsByTrack[trackIndex] ?? seekMap.statsByTrack.values.first
        let median = max(0.001, stats?.medianStepSeconds ?? 0.040)
        let p95 = max(median, stats?.p95StepSeconds ?? median)
        let gop = max(0.25, stats?.estimatedGOPSeconds ?? (median * 24.0))
        let reorderFrames = max(0, stats?.maxReorderFrames ?? 0)

        switch timeline {
        case .presentation:
            return 0
        case .decode:
            let reorderSeconds = median * Double(max(3, reorderFrames + 2))
            let decoderLeadSeconds = p95 * Double(max(8, (reorderFrames * 2) + 4))
            return max(reorderSeconds, decoderLeadSeconds, min(1.0, gop))
        }
    }

    private func clampContinuationBaseWindowBytes(
        timeline: MKVSampleCoverageTimeline,
        candidateBytes: Double?,
        globalBudget: Int64
    ) -> Int64 {
        guard globalBudget > 0 else { return 0 }
        let fallback = min(globalBudget, ContinuationPolicy.forTimeline(timeline).fallback)
        var resolved = candidateBytes ?? Double(fallback)
        if !resolved.isFinite || resolved <= 0 {
            resolved = Double(fallback)
        }
        let cappedBudget = min(globalBudget, ContinuationPolicy.forTimeline(timeline).cap)
        let clamped = min(
            Double(cappedBudget),
            max(Double(ContinuationPolicy.forTimeline(timeline).minimum), resolved)
        )
        return Int64(clamped.rounded(.awayFromZero))
    }

    private func continuationBudgetBytes(
        timeline: MKVSampleCoverageTimeline,
        baseWindowBytes: Int64,
        globalBudget: Int64
    ) -> Int64 {
        guard globalBudget > 0 else { return 0 }
        let doubledBase = baseWindowBytes > (Int64.max / 2) ? Int64.max : baseWindowBytes * 2
        let bounded = min(globalBudget, max(ContinuationPolicy.forTimeline(timeline).budgetFloor, doubledBase))
        return max(Int64(1), bounded)
    }

    func selectedAnchor(for request: SeekRequest) -> AnchorSelection {
        selectedAnchor(targetSeconds: request.targetSeconds, timeline: request.timeline)
    }

    private func selectedAnchor(
        targetSeconds: Double?,
        timeline: MKVSampleCoverageTimeline
    ) -> AnchorSelection {
        let clamp: (Int64) -> Int64 = { value in
            min(max(0, value), max(0, self.fileLength - 1))
        }

        guard let targetSeconds, targetSeconds.isFinite else {
            return AnchorSelection(
                sourceTrackIndex: nil,
                anchorIndex: nil,
                anchor: nil,
                estimatedOffset: clamp(fileLength - 1),
                reason: "non-finite-target"
            )
        }
        if timeline == .presentation,
           let cueAnchored = cueBackedAnchorSelection(targetSeconds: targetSeconds, clamp: clamp) {
            return cueAnchored
        }
        guard let duration = seekMap.durationSeconds, duration > 0 else {
            return AnchorSelection(
                sourceTrackIndex: nil,
                anchorIndex: nil,
                anchor: nil,
                estimatedOffset: clamp(0),
                reason: "missing-duration"
            )
        }
        let normalized = min(max(targetSeconds / duration, 0), 1)
        return AnchorSelection(
            sourceTrackIndex: nil,
            anchorIndex: nil,
            anchor: nil,
            estimatedOffset: clamp(Int64((Double(fileLength - 1) * normalized).rounded())),
            reason: "normalized-fallback"
        )
    }

    private func cueBackedAnchorSelection(
        targetSeconds: Double,
        clamp: (Int64) -> Int64
    ) -> AnchorSelection? {
        let anchorTrackIndex: Int? = {
            if let anchors = seekMap.anchorsByTrack[trackIndex], !anchors.isEmpty { return trackIndex }
            if let anchors = seekMap.anchorsByTrack[-1], !anchors.isEmpty { return -1 }
            return nil
        }()
        guard let anchorTrackIndex,
              let anchors = seekMap.anchorsByTrack[anchorTrackIndex],
              !anchors.isEmpty else {
            return nil
        }

        if let first = anchors.first, targetSeconds <= first.timeSeconds {
            // For targets at/near head, probe from file head if the first cue starts after zero so initial media is not skipped.
            return AnchorSelection(
                sourceTrackIndex: anchorTrackIndex,
                anchorIndex: 0,
                anchor: first,
                estimatedOffset: clamp(0),
                reason: "before-first-anchor"
            )
        }

        let bracket = anchorBracket(for: targetSeconds, anchors: anchors)
        if let lower = bracket.lower, let upper = bracket.upper {
            let deltaSeconds = upper.anchor.timeSeconds - lower.anchor.timeSeconds
            let deltaBytes = upper.anchor.clusterOffset - lower.anchor.clusterOffset
            if deltaSeconds.isFinite, deltaSeconds > 0, deltaBytes != 0 {
                let ratio = (targetSeconds - lower.anchor.timeSeconds) / deltaSeconds
                let interpolated = Double(lower.anchor.clusterOffset) + (ratio * Double(deltaBytes))
                return AnchorSelection(
                    sourceTrackIndex: anchorTrackIndex,
                    anchorIndex: lower.index,
                    anchor: lower.anchor,
                    estimatedOffset: clamp(Int64(interpolated.rounded())),
                    reason: "interpolated-between-anchors"
                )
            }
        }
        if let lower = bracket.lower {
            return AnchorSelection(
                sourceTrackIndex: anchorTrackIndex,
                anchorIndex: lower.index,
                anchor: lower.anchor,
                estimatedOffset: clamp(lower.anchor.clusterOffset),
                reason: "anchor-at-or-before-target"
            )
        }
        return AnchorSelection(
            sourceTrackIndex: anchorTrackIndex,
            anchorIndex: nil,
            anchor: nil,
            estimatedOffset: clamp(0),
            reason: "anchor-fallback-head"
        )
    }

    private func cueLocalSpanBytes(
        targetSeconds: Double,
        anchorSelection: AnchorSelection
    ) -> Int64? {
        guard let sourceTrackIndex = anchorSelection.sourceTrackIndex,
              let anchors = seekMap.anchorsByTrack[sourceTrackIndex],
              !anchors.isEmpty else {
            return nil
        }

        let bracket = anchorBracket(for: targetSeconds, anchors: anchors)
        if let lower = bracket.lower, let upper = bracket.upper {
            let span = abs(upper.anchor.clusterOffset - lower.anchor.clusterOffset)
            return span > 0 ? span : nil
        }
        if let lower = bracket.lower {
            let tailSpan = max(Int64(1), fileLength - lower.anchor.clusterOffset)
            return tailSpan
        }
        if let upper = bracket.upper {
            let headSpan = max(Int64(1), upper.anchor.clusterOffset)
            return headSpan
        }
        return nil
    }

    private func anchorBracket(
        for targetSeconds: Double,
        anchors: [SeekMap.Anchor]
    ) -> (lower: (index: Int, anchor: SeekMap.Anchor)?, upper: (index: Int, anchor: SeekMap.Anchor)?) {
        guard !anchors.isEmpty else { return (nil, nil) }
        var low = 0
        var high = anchors.count
        while low < high {
            let mid = (low + high) / 2
            if anchors[mid].timeSeconds <= targetSeconds {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let lower = low > 0 ? (index: low - 1, anchor: anchors[low - 1]) : nil
        let upper = low < anchors.count ? (index: low, anchor: anchors[low]) : nil
        return (lower, upper)
    }

    #if DEBUG
    private func assertRangePlannerInvariants(
        _ ranges: [Range<Int64>],
        budget: Int64,
        context: String,
        direction: SeekContinuationDirection? = nil
    ) {
        var totalBytes: Int64 = 0
        var previous: Range<Int64>?
        for range in ranges {
            assert(range.lowerBound >= 0, "planner[\(context)] lower bound is negative")
            assert(range.upperBound <= fileLength, "planner[\(context)] upper bound exceeds file length")
            assert(range.upperBound > range.lowerBound, "planner[\(context)] range must be non-empty")
            totalBytes += (range.upperBound - range.lowerBound)
            if let previous {
                assert(previous != range, "planner[\(context)] duplicate adjacent ranges")
                if let direction {
                    switch direction {
                    case .forward:
                        assert(
                            range.lowerBound >= previous.lowerBound,
                            "planner[\(context)] forward ranges must not move backward"
                        )
                    case .backward:
                        assert(
                            range.upperBound <= previous.upperBound,
                            "planner[\(context)] backward ranges must not move forward"
                        )
                    }
                }
            }
            previous = range
        }
        assert(totalBytes <= budget, "planner[\(context)] total planned bytes exceed budget")
    }
    #endif
}
