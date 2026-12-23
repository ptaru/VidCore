import Foundation

/// Timed lyrics from SubRip/WebVTT/ASS/SSA; one cue per line with explicit end, cue lines joined by breaks.
public extension SynchronisedLyrics {
    static let subtitleExtensions = ["srt", "vtt", "ass", "ssa"]

    /// `format` is the file extension; nil when no cue has text.
    init?(subtitles text: String, format: String) {
        let normalised = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines: [Line]?
        switch format.lowercased() {
        case "srt", "vtt": lines = Self.cueLines(normalised)
        case "ass", "ssa": lines = Self.assLines(normalised)
        default: lines = nil
        }
        guard let lines, lines.contains(where: { !$0.text.isEmpty }) else { return nil }
        self.init(lines: lines)
    }

    private static let lineLimit = 4096
    private static let textLimit = 2048

    // MARK: SubRip and WebVTT

    private static func cueLines(_ text: String) -> [Line]? {
        var result: [Line] = []
        for block in text.components(separatedBy: "\n\n") {
            let rows = block.split(separator: "\n", omittingEmptySubsequences: true)
            // The WebVTT header, NOTE, STYLE and REGION blocks have no timing line.
            guard let timing = rows.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = rows[timing].components(separatedBy: "-->")
            guard parts.count == 2, let start = clock(parts[0]),
                  let end = clock(parts[1].split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) ?? "")
            else { continue }
            let body = rows[(timing + 1)...].map { cleanMarkup(String($0)) }.filter { !$0.isEmpty }
            guard !body.isEmpty else { continue }
            let joined = body.joined(separator: "\n")
            guard result.count < lineLimit, joined.count <= textLimit else { return nil }
            result.append(Line(time: start, end: max(start, end), text: joined))
        }
        return result
    }

    /// `hh:mm:ss,mmm`, `hh:mm:ss.mmm` or WebVTT's `mm:ss.mmm`.
    private static func clock(_ raw: String) -> Double? {
        let fields = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(fields.count), let seconds = Double(fields[fields.count - 1]),
              (0..<60).contains(seconds), let minutes = Int(fields[fields.count - 2]), (0..<60).contains(minutes)
        else { return nil }
        let hours = fields.count == 3 ? Int(fields[0]) : 0
        guard let hours, hours >= 0 else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }

    private static func cleanMarkup(_ row: String) -> String {
        var text = row.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        // SubRip files sometimes carry ASS override blocks.
        text = text.replacingOccurrences(of: #"\{\\[^}]*\}"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
        return text.trimmingCharacters(in: .whitespaces)
    }

    // MARK: ASS/SSA

    private struct Dialogue {
        let start: Double
        let end: Double
        let style: String
        let text: String
    }

    private static func assLines(_ text: String) -> [Line]? {
        var inEvents = false
        var format: [String] = []
        var dialogues: [Dialogue] = []
        for raw in text.split(separator: "\n") {
            let row = raw.trimmingCharacters(in: .whitespaces)
            if row.hasPrefix("[") {
                inEvents = row.lowercased() == "[events]"
                continue
            }
            guard inEvents, let colon = row.firstIndex(of: ":") else { continue }
            let key = row[..<colon].lowercased()
            let value = row[row.index(after: colon)...]
            if key == "format" {
                format = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                continue
            }
            guard key == "dialogue", let textField = format.firstIndex(of: "text"), textField == format.count - 1,
                  let startField = format.firstIndex(of: "start"), let endField = format.firstIndex(of: "end")
            else { continue }
            let fields = value.split(separator: ",", maxSplits: format.count - 1, omittingEmptySubsequences: false)
            guard fields.count == format.count, let start = clock(String(fields[startField])),
                  let end = clock(String(fields[endField])) else { continue }
            let style = format.firstIndex(of: "style").map { fields[$0].trimmingCharacters(in: .whitespaces) } ?? ""
            guard dialogues.count < lineLimit else { return nil }
            dialogues.append(Dialogue(start: start, end: max(start, end), style: style, text: String(fields[textField])))
        }
        // Signs and effects usually use their own styles; keep the style that carries most lines.
        let counts = Dictionary(dialogues.map { ($0.style, 1) }, uniquingKeysWith: +)
        guard let lyricStyle = counts.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) })?.key
        else { return [] }
        var result: [Line] = []
        for dialogue in dialogues where dialogue.style == lyricStyle {
            guard let line = assLine(dialogue) else { continue }
            guard line.text.count <= textLimit else { return nil }
            result.append(line)
        }
        return result
    }

    /// Strips override blocks. `\k`, `\K`, `\kf` and `\ko` durations (centiseconds) become word timings.
    private static func assLine(_ dialogue: Dialogue) -> Line? {
        let source = dialogue.text
        if source.range(of: #"\\p[1-9]"#, options: .regularExpression) != nil { return nil } // Vector drawings.
        var segments: [(time: Double, text: String)] = [(dialogue.start, "")]
        var karaoke = false
        var cursor = dialogue.start
        var index = source.startIndex
        while index < source.endIndex {
            let character = source[index]
            if character == "{", let close = source[index...].firstIndex(of: "}") {
                let block = source[source.index(after: index)..<close]
                for tag in block.split(separator: "\\") {
                    let lower = tag.lowercased()
                    let digits: Substring
                    if lower.hasPrefix("kf") || lower.hasPrefix("ko") { digits = tag.dropFirst(2) }
                    else if lower.hasPrefix("k") { digits = tag.dropFirst(1) }
                    else { continue }
                    guard let centiseconds = Double(digits), centiseconds >= 0 else { continue }
                    // A syllable starts at the tag and lasts its duration.
                    if karaoke || !segments[segments.count - 1].text.isEmpty {
                        segments.append((cursor, ""))
                    } else {
                        segments[segments.count - 1].time = cursor
                    }
                    karaoke = true
                    cursor += centiseconds / 100
                }
                index = source.index(after: close)
                continue
            }
            if character == "\\", let next = source.index(index, offsetBy: 1, limitedBy: source.endIndex),
               next < source.endIndex, "Nnh".contains(source[next]) {
                segments[segments.count - 1].text += source[next] == "h" ? " " : "\n"
                index = source.index(after: next)
                continue
            }
            segments[segments.count - 1].text.append(character)
            index = source.index(after: index)
        }
        // Trim only the outer edges, so the words still join to the line text.
        if let first = segments.indices.first {
            segments[first].text = String(segments[first].text.drop { $0.isWhitespace })
        }
        if let last = segments.indices.last {
            let trimmed = segments[last].text
            segments[last].text = String(trimmed.reversed().drop { $0.isWhitespace }.reversed())
        }
        let text = segments.map(\.text).joined()
        guard !text.isEmpty else { return nil }
        var words: [Word] = []
        if karaoke {
            let timed = segments.filter { !$0.text.isEmpty }
            words = timed.enumerated().map { offset, segment in
                let next = offset + 1 < timed.count ? timed[offset + 1].time : dialogue.end
                return Word(time: segment.time, end: min(next, dialogue.end), text: segment.text)
            }
        }
        return Line(time: dialogue.start, end: dialogue.end, text: text, words: words)
    }
}
