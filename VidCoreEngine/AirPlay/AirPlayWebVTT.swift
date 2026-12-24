// Text subtitle cues and their WebVTT form for AirPlay HLS subtitle renditions (HLS Authoring Specification §4).

import Foundation

/// One text subtitle cue on the source's elapsed timeline.
public struct SubtitleTextCue: Sendable, Equatable {
    public let start: Double
    /// Nil when the source gives no end; the cue then lasts until the next one, or a few seconds.
    public let end: Double?
    /// The decoder's text: an ASS `Dialogue` event when `isASS`, otherwise plain text.
    public let text: String
    public let isASS: Bool

    public init(start: Double, end: Double?, text: String, isASS: Bool) {
        self.start = start
        self.end = end
        self.text = text
        self.isASS = isASS
    }
}

public struct AirPlaySubtitleTrack: Sendable, Equatable {
    public let info: SubtitleTrackInfo
    /// A sidecar's cues, read when it was loaded; nil for a track embedded in the source.
    public let cues: [SubtitleTextCue]?
    /// Seconds added to every cue: playback's primary subtitle delay.
    public let delay: Double
    /// The track playback shows, offered as the default.
    public let isSelected: Bool

    public init(info: SubtitleTrackInfo, cues: [SubtitleTextCue]?, delay: Double = 0, isSelected: Bool = false) {
        self.info = info
        self.cues = cues
        self.delay = delay
        self.isSelected = isSelected
    }
}

enum AirPlayWebVTT {
    /// How long a cue with no end lasts when no later cue ends it.
    static let openEndedDuration = 5.0

    /// A cue ready to write: times on the stream's media timeline.
    struct Cue: Equatable {
        let start: Double
        let end: Double
        let text: String
        /// `line:0`: the source placed it at the top of the picture.
        let isTop: Bool
    }

    /// Source cues on the media timeline (starting at `origin`): shifted by `delay`, given ends, converted and sorted.
    static func timelineCues(_ cues: [SubtitleTextCue], origin: Double, delay: Double) -> [Cue] {
        let sorted = cues.sorted { $0.start < $1.start }
        var result: [Cue] = []
        result.reserveCapacity(sorted.count)
        for (index, cue) in sorted.enumerated() {
            let (text, isTop) = cue.isASS ? assText(cue.text) : (plainText(cue.text), false)
            guard !text.isEmpty else { continue }
            let nextStart = sorted[(index + 1)...].first { $0.start > cue.start }?.start
            let end = cue.end ?? min(cue.start + openEndedDuration, nextStart ?? .infinity)
            guard end > cue.start else { continue }
            result.append(Cue(
                start: cue.start + delay - origin, end: end + delay - origin, text: text, isTop: isTop))
        }
        return result
    }

    /// One media segment: every cue showing during `start..<end`, including those begun earlier (authoring spec).
    static func segment(cues: [Cue], start: Double, end: Double) -> Data {
        // Cues are on the media timeline, which X-TIMESTAMP-MAP maps to the fMP4 segments'.
        var lines = ["WEBVTT", "X-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000", ""]
        let shown = cues.filter { $0.start < end && $0.end > start && $0.end > 0 }
        // The header needs its blank line even with no cues, or receivers read it as a broken cue.
        if shown.isEmpty { lines.append("") }
        for cue in shown {
            lines.append("\(timestamp(max(0, cue.start))) --> \(timestamp(cue.end))" + (cue.isTop ? " line:0" : ""))
            lines.append(cue.text)
            lines.append("")
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    static func timestamp(_ seconds: Double) -> String {
        let milliseconds = Int((max(0, seconds) * 1000).rounded())
        let hours = milliseconds / 3_600_000
        let minutes = milliseconds / 60_000 % 60
        let secs = milliseconds / 1000 % 60
        return String(format: "%02d:%02d:%02d.%03d", hours, minutes, secs, milliseconds % 1000)
    }

    // MARK: - Text

    /// WebVTT from an ASS event: italic/bold/underline become `<i>/<b>/<u>`, other overrides drop, `\an7`–`\an9` means top.
    static func assText(_ event: String) -> (text: String, isTop: Bool) {
        // FFmpeg's text decoders give `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`.
        let fields = event.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
        let dialogue = fields.count == 9 ? String(fields[8]) : event
        var output = ""
        var isTop = false
        var open: [Character] = []
        var index = dialogue.startIndex
        while index < dialogue.endIndex {
            let character = dialogue[index]
            if character == "{", let close = dialogue[index...].firstIndex(of: "}") {
                let block = dialogue[dialogue.index(after: index)..<close]
                for tag in block.split(separator: "\\") where !tag.isEmpty {
                    if tag.hasPrefix("an"), let position = Int(tag.dropFirst(2)) {
                        isTop = (7...9).contains(position)
                    } else if tag.hasPrefix("a"), !tag.hasPrefix("alpha"), let position = Int(tag.dropFirst()) {
                        isTop = (5...11).contains(position) // Legacy \a: 5–7 and 9–11 are top or middle rows.
                    } else if let style = tag.first, "ibu".contains(style), tag.count == 2, let flag = tag.last {
                        if flag == "1", !open.contains(style) {
                            output += "<\(style)>"
                            open.append(style)
                        } else if flag == "0", let position = open.lastIndex(of: style) {
                            // Close everything opened after it, then reopen those.
                            let reopened = open[(position + 1)...]
                            for tag in reopened.reversed() { output += "</\(tag)>" }
                            output += "</\(style)>"
                            open.remove(at: position)
                            for tag in reopened { output += "<\(tag)>" }
                        }
                    }
                }
                index = dialogue.index(after: close)
                continue
            }
            if character == "\\", dialogue.index(after: index) < dialogue.endIndex {
                let next = dialogue[dialogue.index(after: index)]
                switch next {
                case "N", "n": output += "\n"
                case "h": output += "\u{00a0}"
                default: output += escape(String(character)) + escape(String(next))
                }
                index = dialogue.index(index, offsetBy: 2)
                continue
            }
            output += escape(String(character))
            index = dialogue.index(after: index)
        }
        for tag in open.reversed() { output += "</\(tag)>" }
        return (tidy(output), isTop)
    }

    /// WebVTT text from plain or SRT-style text: `<i>`, `<b>` and `<u>` stay, other tags go.
    static func plainText(_ text: String) -> String {
        var output = ""
        var remainder = Substring(text)
        while let open = remainder.firstIndex(of: "<") {
            output += escape(String(remainder[..<open]))
            guard let close = remainder[open...].firstIndex(of: ">") else {
                output += escape(String(remainder[open...]))
                remainder = ""
                break
            }
            let tag = remainder[remainder.index(after: open)..<close].lowercased()
            if ["i", "b", "u", "/i", "/b", "/u"].contains(tag) { output += "<\(tag)>" }
            remainder = remainder[remainder.index(after: close)...]
        }
        output += escape(String(remainder))
        return tidy(output)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Trims/drops blank lines (blank ends a cue) and escapes `-->` (would read as a timing line).
    private static func tidy(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-->", with: "--&gt;") }
            .filter { !$0.isEmpty && $0.replacingOccurrences(of: #"</?[ibu]>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces).isEmpty == false }
            .joined(separator: "\n")
    }
}
