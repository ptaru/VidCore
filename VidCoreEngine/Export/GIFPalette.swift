import Foundation
import simd

/// Chooses a GIF frame's colours by median cut over a colour histogram.
enum GIFPalette {
    /// Levels per channel of the GPU histogram (`EXPORT_HISTOGRAM_BITS`).
    static let levels = 1 << Int(EXPORT_HISTOGRAM_BITS)
    static var binCount: Int { levels * levels * levels }

    private struct Entry {
        let color: SIMD3<Float>
        let count: Float
    }

    private struct Box {
        var entries: ArraySlice<Entry>
        var population: Float { entries.reduce(0) { $0 + $1.count } }

        var extent: SIMD3<Float> {
            var low = SIMD3<Float>(repeating: .infinity)
            var high = -low
            for entry in entries {
                low = pointwiseMin(low, entry.color)
                high = pointwiseMax(high, entry.color)
            }
            return high - low
        }

        var mean: SIMD3<Float> {
            var sum = SIMD3<Float>.zero
            var weight: Float = 0
            for entry in entries {
                sum += entry.color * entry.count
                weight += entry.count
            }
            return weight > 0 ? sum / weight : .zero
        }
    }

    /// Up to `maximumColors` colours in [0, 1] from a `binCount` histogram binned red-major as `exportColorHistogram` counts.
    static func colors(histogram: UnsafeBufferPointer<UInt32>, maximumColors: Int = 256) -> [SIMD3<Float>] {
        let bits = Int(EXPORT_HISTOGRAM_BITS)
        let mask = levels - 1
        let scale = 1 / Float(levels - 1)
        var entries: [Entry] = []
        for (bin, count) in histogram.enumerated() where count > 0 {
            let color = SIMD3(Float(bin >> (2 * bits)), Float((bin >> bits) & mask), Float(bin & mask)) * scale
            entries.append(Entry(color: color, count: Float(count)))
        }
        guard !entries.isEmpty else { return [.zero] }

        var boxes = [Box(entries: entries[...])]
        while boxes.count < maximumColors {
            // Split the box with the largest population-weighted widest-channel extent.
            var best: (index: Int, score: Float, channel: Int)?
            for (index, box) in boxes.enumerated() where box.entries.count > 1 {
                let extent = box.extent
                let channel = extent.x >= extent.y && extent.x >= extent.z ? 0 : (extent.y >= extent.z ? 1 : 2)
                let score = extent[channel] * box.population.squareRoot()
                if score > 0, score > best?.score ?? 0 { best = (index, score, channel) }
            }
            guard let best else { break }
            var box = boxes[best.index]
            var sorted = Array(box.entries)
            sorted.sort { $0.color[best.channel] < $1.color[best.channel] }
            // Split at the weighted median, keeping at least one entry each side.
            let half = box.population / 2
            var running: Float = 0
            var split = 1
            for (offset, entry) in sorted.enumerated() {
                running += entry.count
                if running >= half {
                    split = min(max(offset + 1, 1), sorted.count - 1)
                    break
                }
            }
            box.entries = sorted[0..<split]
            boxes[best.index] = box
            boxes.append(Box(entries: sorted[split...]))
        }
        return boxes.map(\.mean)
    }

    static func tableEntries(_ colors: [SIMD3<Float>]) -> [SIMD3<UInt8>] {
        colors.map { SIMD3<UInt8>((simd_clamp($0, .zero, .one) * 255).rounded(.toNearestOrEven)) }
    }
}

/// Picks which decoded frames a fixed-rate export shows and for how long: each frame covers
/// output ticks from its time until the next frame's, or none when no tick falls in its span.
struct ExportFrameSampler {
    let frameRate: Double
    private var ticks = 0

    init(frameRate: Double) {
        precondition(frameRate > 0)
        self.frameRate = frameRate
    }

    /// Output ticks a frame shown until `end` (seconds from export start) covers, or nil; frames arrive in order.
    mutating func ticks(until end: Double) -> Range<Int>? {
        let first = ticks
        while Double(ticks) / frameRate < end - 1e-9 { ticks += 1 }
        return ticks > first ? first..<ticks : nil
    }

    /// Hundredths of a second that `ticks` last, rounded so delays never drift.
    func delay(_ ticks: Range<Int>) -> Int {
        func centiseconds(_ tick: Int) -> Int { Int((Double(tick) * 100 / frameRate).rounded()) }
        return centiseconds(ticks.upperBound) - centiseconds(ticks.lowerBound)
    }
}
