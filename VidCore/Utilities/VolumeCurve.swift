import Foundation

/// Shared perceptual volume curve: gain = slider³.
enum VolumeCurve {
    static func gain(fromSlider value: Double) -> Double {
        let clamped = max(0.0, min(value, 1.0))
        return clamped * clamped * clamped
    }

    static func slider(fromGain gain: Double) -> Double {
        let clamped = max(0.0, min(gain, 1.0))
        return cbrt(clamped)
    }
}

/// Karaoke stem curve: gain = slider², since a stem under the mix sounds off at low levels and cube spends
/// bottom on silence.
enum StemCurve {
    /// Karaoke starting slider position (about -24 dB).
    static let startingLevel: Float = 0.25

    static func gain(fromSlider value: Float) -> Float {
        let clamped = max(0, min(value, 1))
        return clamped * clamped
    }

    static func slider(fromGain gain: Float) -> Float {
        max(0, min(gain, 1)).squareRoot()
    }
}
