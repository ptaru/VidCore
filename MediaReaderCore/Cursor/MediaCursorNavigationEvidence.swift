import Foundation

/// Mirrors SeekOperationEvaluator.hasProvenTraversal with prefix counts for O(1) inclusive interval proofs.
public struct MediaCursorNavigationEvidence: Sendable {
    private let invalidRecords: [Int]
    private let brokenEdges: [Int]
    public let count: Int

    public init(samples: [MediaSample]) {
        count = samples.count
        var records = [0]
        var edges = [0]
        records.reserveCapacity(samples.count + 1)
        edges.reserveCapacity(samples.count + 1)
        for (index, sample) in samples.enumerated() {
            records.append(records.last! + (sample.hasNavigableTiming ? 0 : 1))
            if index > 0 {
                edges.append(edges.last! + (samples[index - 1].isProvenPredecessor(of: sample) ? 0 : 1))
            }
        }
        invalidRecords = records
        brokenEdges = edges
    }

    public func hasValidRecords(from: Int, to: Int) -> Bool {
        let lower = min(from, to), upper = max(from, to)
        guard lower >= 0, upper < count else { return false }
        return invalidRecords[upper + 1] == invalidRecords[lower]
    }

    public func provesTraversal(from: Int, to: Int) -> Bool {
        let lower = min(from, to), upper = max(from, to)
        guard lower >= 0, upper < count else { return false }
        return invalidRecords[upper + 1] == invalidRecords[lower] &&
            brokenEdges[upper] == brokenEdges[lower]
    }
}
