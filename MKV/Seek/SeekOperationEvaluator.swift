import Foundation

/// Navigation evidence is independent of cache ownership and publication validation.
public enum SeekMissingEvidence: String, Sendable {
    case anchorAbsent, brokenSuccessorChain, predecessorContext, successorContext
    case presentationProgress, boundaryEvidence, targetNeighborhood
}

public struct SeekOperationProof: Sendable {
    public let request: SeekRequest
    public let snapshot: MKVCursorCacheSnapshot
    public let coverage: CoverageProof
}

public enum SeekOperationOutcome: Sendable {
    case satisfied(SeekOperationProof)
    case needsReconstruction(SeekMissingEvidence)
    case unsupported(String)
}

public struct SeekOperationEvaluator: Sendable {
    public init() {}

    /// The same safe presentation interior is used by the host cursor. Counts
    /// larger than this view traverse a proven partial interval before refilling.
    public static func traversableBounds(count: Int, timeline: MKVSampleCoverageTimeline,
                                         reorderDepth: Int, reachesHead: Bool, reachesTail: Bool) -> ClosedRange<Int>? {
        precondition(count > 0)
        guard timeline == .presentation, reorderDepth > 0 else { return 0...(count - 1) }
        let lower = reachesHead ? 0 : reorderDepth
        let upper = reachesTail ? count - 1 : count - reorderDepth - 1
        return lower <= upper ? lower...upper : nil
    }

    public static func hasProvenTraversal(_ samples: ArraySlice<MKVSampleModel>) -> Bool {
        samples.allSatisfy { $0.hasCanonicalTiming && $0.pts.isFinite && $0.dts?.isFinite == true &&
            $0.duration.map { $0.isFinite && $0 > 0 } == true &&
            ($0.dts ?? .infinity) <= $0.pts + 0.000_001 } &&
        zip(samples, samples.dropFirst()).allSatisfy { $0.nextDecodeOffset == $1.offset &&
            $0.offset < $1.offset && $0.dts! < $1.dts! &&
            ($0.nextDecodeTimestamp == nil || $0.nextDecodeTimestamp == $1.dts) }
    }

    public func evaluate(request: SeekRequest, snapshot: MKVCursorCacheSnapshot,
                         reorderDepth: Int, loadedRange: Range<Int64>) -> SeekOperationOutcome {
        let samples = snapshot.samples
        guard (0...64).contains(reorderDepth) else { return .unsupported("Reorder depth exceeds supported operation profile") }
        guard !samples.isEmpty else { return .needsReconstruction(.anchorAbsent) }
        let analysis = snapshot.analysis
        let evidence = analysis.navigationEvidence
        guard evidence.hasValidRecords(from: 0, to: samples.count - 1) else {
            return .unsupported("Operation view contains unresolved timing")
        }
        guard evidence.provesTraversal(from: 0, to: samples.count - 1) else {
            return .needsReconstruction(.brokenSuccessorChain)
        }
        let presentationOrder = request.timeline == .presentation ? analysis.presentationOrderDecodeIndices : []
        func decodeIndex(at position: Int) -> Int {
            request.timeline == .presentation ? presentationOrder[position] : position
        }
        func time(at position: Int) -> Double {
            let sample = samples[decodeIndex(at: position)]
            return request.timeline == .presentation ? sample.pts : sample.dts!
        }
        let bounds = Self.traversableBounds(count: samples.count, timeline: request.timeline,
            reorderDepth: reorderDepth, reachesHead: snapshot.reachesTrackHead, reachesTail: snapshot.reachesTrackTail)
        func satisfied(_ status: CoverageProof.Status, _ reason: String) -> SeekOperationOutcome {
            .satisfied(.init(request: request, snapshot: snapshot, coverage: .init(status: status,
                lowerBoundSeconds: time(at: 0),
                upperBoundSeconds: time(at: samples.count - 1), acceptedGapSeconds: 0, observedGapSeconds: nil,
                loadedByteRange: loadedRange, sampledCount: samples.count, reason: reason)))
        }
        if let direction = request.continuationDirection {
            guard let anchor = request.anchorOffset else { return .needsReconstruction(.anchorAbsent) }
            var low = 0, high = samples.count
            while low < high {
                let mid = (low + high) / 2
                if samples[mid].offset < anchor { low = mid + 1 } else { high = mid }
            }
            guard low < samples.count, samples[low].offset == anchor else {
                return .needsReconstruction(.anchorAbsent)
            }
            let position = request.timeline == .presentation
                ? analysis.presentationPositionByDecodeIndex[low] : low
            let boundary = direction == .forward ? snapshot.reachesTrackTail : snapshot.reachesTrackHead
            let eligible = bounds.map { $0.contains(position) && (direction == .forward ? position < $0.upperBound : position > $0.lowerBound) } ?? false
            if eligible { return satisfied(.exact, "exact anchor and eligible partial traversal") }
            if boundary, bounds?.contains(position) == true { return satisfied(.boundaryPinned, "proven requested track boundary") }
            return .needsReconstruction(request.timeline == .presentation ? .presentationProgress :
                (direction == .forward ? .successorContext : .predecessorContext))
        }
        if request.targetSeconds == .infinity {
            return snapshot.reachesTrackTail && bounds?.contains(samples.count - 1) == true
                ? satisfied(.boundaryPinned, "proven track tail") : .needsReconstruction(.successorContext)
        }
        guard let target = request.targetSeconds, target.isFinite else {
            return snapshot.reachesTrackHead && snapshot.reachesTrackTail
                ? satisfied(.exact, "complete track view") : .needsReconstruction(.boundaryEvidence)
        }
        // A gap threshold or proximity to a file end is never sample evidence.
        if target < time(at: 0) {
            return snapshot.reachesTrackHead && bounds?.contains(0) == true ? satisfied(.boundaryPinned, "proven track head") : .needsReconstruction(.predecessorContext)
        }
        if target > time(at: samples.count - 1) {
            return snapshot.reachesTrackTail && bounds?.contains(samples.count - 1) == true ? satisfied(.boundaryPinned, "proven track tail") : .needsReconstruction(.successorContext)
        }
        var low = 0, high = samples.count
        while low < high {
            let mid = (low + high) / 2
            let before = request.targetSelection == .floor ? time(at: mid) <= target : time(at: mid) < target
            if before { low = mid + 1 } else { high = mid }
        }
        let position = request.targetSelection == .floor ? low - 1 : low
        guard let bounds, bounds.contains(position) else { return .needsReconstruction(.targetNeighborhood) }
        // The bracket proves floor/ceiling selection cannot be changed by unseen records; exact timestamps need no gap rule.
        if time(at: position) != target {
            if request.targetSelection == .floor && position == samples.count - 1 && !snapshot.reachesTrackTail {
                return .needsReconstruction(.successorContext)
            }
            if request.targetSelection == .ceiling && position == 0 && !snapshot.reachesTrackHead {
                return .needsReconstruction(.predecessorContext)
            }
        }
        return satisfied(.exact, "canonical target selection in proven chain")
    }
}
