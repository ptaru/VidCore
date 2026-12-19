import Foundation
import VidCoreEngine

/// `--subtitle-test <whole|around>`: generates subtitles from speech and prints one JSON line with timings.
///
/// Whole file: time to the first cue and to the end, with the video paused. Around the playhead: plays for a
/// minute with a seek to the middle after 20 s, reporting how long cues took to appear after the start and
/// after the seek. Settings come from the usual defaults, so `-speechSubtitleJobs 4` picks the job count;
/// `-SubtitleTestKeepCache YES` keeps earlier results; `-SubtitleTestCues YES` adds the cues to the report.
@MainActor
enum SubtitleGenerationTest {
    static func run(_ viewModel: PlayerViewModel, schedule: SpeechSubtitleOptions.Schedule) async {
        let player = viewModel.player
        if !UserDefaults.standard.bool(forKey: "SubtitleTestKeepCache") {
            GeneratedSubtitleCache.clear()
        }
        if schedule == .wholeFile { viewModel.pause() }
        guard let url = player.sourceURL else { return }
        var options = SpeechSubtitleSettings.options(for: url)
        options.schedule = schedule
        let clock = ContinuousClock()
        let start = clock.now
        player.generateSubtitles(options: options)

        var firstCue: Double?
        var seekTarget: Double?
        var seekAt: ContinuousClock.Instant?
        var cueAfterSeek: Double?
        let limit = schedule == .wholeFile ? 1800.0 : 60.0
        while seconds(since: start) < limit {
            try? await Task.sleep(for: .milliseconds(50))
            let elapsed = seconds(since: start)
            let cues = await generatedCues(player)
            if firstCue == nil, !cues.isEmpty { firstCue = elapsed }
            if schedule == .aroundPlayhead {
                if seekTarget == nil, elapsed >= 20 {
                    let target = viewModel.duration / 2
                    seekTarget = target
                    seekAt = clock.now
                    await player.seek(to: target)
                }
                if let target = seekTarget, let seekAt, cueAfterSeek == nil,
                    cues.contains(where: { $0.startTime >= target })
                {
                    cueAfterSeek = seconds(since: seekAt)
                }
            }
            if !player.isGeneratingSubtitles { break }
        }
        let total = seconds(since: start)
        let cues = await generatedCues(player)
        let progress = player.speechSubtitleProgress
        player.cancelSubtitleGeneration()

        var report: [String: Any] = [
            "schedule": schedule.rawValue,
            "jobs": options.jobs,
            "seconds": total,
            "cues": cues.count,
            "duration": viewModel.duration,
            "finished": progress == nil && player.speechSubtitleError == nil,
        ]
        if let firstCue { report["firstCueSeconds"] = firstCue }
        if let cueAfterSeek { report["cueAfterSeekSeconds"] = cueAfterSeek }
        if let progress { report["coveredSeconds"] = progress.covered }
        if let error = player.speechSubtitleError { report["error"] = error }
        if UserDefaults.standard.bool(forKey: "SubtitleTestCues") {
            report["cueList"] = cues.map { [$0.startTime, $0.endTime ?? $0.startTime, $0.text] as [Any] }
        }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
            let line = String(data: data, encoding: .utf8)
        {
            print(line)
            fflush(stdout)
        }
    }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18
    }

    private static func generatedCues(_ player: MediaPlayer) async -> [SubtitleSearchCue] {
        guard let track = player.subtitleTracks.first(where: { $0.title?.hasSuffix("(Generated)") == true })
        else { return [] }
        return (try? await player.extractSubtitleSearchCues(forTrackID: track.id)) ?? []
    }
}
