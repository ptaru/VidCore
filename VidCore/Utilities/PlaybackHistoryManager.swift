import Foundation

@MainActor
final class PlaybackHistoryManager {
    static let shared = PlaybackHistoryManager()

    private static let resumePositionsKey = "resumePositions"
    private static let maxResumeCount = 200
    private static let lastDiscTitlesKey = "lastDiscTitles"

    private let defaults = UserDefaults.standard
    private init() {}

    func clearResumePositions() {
        defaults.removeObject(forKey: Self.resumePositionsKey)
        defaults.removeObject(forKey: Self.lastDiscTitlesKey)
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
        return positions?[path]
    }
    private func resumeKey(for url: URL, playlist: String?) -> String {
        let path = url.standardizedFileURL.path
        guard let playlist else { return path }
        // A NUL separates the two components and cannot occur in a file path.
        return Data((path + "\0" + playlist).utf8).base64EncodedString()
    }
}
