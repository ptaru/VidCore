import Foundation

public struct SeekMap: Sendable {
    public struct Anchor: Sendable {
        public let timeSeconds: Double
        public let clusterOffset: Int64
        public let isKeyframeAligned: Bool

        public init(timeSeconds: Double, clusterOffset: Int64, isKeyframeAligned: Bool) {
            self.timeSeconds = timeSeconds
            self.clusterOffset = clusterOffset
            self.isKeyframeAligned = isKeyframeAligned
        }
    }

    public struct TimelineStats: Sendable {
        public let medianStepSeconds: Double
        public let p95StepSeconds: Double
        public let estimatedGOPSeconds: Double
        public let maxReorderFrames: Int

        public init(medianStepSeconds: Double, p95StepSeconds: Double, estimatedGOPSeconds: Double, maxReorderFrames: Int) {
            self.medianStepSeconds = medianStepSeconds
            self.p95StepSeconds = p95StepSeconds
            self.estimatedGOPSeconds = estimatedGOPSeconds
            self.maxReorderFrames = max(0, maxReorderFrames)
        }
    }

    public let fileLength: Int64
    public let durationSeconds: Double?
    public let anchorsByTrack: [Int: [Anchor]]
    public let statsByTrack: [Int: TimelineStats]
    public let revision: Int

    public init(fileLength: Int64, durationSeconds: Double?, anchorsByTrack: [Int: [Anchor]], statsByTrack: [Int: TimelineStats], revision: Int) {
        self.fileLength = fileLength
        self.durationSeconds = durationSeconds
        self.anchorsByTrack = anchorsByTrack
        self.statsByTrack = statsByTrack
        self.revision = revision
    }
}
