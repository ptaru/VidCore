import Foundation

/// Stem levels chosen by the viewer. A stem not listed plays at 1.
public struct StemLevels: Hashable, Sendable {
    public var gains: [String: Float]

    public init(gains: [String: Float] = [:]) {
        self.gains = gains
    }

    public func gain(_ stem: String) -> Float { gains[stem] ?? 1 }

    /// Whether every stem plays at full level, so the mix needs no separation.
    public var isNeutral: Bool { gains.values.allSatisfy { $0 == 1 } }
}

/// Rebuilds a channel from mix/stems: `out = r·mix + Σ (gᵢ − r)·stemᵢ` (residual never computed); `wet`
/// crossfades mix 0 → result 1.
public enum StemMix {
    public static func apply(
        to channel: UnsafeMutablePointer<Float>, count: Int, residualGain: Float,
        stems: [(delta: Float, samples: UnsafePointer<Float>)], wet: (Int) -> Float
    ) {
        for i in 0..<count {
            let w = wet(i)
            guard w > 0 else { continue }
            let mix = channel[i]
            var separated = residualGain * mix
            for stem in stems { separated += stem.delta * stem.samples[i] }
            channel[i] = mix + w * (separated - mix)
        }
    }

    /// As above, but replaces one stem's gain per sample; nil selects the residual.
    public static func applyFade(
        to channel: UnsafeMutablePointer<Float>, count: Int, residualGain: Float,
        stems: [(delta: Float, samples: UnsafePointer<Float>)], index: Int?,
        wet: (Int) -> Float, gain: (Int) -> Float
    ) {
        for i in 0..<count {
            let mix = channel[i]
            let r = index == nil ? gain(i) : residualGain
            var separated = r * mix
            for (j, stem) in stems.enumerated() {
                let level = j == index ? gain(i) : residualGain + stem.delta
                separated += (level - r) * stem.samples[i]
            }
            channel[i] = mix + wet(i) * (separated - mix)
        }
    }

    /// Scales a channel no stem covers (surrounds, LFE) as residual.
    public static func applyResidual(
        to channel: UnsafeMutablePointer<Float>, count: Int, residualGain: Float, wet: (Int) -> Float
    ) {
        for i in 0..<count {
            let w = wet(i)
            channel[i] *= 1 + w * (residualGain - 1)
        }
    }
}

/// Eases between gains in perceptual (cube-root) space.
public struct StemFade: Sendable {
    public static let delay = 0.3
    public static let duration = 0.38

    private let start: Float
    private let target: Float
    private let initialLevel: Float
    private let change: Float
    private let delay: Double
    public var end: Double { delay + Self.duration }

    public init(target: Float, from start: Float = 1, delay: Double = StemFade.delay) {
        self.start = start
        self.target = target
        self.delay = delay
        initialLevel = cbrtf(start)
        change = cbrtf(target) - initialLevel
    }

    public func gain(at seconds: Double) -> Float {
        if seconds <= delay { return start }
        if seconds >= end { return target }
        let t = Float((seconds - delay) / Self.duration)
        let level = initialLevel + change * t * t * (3 - 2 * t)
        return level * level * level
    }
}
