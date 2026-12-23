import Foundation
import MediaReaderCore

struct SeekProbeAccounting: Sendable {
    let limit: Int64
    private(set) var requestedRanges: [Range<Int64>] = []
    private(set) var requestedBytes: Int64 = 0
    private(set) var reusedBytes: Int64 = 0
    var remainingBytes: Int64 { max(0, limit - requestedBytes) }
    init(limit: Int64) { self.limit = max(0, limit) }
    mutating func reserve(_ range: Range<Int64>) -> Bool {
        let bytes = range.upperBound - range.lowerBound
        guard bytes > 0, bytes <= remainingBytes else { return false }
        requestedRanges.append(range); requestedBytes += bytes
        return true
    }
    mutating func noteReuse(_ range: Range<Int64>) { reusedBytes += range.upperBound - range.lowerBound }
    /// Union is diagnostic only. Overlap still consumes requested work budget.
    var unionBytes: Int64 {
        var end: Int64 = -1, total: Int64 = 0
        for range in requestedRanges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            total += max(0, range.upperBound - max(end, range.lowerBound))
            end = max(end, range.upperBound)
        }
        return total
    }
}

struct SeekReconstructionStage: Sendable {
    enum Purpose: String, Sendable { case continuationContextRepair, timingContextRepair }
    let purpose: Purpose
    let requirement: SeekMissingEvidence
    let range: Range<Int64>
}

struct SeekReconstructionPlanner: Sendable {
    static let initialContextBytes: Int64 = 4 * 1024 * 1024
    init() {}
    /// Bounded local work toward the missing edge, retaining anchor/opposite context; byte estimates locate
    /// work, never prove it.
    func repair(request: SeekRequest, requirement: SeekMissingEvidence,
                       evidence: MKVTimingReconstructionEvidence?, anchor: Int64,
                       fileLength: Int64, accounting: SeekProbeAccounting,
                       contextBytes: Int64 = Self.initialContextBytes) -> SeekReconstructionStage? {
        let available = min(fileLength, accounting.remainingBytes)
        let anchoredNavigation = request.anchorOffset != nil && requirement != .anchorAbsent
        // Without an exact anchor, a timing edge or target neighbourhood on the parsed page still enables
        // local repair; otherwise use broad recovery.
        let targetTimingEdge = request.continuationDirection == nil &&
            (requirement == .predecessorContext || requirement == .successorContext || requirement == .targetNeighborhood) &&
            evidence?.parsedRange.contains(anchor) == true
        let localRepair = anchoredNavigation || targetTimingEdge
        var span = localRepair ? min(available, max(2, contextBytes)) : available
        guard span > 1 else { return nil }
        var direction = request.continuationDirection
        if requirement == .predecessorContext { direction = .backward }
        if requirement == .successorContext { direction = .forward }
        // Withheld page edges are planning hints, not evidence; preserve a concrete navigation requirement.
        if requirement == .anchorAbsent || requirement == .targetNeighborhood || requirement == .boundaryEvidence,
           let evidence {
            if evidence.needsPredecessor && !evidence.needsSuccessor { direction = .backward }
            if evidence.needsSuccessor && !evidence.needsPredecessor { direction = .forward }
        }
        // Parsed coverage can exceed the published view; probes inside it return only the cached page, so
        // cross the raw edge.
        if localRepair, contextBytes < available, let evidence, evidence.parsedRange.contains(anchor) {
            let parsed = evidence.parsedRange
            let extra = min(span, direction == .forward ? fileLength - parsed.upperBound :
                (direction == .backward ? parsed.lowerBound : fileLength - (parsed.upperBound - parsed.lowerBound)))
            // Continuations own anchor/context; keep bounded opposite context to avoid re-reading a large
            // remote half (store supplies seam units).
            let oppositeContext = Self.initialContextBytes
            let retainedLower = anchoredNavigation && request.continuationDirection != nil && direction == .forward
                ? max(parsed.lowerBound, anchor - min(anchor, oppositeContext)) : parsed.lowerBound
            let retainedUpper = anchoredNavigation && request.continuationDirection != nil && direction == .backward
                ? min(parsed.upperBound, anchor + min(fileLength - anchor, oppositeContext + 1)) : parsed.upperBound
            let retained = retainedUpper - retainedLower
            if extra > 0, retained <= available - extra {
                let range: Range<Int64>
                if direction == .forward { range = retainedLower..<(parsed.upperBound + extra) }
                else if direction == .backward { range = (parsed.lowerBound - extra)..<retainedUpper }
                else {
                    let lower = max(0, min(parsed.lowerBound - extra / 2, fileLength - retained - extra))
                    range = lower..<(lower + retained + extra)
                }
                if !accounting.requestedRanges.contains(where: { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }) {
                    return .init(purpose: request.continuationDirection == nil ? .timingContextRepair : .continuationContextRepair,
                                 requirement: requirement, range: range)
                }
            }
        }
        // If planned work covers a small repair, advance allowance without another contained probe; keep
        // broad fallback for large units.
        while true {
            let before = direction == .forward ? span / 4 : (direction == .backward ? span * 3 / 4 : span / 2)
            var lower = min(max(0, anchor - before), max(0, fileLength - span))
            if let evidence, evidence.parsedRange.contains(anchor) {
                let overlap = min(span / 4, 512 * 1024)
                // Reach beyond the parser's incomplete edge rather than widening an unrelated cue range, keeping the anchor inside.
                if direction == .forward && evidence.needsSuccessor {
                    let desiredEnd = min(fileLength, evidence.parsedRange.upperBound + overlap)
                    lower = max(lower, min(anchor, desiredEnd - span))
                } else if direction == .backward && evidence.needsPredecessor {
                    let desiredStart = max(0, evidence.parsedRange.lowerBound - overlap)
                    lower = min(lower, max(anchor - span + 1, desiredStart))
                }
                lower = min(max(0, lower), max(0, fileLength - span))
            }
            let range = lower..<(lower + span)
            if !accounting.requestedRanges.contains(where: { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }) {
                return .init(purpose: request.continuationDirection == nil ? .timingContextRepair : .continuationContextRepair,
                             requirement: requirement, range: range)
            }
            guard span < available else { return nil }
            span = span > available / 2 ? available : span * 2
        }
    }
}
