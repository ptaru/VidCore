import AVFoundation
import CryptoKit
import Foundation
import MediaCore
import VidCoreEngine
import Yams

struct LyricsSource: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case file(URL)
        case embedded(Int)
        case online
        /// LRCLIB search result by record id.
        case candidate(Int)
    }

    let id: ID
    let title: String
    let song: SongLyrics

    static func file(_ url: URL, song: SongLyrics) -> Self {
        Self(id: .file(url.standardizedFileURL), title: url.lastPathComponent, song: song)
    }
}

enum SongLyrics: Sendable {
    case timed(SynchronisedLyrics)
    case plain(String)
    case instrumental

    @concurrent static func sources(for audio: URL, tags: [String: String]) async -> [LyricsSource] {
        let files = LyricsSidecar.sources(for: audio)
        guard !Task.isCancelled else { return [] }
        var timed: [LyricsSource] = []
        var plain: [LyricsSource] = []
        // FFmpeg exposes text lyrics as container tags, but not binary SYLT.
        // Only open a second asset for local files, never for a stream URL.
        var textValues: [(String, String)] = []
        if audio.isFileURL {
            let asset = AVURLAsset(url: audio)
            let metadata = (try? await asset.load(.metadata)) ?? []
            for item in metadata where item.identifier == .id3MetadataSynchronizedLyric {
                guard !Task.isCancelled else { return [] }
                guard let data = try? await item.load(.dataValue) else { continue }
                var duration: Double?
                if data.dropFirst(4).first == 1,
                   let track = try? await asset.loadTracks(withMediaType: .audio).first,
                   let format = try? await track.load(.formatDescriptions).first,
                   let info = format.audioStreamBasicDescription, info.mSampleRate > 0 {
                    duration = Double(info.mFramesPerPacket) / info.mSampleRate
                }
                if let lyrics = SynchronisedLyrics(sylt: data, mpegFrameDuration: duration) {
                    timed.append(LyricsSource(id: .embedded(timed.count), title: "Embedded · SYLT", song: .timed(lyrics)))
                }
            }
            for item in metadata where item.identifier == .id3MetadataUnsynchronizedLyric {
                if let value = try? await item.load(.stringValue) { textValues.append(("USLT", value)) }
            }
            if textValues.isEmpty, let lyrics = try? await asset.load(.lyrics) { textValues.append(("Lyrics", lyrics)) }
        }
        let keys = ["LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS", "USLT", "SYLT", "SYNCEDLYRICS"]
        for key in tags.keys.sorted() where keys.contains(key) || key.hasPrefix("LYRICS-") {
            if let value = tags[key] { textValues.append((key, value)) }
        }
        let trim = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\u{feff}\0"))
        // AVFoundation and FFmpeg often expose the same USLT frame under different keys.
        var seen = Set<String>()
        for (key, value) in textValues where value.utf8.count <= 2_000_000 {
            let text = value.trimmingCharacters(in: trim)
            guard !text.isEmpty, seen.insert(text).inserted else { continue }
            let id = LyricsSource.ID.embedded(timed.count + plain.count)
            let title = "Embedded · " + key
            if let synced = SynchronisedLyrics(lrc: text) {
                timed.append(LyricsSource(id: id, title: title, song: .timed(synced)))
            } else {
                plain.append(LyricsSource(id: id, title: title, song: .plain(text)))
            }
        }
        return files + timed + plain
    }
}

/// Per-lyrics delay keyed by digest, following the song across moves without storing titles/paths.
struct LyricsDelayStore {
    private struct Entry: Codable {
        let key: String
        let delay: Double
    }

    private static let defaultsKey = "lyricsDelays"
    private static let limit = 500
    var defaults = UserDefaults.standard

    func delay(for song: SongLyrics) -> Double {
        guard let key = Self.key(for: song) else { return 0 }
        return entries.last { $0.key == key }?.delay ?? 0
    }

    func set(_ delay: Double, for song: SongLyrics) {
        guard let key = Self.key(for: song) else { return }
        var kept = entries.filter { $0.key != key }
        if delay != 0 { kept.append(Entry(key: key, delay: delay)) }
        // The oldest entries go first.
        defaults.set(try? JSONEncoder().encode(Array(kept.suffix(Self.limit))), forKey: Self.defaultsKey)
    }

    private var entries: [Entry] {
        defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    private static func key(for song: SongLyrics) -> String? {
        guard case .timed(let lyrics) = song else { return nil }
        let text = lyrics.lines.map { "\($0.time) \($0.text)" }.joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Reads sidecars independently of tags or LRCLIB permission.
enum LyricsSidecar {
    static func sources(for audio: URL) -> [LyricsSource] {
        guard audio.isFileURL else { return [] }
        let parent = audio.deletingLastPathComponent()
        let directory = BookmarkManager.shared.resolveBookmark(for: parent, logMissing: false) ?? parent
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let stem = audio.deletingPathExtension().lastPathComponent
        // Lyrics formats first, then text subtitles with the exact name, then language-tagged ones (`Song.en.srt`).
        let subtitles = SynchronisedLyrics.subtitleExtensions
        var names = ([".lyricsfile.yaml", ".lrc"] + subtitles.map { "." + $0 }).map { stem + $0 }
        let listing = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        names += listing.filter { name in
            let file = name as NSString
            let tagged = file.deletingPathExtension as NSString
            return subtitles.contains(file.pathExtension.lowercased()) && tagged.deletingPathExtension == stem
                && !tagged.pathExtension.isEmpty && !tagged.pathExtension.contains(" ")
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return names.compactMap { name in
            guard !Task.isCancelled else { return nil }
            let file = directory.appendingPathComponent(name)
            guard let song = try? ExternalSubtitles.withRelatedAccess(to: file, video: audio, read: read) else { return nil }
            return .file(file, song: song)
        }
    }

    @concurrent static func open(_ url: URL) async -> SongLyrics? { read(url) }

    static func read(_ url: URL) -> SongLyrics? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let limit = 2_000_000
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              var text = String(data: data, encoding: .utf8) else { return nil }
        if text.first == "\u{feff}" { text.removeFirst() }
        switch url.pathExtension.lowercased() {
        case "lrc": return SynchronisedLyrics(lrc: text).map(SongLyrics.timed)
        case "yaml", "yml": return try? Lyricsfile.parse(text)
        case let format where SynchronisedLyrics.subtitleExtensions.contains(format):
            return SynchronisedLyrics(subtitles: text, format: format).map(SongLyrics.timed)
        default: return nil
        }
    }
}

/// Lyricsfile 1.0 draft; Yams enforces duplicate-key/single-doc; walks only supported YAML value types.
private enum Lyricsfile {
    enum Invalid: Error { case document }

    static func validate(_ node: Node, depth: Int = 0) throws {
        guard depth <= 12, node.anchor == nil else { throw Invalid.document }
        switch node {
        case .mapping(let mapping) where node.tag == Tag(.map):
            for (key, value) in mapping {
                guard key.tag == Tag(.str), key.anchor == nil else { throw Invalid.document }
                try validate(value, depth: depth + 1)
            }
        case .sequence(let items) where node.tag == Tag(.seq):
            for item in items { try validate(item, depth: depth + 1) }
        case .scalar where [Tag(.str), Tag(.int), Tag(.bool), Tag(.null)].contains(node.tag):
            break
        default: throw Invalid.document
        }
    }

    static func parse(_ text: String) throws -> SongLyrics {
        // YAML 1.2 keeps unquoted lyrics such as "No" and "On" as strings.
        let resolver = try Resolver.default.removing(.timestamp)
            .replacing(.bool, with: "^(?:true|True|TRUE|false|False|FALSE)$")
        guard let root = try Yams.compose(yaml: text, resolver), root.mapping != nil else { throw Invalid.document }
        try validate(root)
        guard try root.stringField("version") == "1.0", let metadata = root["metadata"],
              metadata.mapping != nil else { throw Invalid.document }
        _ = try metadata.stringField("title")
        _ = try metadata.stringField("artist")
        _ = try metadata.milliseconds("duration_ms")
        for key in ["album", "language"] where metadata[key] != nil {
            _ = try metadata.stringField(key)
        }
        // The draft deliberately leaves offset_ms semantics undefined.
        if let offset = metadata["offset_ms"], offset.tag != Tag(.int) { throw Invalid.document }
        let plain = root["plain"] == nil ? "" : try root.stringField("plain")
        let lines = try root.items("lines")
        if let flag = metadata["instrumental"] {
            guard flag.tag == Tag(.bool), let instrumental = flag.bool else { throw Invalid.document }
            if instrumental {
                guard lines.isEmpty, plain.isEmpty else { throw Invalid.document }
                return .instrumental
            }
        }
        guard lines.count <= 4096 else { throw Invalid.document }
        let timed = try lines.map { item -> SynchronisedLyrics.Line in
            let (start, end, text) = try item.segment()
            let words = try item.items("words").map { node -> SynchronisedLyrics.Word in
                let (time, end, text) = try node.segment()
                return .init(time: time, end: end, text: text)
            }
            return .init(time: start, end: end, text: text,
                         words: words.map(\.text).joined() == text ? words : [])
        }
        if timed.contains(where: { !$0.text.isEmpty }) { return .timed(.init(lines: timed)) }
        guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Invalid.document }
        return .plain(plain)
    }
}

private extension Node {
    func stringField(_ key: String) throws -> String {
        guard let node = self[key], node.tag == Tag(.str), let text = node.string else {
            throw Lyricsfile.Invalid.document
        }
        return text
    }

    func items(_ key: String) throws -> [Node] {
        guard let node = self[key] else { return [] }
        guard let items = node.sequence else { throw Lyricsfile.Invalid.document }
        return Array(items)
    }

    func milliseconds(_ key: String) throws -> Double? {
        guard let node = self[key] else { return nil }
        guard node.tag == Tag(.int), let ms = node.int, ms >= 0 else { throw Lyricsfile.Invalid.document }
        return Double(ms) / 1000
    }

    func segment() throws -> (Double, Double?, String) {
        let text = try stringField("text")
        let end = try milliseconds("end_ms")
        guard text.count <= 2048, let start = try milliseconds("start_ms"), (end ?? start) >= start else {
            throw Lyricsfile.Invalid.document
        }
        return (start, end, text)
    }
}
