import Foundation

/// Searchable plain text from SubRip, ASS/SSA and WebVTT payloads: markup, positioning and drawing commands removed, one line per cue line.
public enum SubtitlePlainText {
    /// `codec` is the decoder name (`subrip`, `ass`, `ssa`, `webvtt`, `text`).
    public static func lines(from payload: Data, codec: String) -> [String] {
        guard var text = String(data: payload, encoding: .utf8) ?? String(data: payload, encoding: .isoLatin1) else {
            return []
        }
        switch codec.lowercased() {
        case "ass", "ssa":
            // Matroska ASS blocks: ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text.
            let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            guard fields.count == 9 else { return [] }
            text = String(fields[8])
            if text.contains("\\p1") || text.contains("\\p2") || text.contains("\\p4") { return [] } // Vector drawings.
            text = text.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
        default:
            // SubRip and WebVTT: HTML-like tags; SubRip files sometimes carry ASS overrides too.
            text = text.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: #"\{\\[^}]*\}"#, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&nbsp;", with: " ")
        }
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Whether a decoder name is a text format these rules read.
    public static func isText(codec: String) -> Bool {
        ["subrip", "srt", "ass", "ssa", "webvtt", "text", "mov_text", "tx3g"].contains(codec.lowercased())
    }

    /// Clean plain text for display and search from a decoded `SubtitleTextCue`.
    public static func plainText(from cue: SubtitleTextCue) -> String {
        lines(from: Data(cue.text.utf8), codec: cue.isASS ? "ass" : "subrip").joined(separator: "\n")
    }
}
