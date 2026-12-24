import Foundation
import MediaCore

@MainActor
final class PlaybackHistoryManager {
    static let shared = PlaybackHistoryManager()

    private static let resumePositionsKey = "resumePositions"
    private static let maxResumeCount = 200
    private static let lastDiscTitlesKey = "lastDiscTitles"
    /// Keys of the two stores above, least recently saved first, so the cap drops the oldest.
    private static let resumeOrderKey = "resumePositionsOrder"
    private static let discTitleOrderKey = "lastDiscTitlesOrder"
    private static let watchedKey = "watchedFiles"
    private static let maxWatchedCount = 1000

    private let defaults = UserDefaults.standard
    private init() {}

    func clearResumePositions() {
        defaults.removeObject(forKey: Self.resumePositionsKey)
        defaults.removeObject(forKey: Self.lastDiscTitlesKey)
        defaults.removeObject(forKey: Self.resumeOrderKey)
        defaults.removeObject(forKey: Self.discTitleOrderKey)
        defaults.removeObject(forKey: Self.watchedKey)
    }

    /// Files watched to end or marked so (for playlist ticks).
    func isWatched(_ url: URL) -> Bool {
        (defaults.stringArray(forKey: Self.watchedKey) ?? []).contains(url.standardizedFileURL.path)
    }

    func setWatched(_ watched: Bool, for url: URL) {
        let path = url.standardizedFileURL.path
        var paths = (defaults.stringArray(forKey: Self.watchedKey) ?? []).filter { $0 != path }
        if watched { paths.append(path) }
        defaults.set(Array(paths.suffix(Self.maxWatchedCount)), forKey: Self.watchedKey)
        if watched, var positions = defaults.dictionary(forKey: Self.resumePositionsKey) as? [String: Double] {
            positions.removeValue(forKey: resumeKey(for: url, title: nil))
            defaults.set(positions, forKey: Self.resumePositionsKey)
        }
    }

    /// Last disc title watched under menu, for continue.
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

        if title == nil, seconds >= duration - 10 { setWatched(true, for: url) }
        if seconds < 5 || seconds >= duration - 10 {
            positions.removeValue(forKey: path)
        } else {
            positions[path] = seconds
            evictOldest(from: &positions, using: path, orderKey: Self.resumeOrderKey)
        }
        defaults.set(positions, forKey: Self.resumePositionsKey)
    }

    /// Nil when Settings starts this kind afresh; pass `kind` once file loaded.
    func savedPosition(for url: URL, title: String? = nil, as kind: PlayerKind? = nil) -> Double? {
        guard ResumePlayback.applies(to: url, as: kind) else { return nil }
        let path = resumeKey(for: url, title: title)
        let positions = defaults.dictionary(forKey: Self.resumePositionsKey) as? [String: Double]
        return positions?[path]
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
