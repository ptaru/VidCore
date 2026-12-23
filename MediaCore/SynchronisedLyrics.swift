import CryptoKit
import Foundation

/// Only embedded music tags may form a lookup. Never substitute a filename or a source URL.
public struct LyricsTrack: Equatable, Sendable {
    let title: String
    let artist: String
    /// Artist tag split into names, for searching/ranking.
    let artists: [String]
    let album: String?
    /// Everyone credited by artist/album artist tags, for matching.
    private let credits: Set<String>
    let duration: Double
    /// Writing system implied by genre/language tags (e.g. Telugu, Hangul).
    let script: LyricsScript?

    public init?(tags: [String: String], duration: Double) {
        func tag(_ key: String) -> String? {
            guard let value = tags[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
        guard let rawTitle = tag("TITLE"), let artist = tag("ARTIST") ?? tag("ALBUM_ARTIST"),
              (1...3600).contains(duration) else { return nil }
        let artists = Self.splitArtists(artist)
        title = Self.cleanTitle(rawTitle, artists: artists, provenance: Self.provenance(in: tags))
        self.artist = artist
        self.artists = artists
        script = LyricsScript(tags: tags)
        album = tag("ALBUM")
        credits = Self.credits(in: artist).union(tag("ALBUM_ARTIST").map(Self.credits) ?? [])
        self.duration = duration
    }

    public var lookupURL: URL? {
        var url = URLComponents(string: "https://lrclib.net/api/get")
        var items = [URLQueryItem(name: "track_name", value: title),
                     URLQueryItem(name: "artist_name", value: artist),
                     URLQueryItem(name: "duration", value: String(Int(duration.rounded())))]
        if let album { items.append(URLQueryItem(name: "album_name", value: album)) }
        url?.queryItems = items
        // LRCLIB decodes form-style queries, where a literal plus means a space.
        let query = url?.percentEncodedQuery
        url?.percentEncodedQuery = query?.replacingOccurrences(of: "+", with: "%2B")
        return url?.url
    }

    private struct Record: Codable {
        let trackName: String
        let artistName: String
        let albumName: String?
        let duration: Double?
        let instrumental: Bool
        let syncedLyrics: String?
    }

    // Key the exact request identity (no tags in filenames); revalidate records on load.
    private func cacheFile(in directory: URL) -> URL? {
        guard let url = lookupURL else { return nil }
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key).appendingPathExtension("lzfse")
    }

    public func cachedLyrics(in directory: URL) -> SynchronisedLyrics? {
        guard let file = cacheFile(in: directory),
              let data = try? NSData(contentsOf: file, options: []),
              let json = try? data.decompressed(using: .lzfse) else { return nil }
        return lyrics(from: json as Data)
    }

    public func lyrics(from data: Data, cachingIn directory: URL? = nil) -> SynchronisedLyrics? {
        guard let record = try? JSONDecoder().decode(Record.self, from: data),
              let lyrics = lyrics(matching: record) else { return nil }
        if let directory { cache(record, in: directory) }
        return lyrics
    }

    /// The best search result safe to show without asking. Lyrics in the expected script come first.
    public func bestMatch(from responses: [Data], cachingIn directory: URL? = nil) -> LyricsMatch? {
        let matches = responses
            .flatMap { (try? JSONDecoder().decode([Record].self, from: $0)) ?? [] }
            .compactMap { record -> (record: Record, lyrics: SynchronisedLyrics, expected: Bool)? in
                guard let lyrics = lyrics(matching: record) else { return nil }
                guard let script else { return (record, lyrics, true) }
                let expected = script.isUsed(in: lyrics)
                // Dubbed-film songs share titles/credits/lengths; other-language script is another recording
                // (Latin may be romanised).
                guard expected || LyricsScript.latin.isUsed(in: lyrics) else { return nil }
                return (record, lyrics, expected)
            }
        func gap(_ record: Record) -> Double { abs((record.duration ?? .infinity) - duration) }
        guard let best = matches.min(by: {
            ($0.expected ? 0 : 1, gap($0.record)) < ($1.expected ? 0 : 1, gap($1.record))
        }) else { return nil }
        if let directory { cache(best.record, in: directory) }
        return LyricsMatch(lyrics: best.lyrics, isExpectedScript: best.expected)
    }

    /// Title, length and (credited artist or album) must agree; credits alone are unreliable (spellings, composers).
    private func lyrics(matching record: Record) -> SynchronisedLyrics? {
        guard !record.instrumental, let lrc = record.syncedLyrics,
              let length = record.duration,
              Self.comparable(title) == Self.comparable(Self.cleanTitle(record.trackName, artists: [], provenance: [])),
              case let gap = abs(duration - length), gap < 3 else { return nil }
        let credited = artist.caseInsensitiveCompare(record.artistName) == .orderedSame
            || !credits.isDisjoint(with: Self.credits(in: record.artistName))
        let sameAlbum = album.map(Self.comparable).map { !$0.isEmpty && $0 == record.albumName.map(Self.comparable) } ?? false
        // Releases differ by a little silence; same album allows slightly more gap.
        guard credited || (sameAlbum && gap <= 2) else { return nil }
        return SynchronisedLyrics(lrc: lrc)
    }

    private func cache(_ record: Record, in directory: URL) {
        guard let file = cacheFile(in: directory) else { return }
        // Retain only the fields used above, excluding plain lyrics and other response data.
        do {
            let json = try JSONEncoder().encode(record)
            let compressed = try (json as NSData).compressed(using: .lzfse) as Data
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try compressed.write(to: file, options: .atomic)
        } catch {
            // A cache failure must not hide a successful lookup.
        }
    }

    /// Identifying names, excluding placeholders shared by unrelated songs.
    private static func credits(in artist: String) -> Set<String> {
        Set(splitArtists(artist).map(comparable))
            .subtracting(["", "chorus", "various", "variousartists", "unknown", "unknownartist", "others", "va"])
    }

    /// Letters/digits only ("M. M. Keeravani" == "MM Keeravani"); drops bracketed years/soundtrack/film
    /// labels, keeps "(Live)".
    static func comparable(_ text: String) -> String {
        let label = #"\s*[\(\[](?:\d{4}|from\b[^\)\]]*|[^\)\]]*\bsoundtrack\b[^\)\]]*|ost)[\)\]]"#
        let plain = folded(text).replacingOccurrences(of: label, with: "", options: .regularExpression)
        let result = String(plain.unicodeScalars.filter { $0.properties.isAlphabetic || $0.properties.numericType != nil })
        return result.isEmpty ? plain : result
    }
}

/// Search result close enough to show without the user choosing it.
public struct LyricsMatch: Sendable {
    public let lyrics: SynchronisedLyrics
    /// False when a later, broader search might still find the song's own script.
    public let isExpectedScript: Bool
}

public struct SynchronisedLyrics: Sendable {
    public struct Word: Equatable, Sendable {
        public let time: Double
        public let end: Double?
        public let text: String

        public init(time: Double, end: Double?, text: String) {
            self.time = time
            self.end = end
            self.text = text
        }
    }

    public struct Line: Equatable, Sendable {
        public let time: Double
        public let end: Double?
        public let text: String
        public let words: [Word]

        public init(time: Double, end: Double? = nil, text: String, words: [Word] = []) {
            self.time = time
            self.end = end
            self.text = text
            self.words = words
        }
    }
    public let lines: [Line]
    private let latestEnds: [Double]

    public init(lines: [Line]) {
        self.lines = lines.sorted { $0.time < $1.time }
        var latest = -Double.infinity
        latestEnds = self.lines.map { line in
            latest = max(latest, line.end ?? line.time)
            return latest
        }
    }

    public init?(lrc: String) {
        var offset = 0.0
        var timed: [Line] = []
        for raw in lrc.split(whereSeparator: \.isNewline) {
            var tail = raw[...]
            var times: [Double] = []
            while tail.first == "[", let end = tail.firstIndex(of: "]") {
                let tag = tail[tail.index(after: tail.startIndex)..<end]
                if tag.lowercased().hasPrefix("offset:"), let milliseconds = Int(tag.dropFirst(7)) {
                    offset = Double(milliseconds) / 1000
                    break
                }
                let parts = tag.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2, let minutes = Int(parts[0]), (0...60).contains(minutes),
                      let seconds = Double(parts[1]), (0..<60).contains(seconds) else { break }
                times.append(Double(minutes * 60) + seconds)
                tail = tail[tail.index(after: end)...]
            }
            guard !times.isEmpty else { continue }
            let text = tail.trimmingCharacters(in: .whitespaces)
            guard times.count + timed.count <= 4096, text.count <= 2048 else { return nil }
            for time in times { timed.append(Line(time: time, text: text)) }
        }
        guard timed.contains(where: { !$0.text.isEmpty }) else { return nil }
        // A positive LRC offset brings the words forward. Empty timestamps end a sung line.
        self.init(lines: timed.map { Line(time: max(0, $0.time - offset), text: $0.text) })
    }

    // An explicit end can extend past the next line, including a backing vocal.
    public func activeLines(at time: Double) -> Set<Int> {
        guard let last = activeIndex(at: time) else { return [] }
        var result: Set<Int> = []
        for i in (0...last).reversed() {
            if lines[i].time != lines[last].time && latestEnds[i] <= time { break }
            if let end = lines[i].end {
                if time < end { result.insert(i) }
            } else if lines[i].time == lines[last].time {
                result.insert(i)
            }
        }
        return result
    }

    public func activeIndex(at time: Double) -> Int? {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }
}

/// One synchronised LRCLIB search result the user can choose instead of the exact match.
public struct LyricsCandidate: Identifiable, Sendable {
    public let id: Int
    public let title: String
    public let artist: String
    public let album: String?
    public let duration: Double
    public let lyrics: SynchronisedLyrics

    /// Search for exactly what someone typed; nil if blank.
    public static func searchURL(for text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : searchURL([("q", text)])
    }

    /// Typed-search results closest length first; no title/credits/language filtering since words are the user's.
    public static func results(from data: Data, closestTo duration: Double, limit: Int = 20) -> [LyricsCandidate] {
        func gap(_ record: SearchRecord) -> Double { abs((record.duration ?? .infinity) - duration) }
        return candidates(in: records(in: [data]).sorted { gap($0) < gap($1) }, limit: limit)
    }

    fileprivate static func searchURL(_ pairs: [(String, String)]) -> URL? {
        var url = URLComponents(string: "https://lrclib.net/api/search")
        url?.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
        let query = url?.percentEncodedQuery
        url?.percentEncodedQuery = query?.replacingOccurrences(of: "+", with: "%2B")
        return url?.url
    }

    fileprivate struct SearchRecord: Decodable {
        let id: Int
        let trackName: String
        let artistName: String
        let albumName: String?
        let duration: Double?
        let instrumental: Bool
        let syncedLyrics: String?
    }

    /// Synchronised records, each once.
    fileprivate static func records(in responses: [Data]) -> [SearchRecord] {
        var ids = Set<Int>()
        return responses
            .flatMap { (try? JSONDecoder().decode([SearchRecord].self, from: $0)) ?? [] }
            .filter { !$0.instrumental && $0.syncedLyrics != nil && ids.insert($0.id).inserted }
    }

    /// Keeps order given, deduping identical lyrics.
    fileprivate static func candidates(in records: [SearchRecord], limit: Int) -> [LyricsCandidate] {
        var seen = Set<String>()
        var results: [LyricsCandidate] = []
        for record in records where results.count < limit {
            guard let lrc = record.syncedLyrics, seen.insert(lrc).inserted,
                  let lyrics = SynchronisedLyrics(lrc: lrc) else { continue }
            let album = record.albumName?.trimmingCharacters(in: .whitespacesAndNewlines)
            results.append(LyricsCandidate(id: record.id, title: record.trackName, artist: record.artistName,
                                           album: album?.isEmpty == false ? album : nil,
                                           duration: record.duration ?? 0, lyrics: lyrics))
        }
        return results
    }
}

extension LyricsTrack {
    /// Cleaned title, starting point for typed search.
    public var searchText: String { title }

    /// Looser searches, most specific first: full artist tag, each artist, then title alone (catches credit spelling).
    public var searchURLs: [URL] {
        var queries = [[("track_name", title), ("artist_name", artist)]]
        // At most four requests: different artists credit each other differently on LRCLIB.
        if artists.count > 1 { queries += artists.prefix(2).map { [("track_name", title), ("artist_name", $0)] } }
        queries.append([("q", title)])
        return queries.compactMap(LyricsCandidate.searchURL)
    }

    /// Synchronised results from search responses, deduped; close durations first, then matching artist.
    public func candidates(from responses: [Data], limit: Int = 6) -> [LyricsCandidate] {
        let names = artists.map { Self.folded($0) }
        // The same song is often listed in several languages with identical credits and length.
        func rank(_ record: LyricsCandidate.SearchRecord) -> (Int, Int, Int, Double) {
            let gap = abs((record.duration ?? .infinity) - duration)
            let credited = names.contains { Self.folded(record.artistName).contains($0) }
            let written = script.map { $0.isUsed(in: record.syncedLyrics ?? "") } ?? true
            return (gap <= 10 ? 0 : 1, written ? 0 : 1, credited ? 0 : 1, gap)
        }
        let ranked = LyricsCandidate.records(in: responses).sorted { rank($0) < rank($1) }
        return LyricsCandidate.candidates(in: ranked, limit: limit)
    }

    public func candidates(from data: Data, limit: Int = 6) -> [LyricsCandidate] {
        candidates(from: [data], limit: limit)
    }

    /// Skip broader searches only once a close result matches expected script; without a known language always search.
    public func isSatisfied(by candidates: [LyricsCandidate]) -> Bool {
        guard let script else { return false }
        return candidates.contains { abs($0.duration - duration) <= 10 && script.isUsed(in: $0.lyrics) }
    }

}

// MARK: - Tag cleanup

extension LyricsTrack {
    /// Downloaded files often credit several artists in one tag.
    static func splitArtists(_ artist: String) -> [String] {
        let separators = [",", ";", "/", "&", " feat. ", " feat ", " ft. ", " ft ", " featuring "]
        var parts = [artist]
        for separator in separators {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        let names = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return names.isEmpty ? [artist] : names
    }

    /// Tags that name where a file came from rather than what it is.
    static func provenance(in tags: [String: String]) -> [String] {
        let keys = ["comment", "publisher", "copyright", "encoded_by", "encodedby", "encoder", "url", "www"]
        return tags.compactMap { key, value in
            let key = key.lowercased()
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return keys.contains(where: key.hasPrefix) && value.count >= 4 ? value : nil
        }
    }

    /// Strips download/upload clutter from titles, keeping original if nothing plausible; drops whole segments only.
    static func cleanTitle(_ title: String, artists: [String], provenance: [String]) -> String {
        let junk = ["official", "music", "lyric", "lyrics", "audio", "video", "visualiser", "visualizer", "hd", "hq",
                    "4k", "kbps", "mp3", "download", "full song", "free"]
        let names = artists.map(folded)
        let sources = provenance.map(folded)
        func isJunk(_ segment: String) -> Bool {
            let text = folded(segment)
            if text.isEmpty || containsDomain(segment) { return true }
            if sources.contains(where: { text.contains($0) || $0.contains(text) }) { return true }
            if names.contains(text) { return true }
            let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            return !words.isEmpty && words.allSatisfy { word in
                junk.contains(word) || word.hasSuffix("kbps") || Int(word) != nil
            }
        }
        var text = title
        // Bracketed notes go when they are clutter: (Official Video), [320kbps], {site.com}.
        let brackets = try? NSRegularExpression(pattern: #"\s*[\(\[\{]([^\)\]\}]*)[\)\]\}]"#)
        for match in brackets?.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() ?? [] {
            guard let whole = Range(match.range, in: text), let inner = Range(match.range(at: 1), in: text) else { continue }
            if isJunk(String(text[inner])) { text.removeSubrange(whole) }
        }
        let separators = try? NSRegularExpression(pattern: #"\s*(?:::|\||~|•|\s[-–—]\s)\s*"#)
        let range = NSRange(text.startIndex..., in: text)
        let marked = separators?.stringByReplacingMatches(in: text, range: range, withTemplate: "\u{1F}") ?? text
        let kept = marked.split(separator: "\u{1F}").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !isJunk($0) }
        let cleaned = kept.joined(separator: " - ").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? title : cleaned
    }

    static func containsDomain(_ text: String) -> Bool {
        let pattern = #"(?i)\b(?:www\.)?[a-z0-9-]+\.(?:com|net|org|info|biz|in|co|io|me|cc|tv|fm|to|ws|pk|xyz|site|online|live|top|club|pw|mobi|ru|uk)\b"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Writing system named by genre/language tags; LRCLIB has no language field, but scripts are recognisable.
public struct LyricsScript: Equatable, Sendable {
    let ranges: [ClosedRange<UInt32>]
    static let latin = LyricsScript(ranges: [0x0041...0x024F, 0x1E00...0x1EFF])

    private init(ranges: [ClosedRange<UInt32>]) { self.ranges = ranges }

    private static let table: [(names: [String], ranges: [ClosedRange<UInt32>])] = [
        (["telugu", "tel", "tollywood"], [0x0C00...0x0C7F]),
        (["tamil", "tam", "kollywood"], [0x0B80...0x0BFF]),
        (["kannada", "kan", "sandalwood"], [0x0C80...0x0CFF]),
        (["malayalam", "mal", "mollywood"], [0x0D00...0x0D7F]),
        (["hindi", "hin", "marathi", "mar", "nepali", "nep", "bhojpuri", "sanskrit"], [0x0900...0x097F]),
        (["bengali", "bangla", "ben", "assamese"], [0x0980...0x09FF]),
        (["punjabi", "pan"], [0x0A00...0x0A7F]),
        (["gujarati", "guj"], [0x0A80...0x0AFF]),
        (["odia", "oriya", "ori"], [0x0B00...0x0B7F]),
        (["sinhala", "sinhalese", "sin"], [0x0D80...0x0DFF]),
        (["thai", "tha"], [0x0E00...0x0E7F]),
        (["korean", "kor", "k-pop", "kpop"], [0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F]),
        (["japanese", "jpn", "j-pop", "jpop"], [0x3040...0x30FF]),
        (["chinese", "chi", "zho", "mandarin", "cantonese", "c-pop", "cpop", "mandopop", "cantopop"], [0x4E00...0x9FFF]),
        (["russian", "rus", "ukrainian", "ukr", "bulgarian", "bul", "serbian"], [0x0400...0x04FF]),
        (["greek", "gre", "ell"], [0x0370...0x03FF]),
        (["arabic", "ara", "urdu", "urd", "persian", "farsi", "per", "fas"], [0x0600...0x06FF]),
        (["hebrew", "heb"], [0x0590...0x05FF]),
    ]

    init?(tags: [String: String]) {
        let values = tags.compactMap { key, value -> String? in
            let key = key.lowercased()
            return key == "genre" || key.hasPrefix("language") || key == "tlan" ? value : nil
        }
        for value in values {
            let words = Set(value.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "-" }).map(String.init))
            if let match = Self.table.first(where: { !words.isDisjoint(with: $0.names) }) {
                ranges = match.ranges
                return
            }
        }
        return nil
    }

    /// At least a third of letters in this script (Latin interjections are common).
    func isUsed(in text: String) -> Bool {
        var letters = 0, matching = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            letters += 1
            if ranges.contains(where: { $0.contains(scalar.value) }) { matching += 1 }
        }
        return letters > 0 && matching * 3 >= letters
    }

    func isUsed(in lyrics: SynchronisedLyrics) -> Bool {
        isUsed(in: lyrics.lines.map(\.text).joined(separator: " "))
    }
}
