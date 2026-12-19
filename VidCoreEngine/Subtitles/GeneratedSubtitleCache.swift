import CryptoKit
import Foundation
import MediaCore

/// Recognised words for one file, audio track and language, and the time ranges already transcribed.
public struct GeneratedTranscript: Sendable, Codable, Equatable {
    public var words: [TranscribedWord] = []
    /// Finished ranges in media seconds, sorted and non-overlapping.
    public var covered: [ClosedRange<Double>] = []
    public var duration: Double = 0

    public init(duration: Double = 0) { self.duration = duration }

    public var coveredSeconds: Double { covered.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

    public var isComplete: Bool { duration > 0 && coveredSeconds >= duration - 1 }

    /// Seconds of `range` already transcribed.
    public func coveredSeconds(in range: ClosedRange<Double>) -> Double {
        covered.reduce(0) { total, done in
            total + max(0, min(done.upperBound, range.upperBound) - max(done.lowerBound, range.lowerBound))
        }
    }

    /// Whether `range` (the whole file when nil) is transcribed.
    public func isComplete(over range: ClosedRange<Double>?) -> Bool {
        guard let range else { return isComplete }
        let end = duration > 0 ? min(range.upperBound, duration) : range.upperBound
        return coveredSeconds(in: range) >= max(0, end - range.lowerBound) - 1
    }

    /// The finished range containing `time`, if any.
    public func coveredRange(containing time: Double) -> ClosedRange<Double>? {
        covered.first { $0.contains(time) }
    }

    /// Replaces the words in `range` with `newWords` and marks it finished.
    public mutating func merge(_ newWords: [TranscribedWord], over range: ClosedRange<Double>) {
        words.removeAll { $0.start >= range.lowerBound && $0.start < range.upperBound }
        let inserted = newWords.filter { $0.start >= range.lowerBound && $0.start < range.upperBound }
        words.append(contentsOf: inserted)
        words.sort { $0.start < $1.start }
        var ranges = covered + [range]
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Double>] = []
        for next in ranges {
            if let last = merged.last, next.lowerBound <= last.upperBound + 0.05 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, next.upperBound)
            } else {
                merged.append(next)
            }
        }
        covered = merged
    }
}

/// Disk cache of generated transcripts, so reopening a file shows its subtitles straight away.
public enum GeneratedSubtitleCache {
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GeneratedSubtitles", isDirectory: true)
    }

    static func key(fileURL: URL, audioStreamIndex: Int, locale: String, model: String) -> String {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let raw = "v1|\(fileURL.standardizedFileURL.path)|\(values?.fileSize ?? 0)|"
            + "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(audioStreamIndex)|\(locale)|\(model)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func load(key: String) -> GeneratedTranscript? {
        SubtitleOCRCache.read(GeneratedTranscript.self, key: key, directory: defaultDirectory)
    }

    /// Best effort: generation carries on without it.
    static func save(_ transcript: GeneratedTranscript, key: String) {
        SubtitleOCRCache.write(transcript, key: key, directory: defaultDirectory)
    }

    public static func summary() -> SubtitleOCRCache.Summary {
        SubtitleOCRCache.summary(directory: defaultDirectory)
    }

    public static func clear() {
        SubtitleOCRCache.clear(directory: defaultDirectory)
    }
}
