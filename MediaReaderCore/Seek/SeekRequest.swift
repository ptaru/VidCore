import Foundation
import CoreMedia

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
    public let timeline: MediaSampleCoverageTimeline
    public let targetSeconds: Double?
    public let snapshotAnchorSeconds: Double?

    public let forceReload: Bool
    public let continuationDirection: SeekContinuationDirection?

    public init(trackIndex: Int, timeline: MediaSampleCoverageTimeline, targetSeconds: Double?, snapshotAnchorSeconds: Double?, forceReload: Bool, continuationDirection: SeekContinuationDirection?, anchorOffset: Int64? = nil, operationID: String? = nil, remainingCount: Int64? = nil, targetSelection: SeekTargetSelection = .floor) {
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
