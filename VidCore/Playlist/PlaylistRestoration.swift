import AppKit
import Foundation
import VidCoreEngine

/// What a player window saves for macOS window restoration: its playlist, with a security-scoped
/// bookmark per item so the sandboxed app can open the files again after a relaunch. Each file's
/// playback position comes back through playback history, as when it is opened by hand.
struct PlaylistSnapshot: Codable {
    struct Entry: Codable {
        var path: String
        var bookmark: Data?
        var title: String
        var duration: Double?
        var isFromFolder: Bool
    }

    var entries: [Entry]
    var currentIndex: Int
    var name: String?
    var repeatMode: String
    var isShuffled: Bool
    var isSidebarVisible: Bool
    var fileBookmark: Data?

    static let coderKey = "VidCorePlaylist"

    @MainActor
    init(_ playlist: Playlist) {
        entries = playlist.items.map {
            Entry(path: $0.url.path, bookmark: Self.bookmark($0.url), title: $0.title,
                  duration: $0.duration, isFromFolder: $0.isFromFolder)
        }
        currentIndex = playlist.currentIndex ?? 0
        name = playlist.name
        repeatMode = playlist.repeatMode.rawValue
        isShuffled = playlist.isShuffled
        isSidebarVisible = playlist.isSidebarVisible
        fileBookmark = playlist.fileURL.flatMap(Self.bookmark)
    }

    private static func bookmark(_ url: URL) -> Data? {
        try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                              includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Resolves an entry's bookmark (or the bookmark saved when the file was opened); the caller
    /// holds the returned URL's security scope.
    static func resolve(_ bookmark: Data?, path: String) -> URL? {
        if let bookmark {
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                  relativeTo: nil, bookmarkDataIsStale: &isStale) {
                return url
            }
        }
        return BookmarkManager.shared.resolveBookmark(for: URL(fileURLWithPath: path), logMissing: false)
    }
}

extension Playlist {
    /// Fills the list from a restored window; returns the item to play, or nil if none resolved.
    func restore(_ snapshot: PlaylistSnapshot) -> Item? {
        var restored: [Item] = []
        var current: Item?
        for (index, entry) in snapshot.entries.enumerated() {
            let url: URL
            if let resolved = PlaylistSnapshot.resolve(entry.bookmark, path: entry.path) {
                holdAccess(to: resolved)
                url = resolved
            } else {
                url = URL(fileURLWithPath: entry.path)
            }
            var item = Item(url: url, title: entry.title, duration: entry.duration, isFromFolder: entry.isFromFolder)
            item.isMissing = !FileManager.default.isReadableFile(atPath: url.path)
            restored.append(item)
            if index == snapshot.currentIndex { current = item }
        }
        guard !restored.isEmpty else { return nil }
        let start = current.flatMap { $0.isMissing ? nil : $0 } ?? restored.first { !$0.isMissing }
        reset(restored, current: start?.id, name: snapshot.name)
        if let file = PlaylistSnapshot.resolve(snapshot.fileBookmark, path: "") {
            holdAccess(to: file)
            fileURL = file
        }
        restoreModes(repeat: RepeatMode(rawValue: snapshot.repeatMode) ?? .off, shuffled: snapshot.isShuffled)
        isSidebarVisible = snapshot.isSidebarVisible
        return start
    }
}

/// Recreates player windows when macOS restores the app's windows.
final class PlayerWindowRestoration: NSObject, NSWindowRestoration {
    static let identifier = NSUserInterfaceItemIdentifier("VidCorePlayerWindow")

    static func restoreWindow(
        withIdentifier identifier: NSUserInterfaceItemIdentifier, state: NSCoder,
        completionHandler: @escaping (NSWindow?, (any Error)?) -> Void
    ) {
        MainActor.assumeIsolated {
            guard identifier == Self.identifier,
                  let data = state.decodeObject(of: NSData.self, forKey: PlaylistSnapshot.coderKey) as Data?,
                  let snapshot = try? JSONDecoder().decode(PlaylistSnapshot.self, from: data),
                  let window = PlayerWindows.shared.restore(snapshot)
            else {
                completionHandler(nil, nil)
                return
            }
            completionHandler(window, nil)
        }
    }
}
