import Foundation

struct MKVSampleWindow: Sendable {
    private(set) var records = MKVSampleRecords(samples: [])
    var samplesByOffset: [MKVSampleModel] { records.samples }

    private(set) var minPTS: Double = .infinity
    private(set) var maxPTS: Double = -.infinity
    private(set) var maxEndPTS: Double = -.infinity

    private(set) var minDTS: Double = .infinity
    private(set) var maxDTS: Double = -.infinity
    private(set) var maxEndDTS: Double = -.infinity

    private(set) var minOffset: Int64 = .max
    private(set) var maxOffset: Int64 = .min
    private(set) var maxEndOffset: Int64 = .min

    var count: Int { samplesByOffset.count }
    var isEmpty: Bool { samplesByOffset.isEmpty }

    init() {}

    mutating func update(with mergedSamplesByOffset: [MKVSampleModel], maxSamples: Int) {
        let finalSamplesByOffset: [MKVSampleModel]
        if mergedSamplesByOffset.count > maxSamples {
            finalSamplesByOffset = Array(mergedSamplesByOffset.suffix(maxSamples))
        } else {
            finalSamplesByOffset = mergedSamplesByOffset
        }

        self.records = MKVSampleRecords(samples: finalSamplesByOffset)
        
        updateBounds()
    }

    private mutating func updateBounds() {
        var newMinPTS = Double.infinity
        var newMaxPTS = -Double.infinity
        var newMaxEndPTS = -Double.infinity
        var newMinDTS = Double.infinity
        var newMaxDTS = -Double.infinity
        var newMaxEndDTS = -Double.infinity
        var newMinOffset = Int64.max
        var newMaxOffset = Int64.min
        var newMaxEndOffset = Int64.min

        for sample in samplesByOffset {
            let pts = sample.pts
            let duration = max(0.0, sample.duration ?? 0.0)
            newMinPTS = min(newMinPTS, pts)
            newMaxPTS = max(newMaxPTS, pts)
            newMaxEndPTS = max(newMaxEndPTS, pts + duration)

            let dts = sample.dts ?? pts
            newMinDTS = min(newMinDTS, dts)
            newMaxDTS = max(newMaxDTS, dts)
            newMaxEndDTS = max(newMaxEndDTS, dts + duration)

            newMinOffset = min(newMinOffset, sample.offset)
            newMaxOffset = max(newMaxOffset, sample.offset)
            newMaxEndOffset = max(newMaxEndOffset, sample.offset + Int64(sample.size))
        }

        self.minPTS = newMinPTS
        self.maxPTS = newMaxPTS
        self.maxEndPTS = newMaxEndPTS
        self.minDTS = newMinDTS
        self.maxDTS = newMaxDTS
        self.maxEndDTS = newMaxEndDTS
        self.minOffset = newMinOffset
        self.maxOffset = newMaxOffset
        self.maxEndOffset = newMaxEndOffset
    }

    mutating func update(with records: MKVSampleRecords, maxSamples: Int) {
        if records.samples.count > maxSamples { update(with: records.samples, maxSamples: maxSamples) }
        else {
            self.records = records
            updateBounds()
        }
    }

    func exactOffsetIndex(_ offset: Int64) -> Int? {
        var low = 0, high = samplesByOffset.count
        while low < high {
            let mid = (low + high) / 2
            if samplesByOffset[mid].offset < offset { low = mid + 1 } else { high = mid }
        }
        return low < samplesByOffset.count && samplesByOffset[low].offset == offset ? low : nil
    }

    func bestAnchorIndex(
        around anchorSeconds: Double,
        timeline: MKVSampleCoverageTimeline
    ) -> Int? {
        // Floor keeps the greatest decode offset for equal times (as the former upper-bound search did);
        // before the first time, keep the smallest offset among the earliest records.
        var floor: Int?, earliest: Int?
        func time(_ index: Int) -> Double {
            timeline == .presentation ? samplesByOffset[index].pts :
                (samplesByOffset[index].dts ?? samplesByOffset[index].pts)
        }
        for index in samplesByOffset.indices {
            let value = time(index)
            if earliest == nil || value < time(earliest!) { earliest = index }
            if value <= anchorSeconds, floor == nil || value >= time(floor!) { floor = index }
        }
        return floor ?? earliest
    }
}
