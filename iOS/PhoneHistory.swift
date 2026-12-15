import Foundation
import VidCoreEngine

/// Saved positions and disc titles, using the Mac `PlaybackHistoryManager`'s keys and rules:
/// standardised path, or base64 path+NUL+playlist for a title, capped at 200 entries.
@MainActor
final class PhonePlaybackHistory {
    static let shared = PhonePlaybackHistory()

    private static let resumePositionsKey = "resumePositions"
    private static let maxResumeCount = 200
    private static let lastDiscTitlesKey = "lastDiscTitles"
    private static let legacyResumePrefix = "resume."

    private let defaults = UserDefaults.standard
    private init() {}

    func clearResumePositions() {
        defaults.removeObject(forKey: Self.resumePositionsKey)
        defaults.removeObject(forKey: Self.lastDiscTitlesKey)
        clearLegacyResumeDefaults()
    }

    /// Removes `resume.<path>` keys from older iOS builds; recent files are separate.
    func clearLegacyResumeDefaults() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.legacyResumePrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    /// Remembers the disc title last watched under the disc's own menu, for continue.
    func saveLastDiscTitle(_ playlist: String?, for url: URL) {
        var titles = defaults.dictionary(forKey: Self.lastDiscTitlesKey) as? [String: String] ?? [:]
        let key = url.standardizedFileURL.path
        titles[key] = playlist
        if titles.count > Self.maxResumeCount, let first = titles.keys.first(where: { $0 != key }) {
            titles.removeValue(forKey: first)
        }
        defaults.set(titles, forKey: Self.lastDiscTitlesKey)
    }

    func lastDiscTitle(for url: URL) -> String? {
        guard Preferences.resumePlayback else { return nil }
        let titles = defaults.dictionary(forKey: Self.lastDiscTitlesKey) as? [String: String]
        return titles?[url.standardizedFileURL.path]
    }

    func savePosition(_ seconds: Double, duration: Double, for url: URL, playlist: String? = nil) {
        guard duration.isFinite, duration > 30, seconds.isFinite else { return }
        let path = resumeKey(for: url, playlist: playlist)
        var positions = defaults.dictionary(forKey: Self.resumePositionsKey) as? [String: Double] ?? [:]

        if seconds < 5 || seconds >= duration - 10 {
            positions.removeValue(forKey: path)
        } else {
            positions[path] = seconds
            if positions.count > Self.maxResumeCount {
                let overflow = positions.count - Self.maxResumeCount
                for key in positions.keys.prefix(overflow) where key != path {
                    positions.removeValue(forKey: key)
                }
            }
        }
        defaults.set(positions, forKey: Self.resumePositionsKey)
    }

    func savedPosition(for url: URL, playlist: String? = nil) -> Double? {
        guard Preferences.resumePlayback else { return nil }
        let path = resumeKey(for: url, playlist: playlist)
        let positions = defaults.dictionary(forKey: Self.resumePositionsKey) as? [String: Double]
        if let saved = positions?[path] { return saved }
        // Older iOS builds stored plain-file positions under `resume.<path>`.
        guard playlist == nil else { return nil }
        let legacy = defaults.double(forKey: Self.legacyResumePrefix + url.path)
        return legacy > 0 ? legacy : nil
    }

    private func resumeKey(for url: URL, playlist: String?) -> String {
        let path = url.standardizedFileURL.path
        guard let playlist else { return path }
        // A NUL separates the two components and cannot occur in a file path.
        return Data((path + "\0" + playlist).utf8).base64EncodedString()
    }
}

@MainActor
extension PhoneSession {
    /// Saves the current position like the Mac player; skips bundled sample clips.
    func savePlaybackPosition() {
        if suppressNextPositionSave {
            suppressNextPositionSave = false
            return
        }
        guard let url = file, url.isFileURL, !url.path.hasPrefix(Bundle.main.bundlePath) else { return }
        let seconds = airPlay.isActive ? airPlay.currentTime : player.currentTime
        let duration = player.duration
        let history = PhonePlaybackHistory.shared
        if discMenuActive {
            // Under the disc's menu, remember the title being watched (not a menu clip).
            guard discMenuOverlay == nil, (discMenu.state?.titleNumber ?? 0) > 0,
                  let title = selectedDiscTitle?.playlistName else { return }
            history.savePosition(seconds, duration: duration, for: url, playlist: title)
            history.saveLastDiscTitle(title, for: url)
            return
        }
        history.savePosition(seconds, duration: duration, for: url, playlist: selectedDiscTitle?.playlistName)
    }

    func savedPlaybackPosition(for url: URL, playlist: String? = nil) -> Double? {
        PhonePlaybackHistory.shared.savedPosition(for: url, playlist: playlist)
    }

    /// Position to resume from, or nil if none or too near the end; call after load so `duration` is known.
    func resumePlaybackPositionIfAny(for url: URL, playlist: String? = nil) -> Double? {
        guard let time = savedPlaybackPosition(for: url, playlist: playlist),
              time > 0, time < duration - 5 else { return nil }
        return time
    }

    /// After starting a disc's own menu, offers to continue the title last watched on the disc.
    func offerContinueLastDiscTitle(for url: URL) {
        let history = PhonePlaybackHistory.shared
        guard let title = history.lastDiscTitle(for: url),
              let time = history.savedPosition(for: url, playlist: title) else { return }
        discMenu.offerContinue(title: title, at: time)
    }

    /// Clears saved positions and disc titles; recent files are separate.
    func clearPlaybackPositions() {
        PhonePlaybackHistory.shared.clearResumePositions()
    }
}
