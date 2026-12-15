import Foundation

/// Mirrors SeekOperationEvaluator.hasProvenTraversal with prefix counts for O(1) inclusive interval proofs.
public struct MKVCursorNavigationEvidence: Sendable {
    private let invalidRecords: [Int]
    private let brokenEdges: [Int]
    public let count: Int

    public init(samples: [MKVSampleModel]) {
        count = samples.count
        var records = [0]
        var edges = [0]
        records.reserveCapacity(samples.count + 1)
        edges.reserveCapacity(samples.count + 1)
        for (index, sample) in samples.enumerated() {
            let valid = sample.hasCanonicalTiming && sample.pts.isFinite &&
                sample.dts?.isFinite == true && (sample.dts ?? .infinity) <= sample.pts + 0.000_001 &&
                sample.duration.map { $0.isFinite && $0 > 0 } == true
            records.append(records.last! + (valid ? 0 : 1))
            if index > 0 {
                let previous = samples[index - 1]
                let validEdge = previous.nextDecodeOffset == sample.offset && previous.offset < sample.offset &&
                    previous.dts != nil && sample.dts != nil && previous.dts! < sample.dts! &&
                    (previous.nextDecodeTimestamp.map { $0 == sample.dts } ?? true)
                edges.append(edges.last! + (validEdge ? 0 : 1))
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
