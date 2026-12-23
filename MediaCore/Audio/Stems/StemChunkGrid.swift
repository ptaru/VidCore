import Foundation

/// Overlapping chunks in seconds: chunk `k` covers `[k × stride, k × stride + duration)`. Neighbours
/// share `overlap × duration`, crossfaded with raised-cosine weights normalised by covering weights.
public struct StemChunkGrid: Hashable, Sendable {
    public let duration: Double
    public let stride: Double
    public let ramp: Double

    public init(samples: Int, sampleRate: Double, overlap: Double) {
        duration = Double(samples) / sampleRate
        stride = duration * (1 - overlap)
        ramp = duration * overlap
    }

    public func start(of chunk: Int) -> Double { Double(chunk) * stride }

    /// Chunk whose stride slot contains `time` (first to separate for that playhead).
    public func chunk(at time: Double) -> Int { max(0, Int((time / stride).rounded(.down))) }

    public func chunks(covering start: Double, _ end: Double) -> ClosedRange<Int>? {
        guard end > start else { return nil }
        let first = max(0, Int(((start - duration) / stride).rounded(.down)) + 1)
        let last = max(0, Int((end / stride).rounded(.up)) - 1)
        // Guard against rounding: drop chunks that end at or before `start`.
        var lower = first
        while lower <= last, self.start(of: lower) + duration <= start { lower += 1 }
        return lower <= last ? lower...last : nil
    }

    /// Chunks holding samples `[first, first + count)` (chunk `k` starts at `round(k × stride × rate)`;
    /// -0.501 excludes boundary touches).
    public func chunks(coveringSamples first: Int, count: Int, rate: Double) -> ClosedRange<Int>? {
        guard count > 0, rate > 0 else { return nil }
        return chunks(covering: Double(first) / rate, (Double(first + count) - 0.501) / rate)
    }

    /// Crossfade weight at `offset` seconds into a chunk; never zero inside it.
    public func weight(at offset: Double) -> Float {
        guard ramp > 0 else { return 1 }
        let edge = min(offset, duration - offset)
        guard edge < ramp else { return 1 }
        let x = max(edge, 0) / ramp
        return Float(max(1e-3, 0.5 - 0.5 * cos(.pi * x)))
    }
}

/// The chunks to hold around a playhead, and the next one to separate.
public struct StemChunkPlan: Equatable, Sendable {
    public let keep: ClosedRange<Int>
    /// Nil when everything wanted is done.
    public let next: Int?
}

extension StemChunkGrid {
    public func lastChunk(duration: Double) -> Int {
        max(0, Int((duration / stride).rounded(.up)) - 1)
    }

    public func storageBytes(duration: Double, sampleRate: Double, channels: Int, stems: Int) -> Double {
        Double(lastChunk(duration: duration) + 1) * self.duration * sampleRate * Double(channels * stems)
            * Double(MemoryLayout<Float16>.size)
    }

    /// `wholeFile` separates playhead→end then start→playhead and keeps all; else keeps `behind`/`ahead`
    /// around playhead.
    public func plan(
        playhead: Double, duration: Double, behind: Double, ahead: Double, wholeFile: Bool,
        isDone: (Int) -> Bool
    ) -> StemChunkPlan {
        let end = duration > 0 ? duration : .infinity
        let now = max(0, min(playhead, end))
        let playing = chunks(covering: now, now + 0.001)?.lowerBound ?? chunk(at: now)
        func wanted(_ index: Int) -> Bool { !isDone(index) && start(of: index) < end }
        if wholeFile, duration > 0 {
            let last = lastChunk(duration: duration)
            let first = min(playing, last)
            return StemChunkPlan(
                keep: 0...last, next: (first...last).first(where: wanted) ?? (0..<first).first(where: wanted))
        }
        let back = max(0, now - behind)
        let lowest = chunks(covering: back, back + 0.001)?.lowerBound ?? 0
        let highest = chunk(at: min(now + ahead, max(0, end - 0.001)))
        return StemChunkPlan(
            keep: lowest...max(lowest, highest), next: (playing...max(playing, highest)).first(where: wanted))
    }
}
