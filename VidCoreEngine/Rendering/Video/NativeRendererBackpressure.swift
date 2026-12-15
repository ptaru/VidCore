import Foundation

/// Measures a continuous interval of unreadiness while the media clock advances.
struct NativeRendererBackpressure {
    enum Decision: Equatable {
        case enqueue
        case wait
        case skip
        case fallBack
    }

    private static let fallbackDelay = 0.25
    private var blockedSince: Double?

    mutating func decide(
        ready: Bool, failed: Bool, immediately: Bool, playing: Bool,
        now: Double, lateness: Double, frameDuration: Double
    ) -> Decision {
        if failed { return .fallBack }
        if ready || immediately {
            blockedSince = nil
            return .enqueue
        }
        guard playing else {
            blockedSince = nil
            return .wait
        }
        guard blockedSince != nil || lateness >= 0 else { return .wait }
        let start = blockedSince ?? now
        blockedSince = start
        if now - start >= Self.fallbackDelay { return .fallBack }
        // Give the renderer one frame interval to recover before skipping a picture.
        return lateness > frameDuration ? .skip : .wait
    }
}
