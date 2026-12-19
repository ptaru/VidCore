import Foundation

/// One searchable plain-text subtitle cue on the source's elapsed timeline.
public struct SubtitleSearchCue: Sendable, Equatable, Identifiable, Codable {
    public let id: Int
    public let startTime: Double
    public let endTime: Double?
    /// Clean display text (line breaks preserved).
    public let text: String
    /// Whitespace-collapsed text so multi-line phrases match across line breaks.
    public let searchableText: String

    public init(id: Int, startTime: Double, endTime: Double?, text: String) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.searchableText = SubtitleSearch.collapseWhitespace(text)
    }
}

/// A cue matching a search query, with all non-overlapping match ranges in `cue.searchableText`.
public struct SubtitleSearchMatch: Sendable, Equatable, Identifiable {
    public var id: Int { cue.id }
    public let cue: SubtitleSearchCue
    public let ranges: [Range<String.Index>]

    public init(cue: SubtitleSearchCue, ranges: [Range<String.Index>]) {
        self.cue = cue
        self.ranges = ranges
    }
}

/// Where playback currently sits relative to a sorted list of subtitle cues.
public enum SubtitlePlaybackPosition: Sendable, Equatable {
    /// Playback is currently inside the cue with `cueID`.
    case active(cueID: Int)
    /// Playback is in a gap: immediately before `beforeCueID`, or after all cues when `nil`.
    case between(beforeCueID: Int?)
}

/// Pure-Swift subtitle cue search and nearest-cue lookup.
public enum SubtitleSearch {
    /// Finds all cues matching `query`, case- and diacritic-insensitively across line breaks.
    public static func search(_ query: String, in cues: [SubtitleSearchCue]) -> [SubtitleSearchMatch] {
        let normalizedQuery = collapseWhitespace(query)
        guard !normalizedQuery.isEmpty else { return [] }

        var matches: [SubtitleSearchMatch] = []
        for cue in cues {
            let text = cue.searchableText
            var ranges: [Range<String.Index>] = []
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(
                      of: normalizedQuery,
                      options: [.caseInsensitive, .diacriticInsensitive],
                      range: searchStart..<text.endIndex
                  ) {
                ranges.append(range)
                searchStart = range.upperBound
            }
            if !ranges.isEmpty {
                matches.append(SubtitleSearchMatch(cue: cue, ranges: ranges))
            }
        }
        return matches
    }

    /// Returns whether playback at `time` is inside a cue or in a gap between cues.
    public static func playbackPosition(in cues: [SubtitleSearchCue], at time: Double) -> SubtitlePlaybackPosition? {
        guard !cues.isEmpty else { return nil }
        // Binary search for the first cue with startTime > time.
        var low = 0
        var high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].startTime <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low > 0 else {
            return .between(beforeCueID: cues[0].id)
        }
        let candidate = cues[low - 1]
        let nextStart = low < cues.count ? cues[low].startTime : .infinity
        let effectiveEnd = candidate.endTime ?? min(candidate.startTime + 5.0, nextStart)
        if candidate.startTime <= time && time < effectiveEnd {
            return .active(cueID: candidate.id)
        }
        return .between(beforeCueID: low < cues.count ? cues[low].id : nil)
    }

    /// Index of the cue active at `time`, or the nearest cue to `time`.
    public static func nearestCueIndex(in cues: [SubtitleSearchCue], to time: Double) -> Int? {
        guard !cues.isEmpty else { return nil }
        // Binary search for the last cue starting at or before `time`.
        var low = 0
        var high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].startTime <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let candidate = max(0, low - 1)
        let active = cues[candidate]
        let effectiveEnd = active.endTime ?? (candidate + 1 < cues.count ? cues[candidate + 1].startTime : .infinity)
        if active.startTime <= time && time < effectiveEnd {
            return candidate
        }
        // Otherwise pick whichever of `candidate` or `candidate + 1` is closer to `time`.
        if candidate + 1 < cues.count {
            let next = cues[candidate + 1]
            return abs(next.startTime - time) < abs(time - active.startTime) ? candidate + 1 : candidate
        }
        return candidate
    }

    static func collapseWhitespace(_ string: String) -> String {
        string.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
