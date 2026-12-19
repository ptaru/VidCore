import Foundation

/// A recognised word with its time in the media, in seconds.
public struct TranscribedWord: Sendable, Equatable, Codable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// A subtitle cue built from recognised words: one or two lines.
public struct TranscriptCue: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var lines: [String]

    public init(start: Double, end: Double, lines: [String]) {
        self.start = start
        self.end = end
        self.lines = lines
    }
}

/// Groups recognised words into readable subtitle cues.
///
/// A cue ends at a sentence end once it holds enough text, at a pause, or before it would grow past two lines, its
/// longest duration or a comfortable reading speed. Cues stay on screen long enough to read, without running into
/// the next one.
public struct TranscriptCueBuilder: Sendable {
    public var maxLineLength = 42
    public var maxLines = 2
    public var maxDuration = 7.0
    public var minDuration = 1.0
    /// Reading speed a cue's duration must allow, in characters per second.
    public var maxCharactersPerSecond = 17.0
    /// Silence between words that always starts a new cue.
    public var pauseBreak = 0.7
    /// Characters a cue needs before a sentence end closes it.
    public var minSentenceCueLength = 16
    /// Time a cue stays up after its last word, when nothing follows.
    public var trailingHold = 0.4
    /// Smallest gap kept between consecutive cues.
    public var minGap = 0.08
    /// Added to every word time; corrects a recogniser that reports words early or late.
    public var timeOffset = 0.0

    public init() {}

    public func cues(from words: [TranscribedWord]) -> [TranscriptCue] {
        let tokens = Self.mergePunctuation(words.sorted { $0.start < $1.start })
        var groups: [[TranscribedWord]] = []
        var current: [TranscribedWord] = []
        let maxLength = maxLineLength * maxLines

        for word in tokens {
            if let last = current.last, let first = current.first {
                let text = Self.join(current)
                let gap = word.start - last.end
                let length = text.count + 1 + word.text.count
                let duration = word.end - first.start
                let endsSentence = Self.endsSentence(last.text) && text.count >= minSentenceCueLength
                let endsClause = Self.endsClause(last.text) && text.count >= maxLength * 2 / 3
                if gap >= pauseBreak || length > maxLength || duration > maxDuration || endsSentence || endsClause {
                    groups.append(current)
                    current = []
                }
            }
            current.append(word)
        }
        if !current.isEmpty { groups.append(current) }

        var cues: [TranscriptCue] = groups.map { group in
            let text = Self.join(group)
            return TranscriptCue(
                start: group[0].start + timeOffset, end: group[group.count - 1].end + timeOffset,
                lines: lines(for: text))
        }
        // Hold each cue long enough to read, but not into the next one.
        for index in cues.indices {
            let characters = cues[index].lines.joined(separator: " ").count
            let readable = max(minDuration, Double(characters) / maxCharactersPerSecond)
            var end = max(cues[index].end + trailingHold, cues[index].start + readable)
            end = min(end, cues[index].start + maxDuration)
            if index + 1 < cues.count {
                end = min(end, cues[index + 1].start - minGap)
            }
            cues[index].end = max(end, cues[index].end)
            cues[index].start = max(0, cues[index].start)
        }
        return cues
    }

    /// The text split into at most `maxLines` lines of balanced length, breaking only at spaces.
    func lines(for text: String) -> [String] {
        guard text.count > maxLineLength, maxLines > 1 else { return [text] }
        let words = text.split(separator: " ").map(String.init)
        guard words.count > 1 else { return [text] }
        var best = (score: Int.max, split: 1)
        for split in 1..<words.count {
            let top = words[..<split].joined(separator: " ").count
            let bottom = words[split...].joined(separator: " ").count
            // Prefer balanced lines that fit; a slightly shorter top line reads better.
            var score = abs(top - bottom) + (top > bottom ? 1 : 0)
            if top > maxLineLength || bottom > maxLineLength { score += 1000 + max(top, bottom) }
            if Self.endsClause(words[split - 1]) || Self.endsSentence(words[split - 1]) { score -= 6 }
            if score < best.score { best = (score, split) }
        }
        return [words[..<best.split].joined(separator: " "), words[best.split...].joined(separator: " ")]
    }

    /// SubRip text for the cues.
    public static func srt(_ cues: [TranscriptCue]) -> String {
        var out = ""
        for (index, cue) in cues.enumerated() {
            out += "\(index + 1)\n\(timestamp(cue.start)) --> \(timestamp(cue.end))\n"
            out += cue.lines.joined(separator: "\n")
            out += "\n\n"
        }
        return out
    }

    static func timestamp(_ seconds: Double) -> String {
        let total = Int((max(0, seconds) * 1000).rounded())
        let ms = total % 1000, s = total / 1000 % 60, m = total / 60_000 % 60, h = total / 3_600_000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    private static func join(_ words: [TranscribedWord]) -> String {
        words.map(\.text).joined(separator: " ")
    }

    /// Words with surrounding spaces removed, empty ones dropped, and punctuation-only tokens joined to the word before.
    static func mergePunctuation(_ words: [TranscribedWord]) -> [TranscribedWord] {
        var out: [TranscribedWord] = []
        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if text.unicodeScalars.allSatisfy({ CharacterSet.punctuationCharacters.contains($0) }), !out.isEmpty {
                out[out.count - 1].text += text
                out[out.count - 1].end = max(out[out.count - 1].end, word.end)
            } else {
                out.append(TranscribedWord(text: text, start: word.start, end: max(word.start, word.end)))
            }
        }
        return out
    }

    static func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)")).last else { return false }
        return ".?!…".contains(last)
    }

    static func endsClause(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return ",;:–—".contains(last)
    }
}

/// Picks where to cut a long recording into pieces for recognition, at its quietest moments.
public enum SpeechPiecePlanner {
    /// The best cut point in `[from, to]`, in seconds, given a loudness envelope sampled every `hop` seconds
    /// from time `origin`. Prefers the quietest stretch of `quietSpan`, and the later of equally quiet stretches.
    public static func quietestCut(
        envelope: [Float], origin: Double, hop: Double, from: Double, to: Double, quietSpan: Double = 0.4
    ) -> Double {
        guard hop > 0, !envelope.isEmpty, to > from else { return to }
        let lower = max(0, Int(((from - origin) / hop).rounded(.up)))
        let upper = min(envelope.count, Int(((to - origin) / hop).rounded(.down)))
        let span = max(1, Int((quietSpan / hop).rounded()))
        guard upper - lower >= span else { return to }
        var sum: Float = envelope[lower..<(lower + span)].reduce(0, +)
        var best = (sum: sum, index: lower)
        var index = lower + 1
        while index + span <= upper {
            sum += envelope[index + span - 1] - envelope[index - 1]
            if sum <= best.sum { best = (sum, index) }
            index += 1
        }
        return origin + (Double(best.index) + Double(span) / 2) * hop
    }
}
