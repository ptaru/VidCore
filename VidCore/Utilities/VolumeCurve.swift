import Foundation

/// Shared perceptual volume curve for Mac and iOS: gain is the slider cubed.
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
