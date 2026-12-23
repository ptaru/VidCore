import Foundation
import VidCoreEngine

@MainActor
final class LaunchOptions {
    static let shared = LaunchOptions(arguments: CommandLine.arguments)

    struct PendingLaunch {
        let seekSeconds: Double?
        let startPaused: Bool
        /// Wall-clock seconds to play before reporting.
        let playSeconds: Double?
        /// JSON playback statistics output path.
        let statsURL: URL?
        /// Discrete timed seeks after playing, in statistics.
        let seekTestCount: Int
        /// Five-second skips after playing, via transport buttons.
        let skipTestCount: Int
        /// Wall-clock seconds driving 60 Hz scrub, reporting frames shown.
        let scrubTestSeconds: Double?
        let subtitleTest: SpeechSubtitleOptions.Schedule?
        /// Wall-clock seconds playing with first stem muted, seeking halfway; reports separation.
        let stemTestSeconds: Double?
        /// Run loopback AirPlay preview and report stream instead.
        let airPlay: Bool
        /// With `airPlay`, re-encode even when the video could be copied.
        let airPlayReencode: Bool
        let screenshotURL: URL?
        let quitAfterScreenshot: Bool
        /// Lets this many playlist items end by themselves and reports each hand-over.
        let playlistTestCount: Int

        var isAutomated: Bool {
            seekSeconds != nil || startPaused || playSeconds != nil || statsURL != nil || seekTestCount > 0 || skipTestCount > 0
                || scrubTestSeconds != nil || subtitleTest != nil || stemTestSeconds != nil
                || airPlay || screenshotURL != nil || quitAfterScreenshot || playlistTestCount > 0
        }
    }

    let ignoredOpenPaths: Set<String>
    var isAutomated: Bool { pending != nil }
    private var pending: PendingLaunch?

    private init(arguments: [String]) {
        var seekSeconds: Double?
        var startPaused = false
        var playSeconds: Double?
        var statsURL: URL?
        var seekTestCount = 0
        var skipTestCount = 0
        var scrubTestSeconds: Double?
        var subtitleTest: SpeechSubtitleOptions.Schedule?
        var stemTestSeconds: Double?
        var airPlay = false
        var airPlayReencode = false
        var screenshotURL: URL?
        var quitAfterScreenshot = false
        var playlistTestCount = 0

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--seek", "-s":
                if index + 1 < arguments.count {
                    seekSeconds = Self.parseTimestamp(arguments[index + 1])
                    index += 1
                }
            case "--pause":
                startPaused = true
            case "--play-for":
                if index + 1 < arguments.count {
                    playSeconds = Self.parseTimestamp(arguments[index + 1]).flatMap { $0 > 0 ? $0 : nil }
                    index += 1
                }
            case "--stats-json":
                if index + 1 < arguments.count {
                    // "-" is standard output: see PlaybackStatsRecorder.
                    statsURL = URL(fileURLWithPath: arguments[index + 1])
                    index += 1
                }
            case "--seek-test":
                if index + 1 < arguments.count {
                    seekTestCount = max(0, min(Int(arguments[index + 1]) ?? 0, 50))
                    index += 1
                }
            case "--skip-test":
                if index + 1 < arguments.count {
                    skipTestCount = max(0, min(Int(arguments[index + 1]) ?? 0, 50))
                    index += 1
                }
            case "--scrub-test":
                if index + 1 < arguments.count {
                    scrubTestSeconds = Double(arguments[index + 1]).flatMap { $0 > 0 ? $0 : nil }
                    index += 1
                }
            case "--subtitle-test":
                if index + 1 < arguments.count {
                    subtitleTest = arguments[index + 1] == "around" ? .aroundPlayhead : .wholeFile
                    index += 1
                }
            case "--stem-test":
                if index + 1 < arguments.count {
                    stemTestSeconds = Double(arguments[index + 1]).flatMap { $0 > 0 ? $0 : nil }
                    index += 1
                }
            case "--airplay":
                airPlay = true
            case "--airplay-reencode":
                airPlay = true
                airPlayReencode = true
            case "--screenshot":
                if index + 1 < arguments.count {
                    screenshotURL = URL(fileURLWithPath: arguments[index + 1])
                    index += 1
                }
            case "--playlist-test":
                if index + 1 < arguments.count {
                    playlistTestCount = max(0, min(Int(arguments[index + 1]) ?? 0, 20))
                    index += 1
                }
            case "--quit":
                quitAfterScreenshot = true
            default:
                break
            }
            index += 1
        }

        let parsed = PendingLaunch(
            seekSeconds: seekSeconds,
            startPaused: startPaused,
            // Statistics alone still need something to play: five seconds.
            playSeconds: playSeconds ?? (statsURL != nil || seekTestCount > 0 || skipTestCount > 0 || airPlay ? 5 : nil),
            statsURL: statsURL,
            seekTestCount: seekTestCount,
            skipTestCount: skipTestCount,
            scrubTestSeconds: scrubTestSeconds,
            subtitleTest: subtitleTest,
            stemTestSeconds: stemTestSeconds,
            airPlay: airPlay,
            airPlayReencode: airPlayReencode,
            screenshotURL: screenshotURL,
            quitAfterScreenshot: quitAfterScreenshot,
            playlistTestCount: playlistTestCount
        )
        // Output paths after --args are arguments, not files to open.
        ignoredOpenPaths = Set([screenshotURL, statsURL].compactMap { $0?.standardizedFileURL.path })
        pending = parsed.isAutomated ? parsed : nil
    }

    func consumePending() -> PendingLaunch? {
        defer { pending = nil }
        return pending
    }

    /// Parses `SS(.fff)`, `MM:SS(.fff)`, or `HH:MM:SS(.fff)` into seconds.
    static func parseTimestamp(_ string: String) -> Double? {
        let parts = string.split(separator: ":", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part), value.isFinite, value >= 0 else { return nil }
            total = total * 60.0 + value
        }
        return total
    }
}
