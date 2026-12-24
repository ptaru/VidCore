import Foundation
import MediaCore
import VidCoreEngine

/// Saved positions and disc titles using Mac `PlaybackHistoryManager` keys: standardised path or base64
/// path+NUL+title, capped at 200.
@MainActor
final class PhonePlaybackHistory {
    static let shared = PhonePlaybackHistory()

    private static let resumePositionsKey = "resumePositions"
    private static let maxResumeCount = 200
    private static let lastDiscTitlesKey = "lastDiscTitles"
    /// Keys of the two stores above, least recently saved first, so the cap drops the oldest.
    private static let resumeOrderKey = "resumePositionsOrder"
    private static let discTitleOrderKey = "lastDiscTitlesOrder"
    private static let legacyResumePrefix = "resume."

    private let defaults = UserDefaults.standard
    private init() {}

    func clearResumePositions() {
        defaults.removeObject(forKey: Self.resumePositionsKey)
        defaults.removeObject(forKey: Self.lastDiscTitlesKey)
        defaults.removeObject(forKey: Self.resumeOrderKey)
        defaults.removeObject(forKey: Self.discTitleOrderKey)
        clearLegacyResumeDefaults()
    }

    /// Removes `resume.<path>` keys from older iOS builds; recent files are separate.
    func clearLegacyResumeDefaults() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.legacyResumePrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    /// Remembers the disc title last watched under the disc's own menu, for continue.
    func saveLastDiscTitle(_ title: String?, for url: URL) {
        var titles = defaults.dictionary(forKey: Self.lastDiscTitlesKey) as? [String: String] ?? [:]
        let key = url.standardizedFileURL.path
        titles[key] = title
        if title != nil { evictOldest(from: &titles, using: key, orderKey: Self.discTitleOrderKey) }
        defaults.set(titles, forKey: Self.lastDiscTitlesKey)
    }

    func lastDiscTitle(for url: URL) -> String? {
        guard ResumePlayback.current().includes(.video) else { return nil }
        let titles = defaults.dictionary(forKey: Self.lastDiscTitlesKey) as? [String: String]
        return titles?[url.standardizedFileURL.path]
    }

    func savePosition(_ seconds: Double, duration: Double, for url: URL, title: String? = nil) {
        guard duration.isFinite, duration > 30, seconds.isFinite else { return }
        let path = resumeKey(for: url, title: title)
        var positions = defaults.dictionary(forKey: Self.resumePositionsKey) as? [String: Double] ?? [:]

        if seconds < 5 || seconds >= duration - 10 {
            positions.removeValue(forKey: path)
        } else {
            positions[path] = seconds
            evictOldest(from: &positions, using: path, orderKey: Self.resumeOrderKey)
        }
        defaults.set(positions, forKey: Self.resumePositionsKey)
    }

    /// Nil when Settings has files of this kind start afresh. Pass `kind` once the file is loaded.
    func savedPosition(for url: URL, title: String? = nil, as kind: PlayerKind? = nil) -> Double? {
        guard ResumePlayback.applies(to: url, as: kind) else { return nil }
        let path = resumeKey(for: url, title: title)
        let positions = defaults.dictionary(forKey: Self.resumePositionsKey) as? [String: Double]
        if let saved = positions?[path] { return saved }
        // Older iOS builds stored plain-file positions under `resume.<path>`.
        guard title == nil else { return nil }
        let legacy = defaults.double(forKey: Self.legacyResumePrefix + url.path)
        return legacy > 0 ? legacy : nil
    }

    private func evictOldest<Value>(from store: inout [String: Value], using key: String, orderKey: String) {
        let (order, evicted) = RecencyList.touch(
            key, order: defaults.stringArray(forKey: orderKey) ?? [], existing: store.keys, limit: Self.maxResumeCount)
        for old in evicted { store.removeValue(forKey: old) }
        defaults.set(order, forKey: orderKey)
    }

    private func resumeKey(for url: URL, title: String?) -> String {
        let path = url.standardizedFileURL.path
        guard let title else { return path }
        // A NUL separates the two components and cannot occur in a file path.
        return Data((path + "\0" + title).utf8).base64EncodedString()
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
                  let title = selectedDiscTitle?.titleName else { return }
            history.savePosition(seconds, duration: duration, for: url, title: title)
            history.saveLastDiscTitle(title, for: url)
            return
        }
        history.savePosition(seconds, duration: duration, for: url, title: selectedDiscTitle?.titleName)
    }

    private func savedPlaybackPosition(for url: URL, title: String? = nil) -> Double? {
        PhonePlaybackHistory.shared.savedPosition(
            for: url, title: title, as: PlayerKind(isAudioOnly: isAudioOnly))
    }

    /// Position to resume from, or nil if none or too near the end; call after load so `duration` is known.
    func resumePlaybackPositionIfAny(for url: URL, title: String? = nil) -> Double? {
        guard let time = savedPlaybackPosition(for: url, title: title),
              time > 0, time < duration - 5 else { return nil }
        return time
    }

    func offerContinueLastDiscTitle(for url: URL) {
        let history = PhonePlaybackHistory.shared
        guard let title = history.lastDiscTitle(for: url),
              let time = history.savedPosition(for: url, title: title) else { return }
        discMenu.offerContinue(title: title, at: time)
    }

    /// Clears saved positions and disc titles; recent files are separate.
    func clearPlaybackPositions() {
        PhonePlaybackHistory.shared.clearResumePositions()
    }
}
