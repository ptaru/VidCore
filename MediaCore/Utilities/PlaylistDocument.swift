import Foundation

public struct PlaylistEntry: Sendable, Equatable {
    /// A local file URL; entries that are not local files are dropped when reading.
    public var location: URL
    public var title: String?
    public var duration: Double?
    /// Document-scoped bookmark VidCore stores in `#VIDCORE-BOOKMARK` lines.
    public var bookmark: Data?

    public init(location: URL, title: String? = nil, duration: Double? = nil, bookmark: Data? = nil) {
        self.location = location
        self.title = title
        self.duration = duration
        self.bookmark = bookmark
    }
}

/// Playlist files: extended M3U/M3U8 (read/write), PLS, XSPF and CUE (read). Only local files are
/// kept; paths resolve against the playlist's folder, accepting Windows separators.
public struct PlaylistDocument: Sendable, Equatable {
    public enum Format: Sendable, CaseIterable {
        case m3u, pls, xspf, cue

        public init?(pathExtension: String) {
            switch pathExtension.lowercased() {
            case "m3u", "m3u8": self = .m3u
            case "pls": self = .pls
            case "xspf": self = .xspf
            case "cue": self = .cue
            default: return nil
            }
        }
    }

    public static let bookmarkTag = "#VIDCORE-BOOKMARK:"

    public var name: String?
    public var entries: [PlaylistEntry]

    public init(name: String? = nil, entries: [PlaylistEntry]) {
        self.name = name
        self.entries = entries
    }

    // MARK: - Reading

    /// Parses `data`; `fileURL` is the base for relative paths.
    public static func parse(_ data: Data, format: Format, fileURL: URL) -> PlaylistDocument {
        let base = fileURL.deletingLastPathComponent()
        switch format {
        case .xspf: return parseXSPF(data, base: base)
        case .m3u: return parseM3U(text(from: data), base: base)
        case .pls: return parsePLS(text(from: data), base: base)
        case .cue: return parseCUE(text(from: data), base: base)
        }
    }

    /// Whether `.m3u8` data is an HLS stream rather than a file list.
    public static func isHLS(_ data: Data) -> Bool {
        let text = text(from: data)
        return text.contains("#EXT-X-TARGETDURATION") || text.contains("#EXT-X-STREAM-INF")
            || text.contains("#EXT-X-MEDIA-SEQUENCE")
    }

    static func text(from data: Data) -> String {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        if let string = String(data: bytes, encoding: .utf8) { return string }
        // Old M3U files are often Latin-1 or Windows-1252.
        return String(data: bytes, encoding: .windowsCP1252) ?? String(decoding: bytes, as: UTF8.self)
    }

    private static func lines(_ text: String) -> [String] {
        text.split(omittingEmptySubsequences: true) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func parseM3U(_ text: String, base: URL) -> PlaylistDocument {
        var document = PlaylistDocument(entries: [])
        var title: String?
        var duration: Double?
        var bookmark: Data?
        for line in lines(text) {
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXTINF:") {
                    let info = line.dropFirst("#EXTINF:".count)
                    let comma = info.firstIndex(of: ",")
                    let seconds = Double(info[..<(comma ?? info.endIndex)].split(separator: " ").first ?? "")
                    duration = usableDuration(seconds)
                    if let comma {
                        let name = info[info.index(after: comma)...].trimmingCharacters(in: .whitespaces)
                        title = name.isEmpty ? nil : name
                    }
                } else if line.hasPrefix("#PLAYLIST:") {
                    let name = line.dropFirst("#PLAYLIST:".count).trimmingCharacters(in: .whitespaces)
                    document.name = name.isEmpty ? nil : name
                } else if line.hasPrefix(bookmarkTag) {
                    bookmark = Data(base64Encoded: String(line.dropFirst(bookmarkTag.count)))
                }
                continue
            }
            if let location = resolve(line, base: base) {
                document.entries.append(PlaylistEntry(location: location, title: title, duration: duration, bookmark: bookmark))
            }
            title = nil
            duration = nil
            bookmark = nil
        }
        return document
    }

    private static func parsePLS(_ text: String, base: URL) -> PlaylistDocument {
        var files: [Int: String] = [:]
        var titles: [Int: String] = [:]
        var lengths: [Int: Double] = [:]
        for line in lines(text) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].lowercased()
            let value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            for (prefix, store) in [("file", 0), ("title", 1), ("length", 2)] where key.hasPrefix(prefix) {
                guard let index = Int(key.dropFirst(prefix.count)) else { continue }
                switch store {
                case 0: files[index] = value
                case 1: titles[index] = value
                default: lengths[index] = usableDuration(Double(value))
                }
            }
        }
        let entries = files.keys.sorted().compactMap { index -> PlaylistEntry? in
            guard let location = resolve(files[index]!, base: base) else { return nil }
            return PlaylistEntry(location: location, title: titles[index], duration: lengths[index])
        }
        return PlaylistDocument(entries: entries)
    }

    private static func parseCUE(_ text: String, base: URL) -> PlaylistDocument {
        var document = PlaylistDocument(entries: [])
        var seen = Set<URL>()
        for line in lines(text) {
            let upper = line.uppercased()
            if upper.hasPrefix("TITLE "), document.name == nil, document.entries.isEmpty {
                document.name = unquote(String(line.dropFirst(6)))
            }
            guard upper.hasPrefix("FILE ") else { continue }
            var rest = String(line.dropFirst(5))
            // Drop the trailing file type (BINARY, WAVE, MP3, MOTION…).
            if let space = rest.lastIndex(of: " "), !rest[space...].contains("\"") {
                rest = String(rest[..<space])
            }
            if let location = resolve(unquote(rest), base: base), seen.insert(location).inserted {
                document.entries.append(PlaylistEntry(location: location))
            }
        }
        return document
    }

    private static func unquote(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") else { return trimmed }
        return String(trimmed.dropFirst().dropLast())
    }

    private static func parseXSPF(_ data: Data, base: URL) -> PlaylistDocument {
        let reader = XSPFReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        let entries = reader.tracks.compactMap { track -> PlaylistEntry? in
            guard let raw = track.location, let location = resolve(raw, base: base) else { return nil }
            return PlaylistEntry(location: location, title: track.title, duration: usableDuration(track.milliseconds.map { $0 / 1000 }))
        }
        return PlaylistDocument(name: reader.title, entries: entries)
    }

    /// Local file URL for a playlist line; nil for remote/unusable entries.
    static func resolve(_ raw: String, base: URL) -> URL? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let scheme = value.range(of: "://"), value[..<scheme.lowerBound].allSatisfy(\.isLetter),
           value.distance(from: value.startIndex, to: scheme.lowerBound) > 1 {
            guard let url = URL(string: value), url.isFileURL else { return nil }
            return url.standardizedFileURL
        }
        // A Windows drive path cannot be found on this Mac.
        if isWindowsDrivePath(value) { return nil }
        let path = usesWindowsSeparators(value, base: base) ? value.replacingOccurrences(of: "\\", with: "/") : value
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        if path.hasPrefix("~/") {
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).standardizedFileURL
        }
        return URL(fileURLWithPath: path, relativeTo: base).absoluteURL.standardizedFileURL
    }

    /// `C:\…` or `C:/…`. Finder shows a `:` in a name as `/`, so "5:1 Concert.mp4" is an ordinary file.
    private static func isWindowsDrivePath(_ path: String) -> Bool {
        let start = Array(path.unicodeScalars.prefix(3))
        return start.count == 3 && start[0].isASCII && start[0].properties.isAlphabetic
            && start[1] == ":" && (start[2] == "\\" || start[2] == "/")
    }

    /// A path with a `/` already is not a Windows one, so its backslashes belong to names, as they do when a file has that name.
    private static func usesWindowsSeparators(_ path: String, base: URL) -> Bool {
        path.contains("\\") && !path.contains("/")
            && !FileManager.default.fileExists(atPath: base.appendingPathComponent(path).path)
    }

    /// A duration worth showing: positive, finite and under about 30 years, so whole-second conversions cannot trap.
    private static func usableDuration(_ seconds: Double?) -> Double? {
        seconds.flatMap { $0 > 0 && $0 < 1e9 ? $0 : nil }
    }

    // MARK: - Writing

    /// Extended M3U8 text, paths relative to `fileURL`'s folder where possible.
    public func m3u8(fileURL: URL) -> String {
        var lines = ["#EXTM3U"]
        if let name, !name.isEmpty { lines.append("#PLAYLIST:\(Self.singleLine(name))") }
        let base = fileURL.deletingLastPathComponent().standardizedFileURL
        for entry in entries {
            let seconds = Self.usableDuration(entry.duration).map { String(Int($0.rounded())) } ?? "-1"
            let title = Self.singleLine(entry.title ?? entry.location.deletingPathExtension().lastPathComponent)
            lines.append("#EXTINF:\(seconds),\(title)")
            if let bookmark = entry.bookmark { lines.append(Self.bookmarkTag + bookmark.base64EncodedString()) }
            let path = Self.relativePath(of: entry.location.standardizedFileURL, from: base)
            // A line starting with "#" reads back as a comment, "~/" as the home folder, and a bare "\" or "C:/" as Windows.
            let isAmbiguous = path.hasPrefix("#") || path.hasPrefix("~") || Self.isWindowsDrivePath(path)
                || (path.contains("\\") && !path.contains("/"))
            lines.append(isAmbiguous ? "./" + path : path)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).joined(separator: " ")
    }

    static func relativePath(of file: URL, from directory: URL) -> String {
        let fileParts = file.pathComponents
        let baseParts = directory.pathComponents
        var common = 0
        while common < min(fileParts.count, baseParts.count), fileParts[common] == baseParts[common] { common += 1 }
        // Only the root in common: an absolute path reads more clearly than a run of "../".
        guard common > 1 else { return file.path }
        let ups = Array(repeating: "..", count: baseParts.count - common)
        return (ups + fileParts[common...]).joined(separator: "/")
    }
}

/// Collects `<title>`/`<track>`; XMLParser calls it synchronously on the parsing thread.
private final class XSPFReader: NSObject, XMLParserDelegate {
    struct Track {
        var location: String?
        var title: String?
        var milliseconds: Double?
    }

    var title: String?
    var tracks: [Track] = []
    private var current: Track?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        if name == "track" { current = Track() }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "track":
            if let current { tracks.append(current) }
            current = nil
        case "location" where current != nil && current?.location == nil:
            current?.location = value.removingPercentEncoding.map { value.hasPrefix("file:") ? value : $0 } ?? value
        case "title":
            if current != nil { current?.title = value.isEmpty ? nil : value } else if title == nil { title = value }
        case "duration" where current != nil:
            current?.milliseconds = Double(value)
        default:
            break
        }
        text = ""
    }
}
