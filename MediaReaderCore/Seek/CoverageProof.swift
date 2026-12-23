import Foundation

public struct CoverageProof: Sendable {
    public enum Status: Sendable {
        case exact
        case boundaryPinned
        case insufficient
    }

    public let status: Status
    public let lowerBoundSeconds: Double?
    public let upperBoundSeconds: Double?
    public let acceptedGapSeconds: Double
    public let observedGapSeconds: Double?
    public let loadedByteRange: Range<Int64>
    public let sampledCount: Int
    public let reason: String

    public init(status: Status, lowerBoundSeconds: Double?, upperBoundSeconds: Double?, acceptedGapSeconds: Double, observedGapSeconds: Double?, loadedByteRange: Range<Int64>, sampledCount: Int, reason: String) {
        self.status = status
        self.lowerBoundSeconds = lowerBoundSeconds
        self.upperBoundSeconds = upperBoundSeconds
        self.acceptedGapSeconds = acceptedGapSeconds
        self.observedGapSeconds = observedGapSeconds
        self.loadedByteRange = loadedByteRange
        self.sampledCount = sampledCount
        self.reason = reason
    }
}
