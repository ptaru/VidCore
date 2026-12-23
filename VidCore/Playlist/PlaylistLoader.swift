import Foundation
import MediaCore
import VidCoreEngine
import UniformTypeIdentifiers

/// Turns opened files/folders/playlists into entries and reads/writes M3U8; pure, safe off main actor.
enum PlaylistLoader {
    struct Expanded: Sendable {
        var entries: [PlaylistEntry] = []
        /// Name from playlist file or opened folder.
        var name: String?
        /// Saved playlist entries came from, if exactly one opened.
        var playlistFile: URL?
        /// Security-scoped bookmark URLs kept open while list plays.
        var scopedURLs: [URL] = []
    }

    /// Extensions played without a system type conforming to `public.movie`.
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

    /// Blu-ray/AVCHD/DVD structure, played as one item.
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

    static func isFileList(_ url: URL) -> Bool {
        guard isPlaylistFile(url) else { return false }
        guard url.pathExtension.lowercased() == "m3u8", let data = try? Data(contentsOf: url) else { return true }
        return !PlaylistDocument.isHLS(data)
    }

    /// Expands opened URLs preserving order (Finder order for selection); off main actor since it reads disk.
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

    /// Playable files under `folder` in natural order; disc folders count once.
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

    /// Following same-kind files in folder order, skipping samples; nil if folder unreadable.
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

    /// Reads playlist file, resolving VidCore bookmarks relative to it.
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

    /// Writes M3U8 with per-item document bookmark so Finder can reopen items; other players ignore bookmarks.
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

/// Prepares next item while current ends: header + resume frame via lightweight thumbnail decoder, then
/// closes it. Warms disk/hardware caches and finds unreadable files early; no second player path.
enum PlaylistPreparation {
    @concurrent static func prepare(_ url: URL, at time: Double) async -> Bool {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return false }
        guard PlaylistLoader.kind(of: url) == .video else { return true }
        await TimelineThumbnails.withThumbnailDecoder(url: url, streamIndex: -1, titleID: nil) { decoder, _ in
            _ = await TimelineThumbnails.thumbnailFrame(decoder, at: time, accurate: time > 0)
        }
        return true
    }
}
