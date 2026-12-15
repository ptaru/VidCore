import Foundation

// Volume preferences shared with Mac keys; fall back to registered defaults.
extension Preferences {
    private static let rememberVolumeKey = "rememberVolume"
    private static let volumeKey = "playbackVolume"

    static var rememberVolume: Bool {
        UserDefaults.standard.object(forKey: rememberVolumeKey) as? Bool ?? true
    }

    /// Playback gain for a new session, or nil when volume is not remembered.
    static var initialVolume: Double? {
        guard rememberVolume else { return nil }
        guard UserDefaults.standard.object(forKey: volumeKey) != nil else { return 1.0 }
        let stored = UserDefaults.standard.double(forKey: volumeKey)
        guard stored.isFinite else { return 1.0 }
        return min(max(stored, 0), 1)
    }

    static func recordVolume(_ volume: Double) {
        guard rememberVolume else { return }
        UserDefaults.standard.set(min(max(volume, 0), 1), forKey: volumeKey)
    }
}

/// Slider position before mute, per session, kept beside its volume helpers.
@MainActor
enum PhoneVolumeMemory {
    static var preMuteSlider: [ObjectIdentifier: Double] = [:]
}
