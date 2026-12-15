import Foundation

public enum SeekError: Error, Sendable {
    case noAnchor(trackIndex: Int, targetSeconds: Double)
    case insufficientCoverage(trackIndex: Int, proof: CoverageProof)
    case ioBudgetExceeded(trackIndex: Int, targetSeconds: Double, loadedBytes: Int64)
    case decodeOrderConflict(trackIndex: Int, details: String)
    case cancelled
    case internalFailure(String)
}
