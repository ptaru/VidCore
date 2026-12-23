import Foundation

public final class MediaCursorSampleAnalysis: Sendable {
    public let hasCanonicalTiming: Bool
    public let navigationEvidence: MediaCursorNavigationEvidence
    public let samples: [MediaSample]
    public let decodeTimelineByDecodeIndex: [Double]
    public let presentationOrderDecodeIndices: [Int]
    public let presentationPositionByDecodeIndex: [Int]
    public let presentationPTSByPosition: [Double]
    public let prefixMaxPTS: [Double]
    public let suffixMinPTS: [Double]
    public let averageExplicitSampleDuration: Double?

    public init(samples: [MediaSample]) {
        self.samples = samples
        navigationEvidence = MediaCursorNavigationEvidence(samples: samples)
        let count = samples.count
        var decode = [Double](); decode.reserveCapacity(count)
        var ptsValues = [Double](); ptsValues.reserveCapacity(count)
        var prefix = [Double](); prefix.reserveCapacity(count)
        var canonical = true, monotonicPTS = true
        var durationSum = 0.0, durationCount = 0
        var maximum: Double?
        for (index, sample) in samples.enumerated() {
            canonical = canonical && sample.hasCanonicalTiming
            let pts = sample.pts
            ptsValues.append(pts)
            decode.append(sample.dts ?? pts)
            if index > 0, !(ptsValues[index - 1] <= pts) { monotonicPTS = false }
            if let duration = sample.duration, duration.isFinite, duration > 0 {
                durationSum += duration; durationCount += 1
            }
            maximum = maximum.map { max($0, pts) } ?? pts
            prefix.append(maximum!)
        }
        hasCanonicalTiming = canonical
        // Raw metadata stays representable for format metrics but gains no synthetic decode clock or navigation authority before publication.
        decodeTimelineByDecodeIndex = decode
        let order = monotonicPTS ? Array(samples.indices) : samples.indices.sorted {
            let lhs = ptsValues[$0], rhs = ptsValues[$1]
            if lhs == rhs { return $0 < $1 }
            return lhs < rhs
        }
        presentationOrderDecodeIndices = order
        var positions = Array(repeating: -1, count: count)
        var orderedPTS = [Double](); orderedPTS.reserveCapacity(count)
        for (position, index) in order.enumerated() {
            positions[index] = position
            orderedPTS.append(ptsValues[index])
        }
        presentationPositionByDecodeIndex = positions
        presentationPTSByPosition = orderedPTS
        averageExplicitSampleDuration = durationCount > 0 ? durationSum / Double(durationCount) : nil
        prefixMaxPTS = prefix
        var suffix = Array(repeating: 0.0, count: count)
        if count > 0 {
            var running = ptsValues[count - 1]
            for index in stride(from: count - 1, through: 0, by: -1) {
                running = min(running, ptsValues[index])
                suffix[index] = running
            }
        }
        suffixMinPTS = suffix
        // Invalid input stays representable so the proof evaluator can reject it; timing validity lives in navigationEvidence, never ordering.
    }
}
