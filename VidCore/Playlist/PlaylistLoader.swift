import Foundation
import MediaCore
import VidCoreEngine
import UniformTypeIdentifiers

/// Turns what the user opened (files, folders, playlist files) into playlist entries, and reads
/// and writes M3U8 playlists. Pure functions on value types; safe to call off the main actor.
enum PlaylistLoader {
    struct Expanded: Sendable {
        var entries: [PlaylistEntry] = []
        /// Name from a playlist file or the folder opened.
        var name: String?
        /// Saved playlist the entries came from, when exactly one was opened.
        var playlistFile: URL?
        /// Security-scoped URLs resolved from bookmarks, to keep open while the list plays.
        var scopedURLs: [URL] = []
    }

    /// File extensions VidCore plays that have no system type conforming to `public.movie`.
    static let extraVideoExtensions: Set<String> = [
        "mkv", "mk3d", "webm", "avi", "flv", "wmv", "ts", "m2ts", "mts", "m2t", "ogv", "vob", "divx", "mod",
        "evo", "mxf", "iso", "img",
    ]
    static let extraAudioExtensions: Set<String> = ["mka", "ogg", "oga", "opus", "weba", "dts", "thd", "truehd", "mlp", "flac"]

    enum Kind { case video, audio }

    static func kind(of url: URL) -> Kind? {
        let ext = url.pathExtension.lowercased()
        if extraVideoExtensions.contains(ext) { return .video }
        if extraAudioExtensions.contains(ext) { return .audio }
        guard let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .playlist) || type.conforms(to: .text) { return nil }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .movie) || type.conforms(to: .audiovisualContent) || type.conforms(to: .diskImage) {
            return .video
        }
        return nil
    }

    static func isPlaylistFile(_ url: URL) -> Bool {
        PlaylistDocument.Format(pathExtension: url.pathExtension) != nil
    }

    /// Whether a folder is a Blu-ray, AVCHD or DVD structure, which plays as one item.
    static func isDiscFolder(_ url: URL) -> Bool {
        let discNames: Set<String> = ["BDMV", "VIDEO_TS", "AVCHD"]
        if discNames.contains(url.lastPathComponent.uppercased()) { return true }
        let children = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return children.contains { discNames.contains($0.uppercased()) }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]))
            .map { ($0.isDirectory ?? false) && !($0.isPackage ?? false) } ?? false
    }

    /// Whether an `.m3u8` is a list of files rather than an HLS stream.
    static func isFileList(_ url: URL) -> Bool {
        guard isPlaylistFile(url) else { return false }
        guard url.pathExtension.lowercased() == "m3u8", let data = try? Data(contentsOf: url) else { return true }
        return !PlaylistDocument.isHLS(data)
    }

    /// Expands the URLs opened together, keeping their order (Finder's order for a selection).
    /// `expand` off the main actor: it reads folders and playlist files.
    @concurrent static func expanding(_ urls: [URL]) async -> Expanded { expand(urls) }

    /// `siblings` off the main actor: it lists the folder.
    @concurrent static func siblingsOff(_ url: URL) async -> [URL]? { siblings(of: url) }

    static func expand(_ urls: [URL]) -> Expanded {
        var result = Expanded()
        for url in urls {
            if isFileList(url) {
                let document = read(url, scopedURLs: &result.scopedURLs)
                result.entries += document.entries
                result.name = result.name ?? document.name ?? url.deletingPathExtension().lastPathComponent
                result.playlistFile = urls.count == 1 ? url : nil
            } else if isDirectory(url), !isDiscFolder(url) {
                result.entries += scan(folder: url).map { PlaylistEntry(location: $0) }
                if urls.count == 1 { result.name = url.lastPathComponent }
            } else {
                result.entries.append(PlaylistEntry(location: url))
            }
        }
        return result
    }

    /// Playable files under `folder`, in natural order; disc folders count as one item.
    static func scan(folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var found: [URL] = []
        while let url = enumerator.nextObject() as? URL {
            if isDirectory(url) {
                if isDiscFolder(url) {
                    found.append(url)
                    enumerator.skipDescendants()
                }
            } else if kind(of: url) != nil {
                found.append(url)
            }
        }
        return PlaylistOrder.natural(found)
    }

    /// The files after `file` in its folder of the same kind (video or audio), skipping samples;
    /// nil when the folder cannot be read.
    static func siblings(of file: URL) -> [URL]? {
        let folder = file.deletingLastPathComponent()
        guard let kind = kind(of: file),
              let names = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        else { return isDirectory(file) ? [] : nil }
        let candidates = names.filter { url in
            guard self.kind(of: url) == kind else { return false }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            return url.standardizedFileURL == file.standardizedFileURL
                || !PlaylistOrder.isLikelySample(fileName: url.lastPathComponent, size: size)
        }
        let sorted = PlaylistOrder.natural(candidates)
        guard let index = sorted.firstIndex(where: { $0.standardizedFileURL == file.standardizedFileURL }) else {
            return []
        }
        return Array(sorted[(index + 1)...])
    }

    // MARK: - Playlist files

    /// Reads a playlist file, resolving VidCore's bookmarks relative to it.
    static func read(_ url: URL, scopedURLs: inout [URL]) -> PlaylistDocument {
        guard let format = PlaylistDocument.Format(pathExtension: url.pathExtension),
              let data = try? Data(contentsOf: url) else { return PlaylistDocument(entries: []) }
        var document = PlaylistDocument.parse(data, format: format, fileURL: url)
        for index in document.entries.indices {
            guard let bookmark = document.entries[index].bookmark else { continue }
            var stale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: bookmark, options: resolveOptions,
                relativeTo: url, bookmarkDataIsStale: &stale)
            else { continue }
            document.entries[index].location = resolved
            scopedURLs.append(resolved)
        }
        return document
    }

    #if os(macOS)
    private static let resolveOptions: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
    private static let createOptions: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
    #else
    // iOS bookmarks carry the security scope without asking for it.
    private static let resolveOptions: URL.BookmarkResolutionOptions = [.withoutUI]
    private static let createOptions: URL.BookmarkCreationOptions = []
    #endif

    /// Writes an M3U8 with a document-scoped bookmark per item, so VidCore can reopen the items
    /// when the list is opened from Finder. Other players ignore the bookmark lines.
    static func write(_ document: PlaylistDocument, to url: URL) throws {
        // The bookmarks are relative to the file, so it must exist first.
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url)
        }
        var bookmarked = document
        for index in bookmarked.entries.indices {
            bookmarked.entries[index].bookmark = try? bookmarked.entries[index].location.bookmarkData(
                options: createOptions, includingResourceValuesForKeys: nil, relativeTo: url)
        }
        try Data(bookmarked.m3u8(fileURL: url).utf8).write(to: url)
    }
}

/// Gets the next item ready while the current one ends: reads its header and decodes the picture
/// it will start on (its resume position) with the lightweight thumbnail decoder, then closes it.
/// This warms the disk cache and the hardware decoder so the switch is quick from slow disks,
/// and finds an unreadable file before its turn. No second player or presentation path.
enum PlaylistPreparation {
    /// Returns false when the file cannot be read at all.
    @concurrent static func prepare(_ url: URL, at time: Double) async -> Bool {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return false }
        guard PlaylistLoader.kind(of: url) == .video else { return true }
        await TimelineThumbnails.withThumbnailDecoder(url: url, streamIndex: -1, titleID: nil) { decoder, _ in
            _ = await TimelineThumbnails.thumbnailFrame(decoder, at: time, accurate: time > 0)
        }
        return true
    }
}
