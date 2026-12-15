import Foundation

/// Offscreen extended-linear HDR output uses 1.0 at ``sdrPeakNits``; the presenter
/// scales that reference by EDR headroom to estimate display peak for Dolby Vision trims.
public enum ToneMapping {
    /// SDR reference white in nits.
    public static let sdrPeakNits: Float = 100.0

    /// HLG reference display peak in nits, used for a consistent system gamma.
    static let hlgReferencePeakNits: Float = 1000.0

    /// PQ signal [0, 1] to absolute luminance in nits [0, 10000].
    static func pqToNits(_ pq: Float) -> Float {
        guard pq > 0 else { return 0 }
        let m1: Float = 0.1593017578125
        let m2: Float = 78.84375
        let c1: Float = 0.8359375
        let c2: Float = 18.8515625
        let c3: Float = 18.6875

        let p = pow(pq, 1.0 / m2)
        let num = max(p - c1, 0)
        let den = c2 - c3 * p
        return pow(num / max(den, 1e-6), 1.0 / m1) * 10000.0
    }
}
