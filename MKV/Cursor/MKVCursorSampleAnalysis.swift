import Foundation

public final class MKVCursorSampleAnalysis: Sendable {
    public let hasCanonicalTiming: Bool
    public let navigationEvidence: MKVCursorNavigationEvidence
    public let samples: [MKVSampleModel]
    public let decodeTimelineByDecodeIndex: [Double]
    public let presentationOrderDecodeIndices: [Int]
    public let presentationPositionByDecodeIndex: [Int]
    public let presentationPTSByPosition: [Double]
    public let prefixMaxPTS: [Double]
    public let suffixMinPTS: [Double]
    public let averageExplicitSampleDuration: Double?

    public init(samples: [MKVSampleModel]) {
        self.samples = samples
        navigationEvidence = MKVCursorNavigationEvidence(samples: samples)
        let count = samples.count
        var decode = [Double](); decode.reserveCapacity(count)
        var prefix = [Double](); prefix.reserveCapacity(count)
        var canonical = true, monotonicPTS = true
        var durationSum = 0.0, durationCount = 0
        var maximum: Double?
        for (index, sample) in samples.enumerated() {
            canonical = canonical && sample.hasCanonicalTiming
            decode.append(sample.dts ?? sample.pts)
            if index > 0, !(samples[index - 1].pts <= sample.pts) { monotonicPTS = false }
            if let duration = sample.duration, duration.isFinite, duration > 0 {
                durationSum += duration; durationCount += 1
            }
            maximum = maximum.map { max($0, sample.pts) } ?? sample.pts
            prefix.append(maximum!)
        }
        hasCanonicalTiming = canonical
        // Raw metadata stays representable for format metrics but gains no synthetic decode clock or navigation authority before publication.
        decodeTimelineByDecodeIndex = decode
        let order = monotonicPTS ? Array(samples.indices) : samples.indices.sorted {
            if samples[$0].pts == samples[$1].pts { return $0 < $1 }
            return samples[$0].pts < samples[$1].pts
        }
        presentationOrderDecodeIndices = order
        var positions = Array(repeating: -1, count: count)
        var orderedPTS = [Double](); orderedPTS.reserveCapacity(count)
        for (position, index) in order.enumerated() {
            positions[index] = position
            orderedPTS.append(samples[index].pts)
        }
        presentationPositionByDecodeIndex = positions
        presentationPTSByPosition = orderedPTS
        averageExplicitSampleDuration = durationCount > 0 ? durationSum / Double(durationCount) : nil
        prefixMaxPTS = prefix
        var suffix = Array(repeating: 0.0, count: count)
        if let last = samples.last {
            var running = last.pts
            for index in samples.indices.reversed() {
                running = min(running, samples[index].pts)
                suffix[index] = running
            }
        }
        suffixMinPTS = suffix
        // Invalid input stays representable so the proof evaluator can reject it; timing validity lives in navigationEvidence, never ordering.
    }
}
