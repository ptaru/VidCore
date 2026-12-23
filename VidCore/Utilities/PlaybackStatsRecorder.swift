import Foundation
import VidCoreEngine

@MainActor
enum PlaybackStatsRecorder {
    /// Stats read interval; player refreshes at most every 0.2 s.
    static let sampleInterval = Duration.milliseconds(250)

    struct Sample: Encodable {
        /// Seconds since recording start.
        var elapsed: Double
        var clock: Double
        /// On-screen picture presentation time; nil before first.
        var pts: Double?
        /// Clock minus on-screen PTS (positive when video lags; one frame expected).
        var drift: Double?
        var clockRate: Double
        var droppedFrames: Int
        var presentedFrames: Int
        var frameQueue: Int
        var packetQueue: Int
        var spatialAudio: TrueHDSpatialStatistics?
        var audioPacketQueue: Int
        /// Rolling content bitrates (bit/s); nil until enough decoded.
        var videoBitrate: Double?
        var audioBitrate: Double?
        var gpuMilliseconds: Double
        var neuralMilliseconds: Double
        var qualityReduction: Int
    }

    struct Summary: Encodable {
        struct Spread: Encodable {
            var mean: Double
            var p95: Double
            var max: Double

            init?(_ values: [Double]) {
                guard !values.isEmpty else { return nil }
                let sorted = values.sorted()
                mean = values.reduce(0, +) / Double(values.count)
                p95 = sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.down)))]
                max = sorted[sorted.count - 1]
            }
        }

        var httpStatistics: [String: Double]?
        var file: String
        var requestedSeconds: Double
        var wallSeconds: Double
        var startClock: Double
        var endClock: Double
        var playedSeconds: Double
        var decoder: String
        var demuxer: String?
        var demuxerIndex: String?
        /// Why native Matroska demuxing was declined, if tried.
        var demuxerFallback: String?
        /// Native demuxer totals: bytes read, payload bytes passed on.
        var demuxerReadBytes: Int64?
        var demuxerPayloadBytes: Int64?
        var renderPath: String
        var audioBackend: String
        var processingChain: String
        var enhancement: String
        var displayPeakNits: Float
        var videoBitrate: Spread?
        var audioBitrate: Spread?
        var nominalVideoBitrate: Int?
        var nominalAudioBitrate: Int?
        var nominalContainerBitrate: Int?
        /// Counts during recording, not since file open.
        var decodedFrames: Int
        var directSoftwareFrames: Int
        var metalAV1GrainFrames: Int
        var softwareDecode: SoftwareDecodeSummary
        /// CPU during recording, % of one core.
        var cpuPercent: Double
        /// Peak memory footprint sampled, and final footprint.
        var peakFootprintMB: Double
        var footprintMB: Double
        /// Pictures shown: Metal drawables plus inferred system Dolby Vision pictures.
        var presentedFrames: Int
        var droppedFrames: Int
        var nativeSubmittedFrames: Int
        var reconstructionFailures: Int
        var reconstructionMisses: Int
        var audioPTSDiscontinuities: Int
        var audioAutomaticFlushes: Int
        /// Absolute clock drift while playing (seconds).
        var drift: Spread?
        var gpuMilliseconds: Spread?
        var neuralMilliseconds: Spread?
        var maxQualityReduction: Int
        var failedShaders: [String]
        var unavailableStages: [String]
        var neuralModelError: String?
        /// `--seek-test` stage timings, taken after samples.
        var seeks: [SeekTiming]
        /// `--skip-test`: single five-second skips, then bursts of three quick clicks.
        var skips: SkipReport?
        var samples: [Sample]
    }

    /// Play time per test seek so next runs primed.
    static let seekTestPlaySeconds = Duration.milliseconds(1_500)

    /// `--seek-test` targets: golden-ratio spread, deterministic, returning to first at end.
    static func seekTestTargets(count: Int, duration: Double) -> [Double] {
        guard count > 0, duration > 10 else { return [] }
        var targets = (0..<count).map { index in
            let fraction = (0.1 + Double(index) * 0.618_034).truncatingRemainder(dividingBy: 1)
            return (0.05 + fraction * 0.9) * duration
        }
        if count > 1 { targets.append(targets[0]) }
        return targets
    }

    static func runSeekTest(_ player: MediaPlayer, count: Int, duration: Double) async -> [SeekTiming] {
        let targets = seekTestTargets(count: count, duration: duration)
        var timings: [SeekTiming] = []
        for target in targets where !Task.isCancelled {
            await player.seek(to: target)
            if let timing = player.lastSeekTiming, timing.target == target { timings.append(timing) }
            try? await Task.sleep(for: seekTestPlaySeconds)
        }
        return timings
    }

    struct SkipReport: Encodable {
        /// One click each from primed play: forward, forward, back, back, …
        var single: [SeekTiming]
        /// Three clicks 100 ms apart; entry is last click's seek (earlier finishing included).
        var bursts: [SeekTiming]
        /// Click to target picture, ms.
        var firstFrame: Summary.Spread?
        var burstFirstFrame: Summary.Spread?
        /// Ten clicks 60 ms apart (faster than seek).
        var rapid: [RapidRun]
    }

    struct RapidRun: Encodable {
        var clicks: Int
        /// Click sum target and settled position.
        var target: Double
        var landed: Double?
        /// Distinct pictures from first click to settle.
        var picturesShown: Int
        /// Longest no-new-picture stretch until clicks stop.
        var longestFreezeMilliseconds: Double
        /// Last click to target picture, ms.
        var settleMilliseconds: Double?
        /// Clicks whose expected control time was not shown immediately.
        var clicksNotShownAtOnce: Int
    }

    private static func rapidRun(
        _ viewModel: PlayerViewModel, delta: Double, count: Int, interval: Duration
    ) async -> RapidRun {
        let player = viewModel.player
        let target = min(max(player.currentTime + delta * Double(count), player.playbackRange.lowerBound),
                         player.playbackRange.upperBound)
        let start = ContinuousClock.now
        // Shared by clicking loop and watcher, both main-actor.
        @MainActor final class Clicks {
            var made = 0
            var last: ContinuousClock.Instant
            init(_ start: ContinuousClock.Instant) { last = start }
        }
        let made = Clicks(start)
        var notShown = 0
        let watcher = Task { @MainActor () -> (Int, Double, Double?) in
            var shown = player.currentFrame?.pixelBuffer
            var pictures = 0
            var lastChange = start
            var longest = 0.0
            var settled: ContinuousClock.Instant?
            while !Task.isCancelled {
                let frame = player.currentFrame
                if let frame, frame.pixelBuffer !== shown {
                    shown = frame.pixelBuffer
                    pictures += 1
                    let now = ContinuousClock.now
                    if made.made < count {
                        longest = max(longest, (now - lastChange).milliseconds)
                    }
                    lastChange = now
                    if made.made == count, abs(frame.presentationTime - target) < 0.5 { settled = now }
                }
                if settled != nil { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
            longest = max(longest, (made.last - lastChange).milliseconds)
            return (pictures, longest, settled.map { ($0 - made.last).milliseconds })
        }
        for click in 0..<count {
            if click > 0 { try? await Task.sleep(until: start + interval * click) }
            made.last = ContinuousClock.now
            let expected = min(max(viewModel.displayedTime + delta, player.playbackRange.lowerBound),
                               player.playbackRange.upperBound)
            viewModel.skip(by: delta)
            if abs(viewModel.displayedTime - expected) > 0.001 { notShown += 1 }
            made.made += 1
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while viewModel.displayedTime != player.currentTime || player.state == .seeking, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(300))
        watcher.cancel()
        let (pictures, longest, settle) = await watcher.value
        return RapidRun(
            clicks: count, target: target, landed: player.currentFrame?.presentationTime,
            picturesShown: pictures, longestFreezeMilliseconds: longest, settleMilliseconds: settle,
            clicksNotShownAtOnce: notShown)
    }

    /// `--skip-test`: skips through view model like transport buttons.
    static func runSkipTest(_ viewModel: PlayerViewModel, count: Int) async -> SkipReport? {
        guard count > 0 else { return nil }
        let player = viewModel.player
        // Hide overlay stats so they don't add work to each seek.
        let wasCollecting = player.isDebugOverlayVisible
        player.isDebugOverlayVisible = false
        defer { player.isDebugOverlayVisible = wasCollecting }
        var single: [SeekTiming] = []
        for index in 0..<count where !Task.isCancelled {
            let delta: Double = index % 4 < 2 ? 5 : -5
            await viewModel.seek(by: delta)
            if let timing = player.lastSeekTiming { single.append(timing) }
            try? await Task.sleep(for: seekTestPlaySeconds)
        }
        var bursts: [SeekTiming] = []
        for index in 0..<max(1, count / 2) where !Task.isCancelled {
            let delta: Double = index % 2 == 0 ? 5 : -5
            var clicks: [Task<Void, Never>] = []
            for click in 0..<3 {
                if click > 0 { try? await Task.sleep(for: .milliseconds(100)) }
                clicks.append(Task { await viewModel.seek(by: delta) })
            }
            for click in clicks { await click.value }
            if let timing = player.lastSeekTiming { bursts.append(timing) }
            try? await Task.sleep(for: seekTestPlaySeconds)
        }
        var rapid: [RapidRun] = []
        for index in 0..<max(1, count / 4) where !Task.isCancelled {
            rapid.append(await rapidRun(
                viewModel, delta: index % 2 == 0 ? 5 : -5, count: 10, interval: .milliseconds(60)))
            try? await Task.sleep(for: seekTestPlaySeconds)
        }
        return SkipReport(
            single: single, bursts: bursts,
            firstFrame: Summary.Spread(single.map(\.firstFrameMilliseconds)),
            burstFirstFrame: Summary.Spread(bursts.map(\.firstFrameMilliseconds)),
            rapid: rapid)
    }

    /// Plays `viewModel` for `seconds`, then writes report/summary; overlay stats collected and restored.
    static func record(
        _ viewModel: PlayerViewModel, seconds: Double, seekTestCount: Int = 0, skipTestCount: Int = 0, output: URL?
    ) async {
        let player = viewModel.player
        let wasCollecting = player.isDebugOverlayVisible
        player.isDebugOverlayVisible = true
        defer { player.isDebugOverlayVisible = wasCollecting }

        await player.refreshDebugStats()
        let first = player.debugStats
        let firstResources = ProcessResources.now()
        var peakFootprint = firstResources.footprint
        let started = ContinuousClock.now
        let startClock = player.currentTime
        var samples: [Sample] = []
        var playingDrift: [Double] = []

        while ContinuousClock.now - started < .seconds(seconds), !Task.isCancelled {
            try? await Task.sleep(for: sampleInterval)
            await player.refreshDebugStats()
            let stats = player.debugStats
            peakFootprint = max(peakFootprint, ProcessResources.now().footprint)
            let video = stats.videoPresentation
            let pts = video.displayedPresentationTime
            let drift = pts.map { player.currentTime - $0 }
            if let drift, player.isPlaying { playingDrift.append(abs(drift)) }
            samples.append(Sample(
                elapsed: (ContinuousClock.now - started).seconds,
                clock: player.currentTime, pts: pts, drift: drift, clockRate: stats.syncRate,
                droppedFrames: video.droppedFrames - first.videoPresentation.droppedFrames,
                presentedFrames: video.presentedFrames - first.videoPresentation.presentedFrames
                    + video.nativeInferredPresentedFrames - first.videoPresentation.nativeInferredPresentedFrames,
                frameQueue: stats.frameQueueCount, packetQueue: stats.packetQueueCount,
                spatialAudio: stats.spatialAudio, audioPacketQueue: stats.audioPacketQueueCount,
                videoBitrate: stats.videoBitrate, audioBitrate: stats.audioBitrate,
                gpuMilliseconds: video.renderGPUMilliseconds, neuralMilliseconds: video.neuralMilliseconds,
                qualityReduction: video.processingQualityReduction))
        }

        let last = player.debugStats
        let lastResources = ProcessResources.now()
        let video = last.videoPresentation
        let seeks = await runSeekTest(player, count: seekTestCount, duration: viewModel.duration)
        let skips = await runSkipTest(viewModel, count: skipTestCount)
        let start = first.videoPresentation
        let summary = Summary(
            httpStatistics: player.debugStats.httpStatistics,
            file: viewModel.url.isFileURL ? viewModel.url.path : viewModel.url.host ?? "Network",
            requestedSeconds: seconds,
            wallSeconds: (ContinuousClock.now - started).seconds,
            startClock: startClock,
            endClock: player.currentTime,
            playedSeconds: player.currentTime - startClock,
            decoder: last.decoderName,
            demuxer: viewModel.player.videoInfo?.demuxer?.name,
            demuxerIndex: viewModel.player.videoInfo?.demuxer?.index,
            demuxerFallback: viewModel.player.videoInfo?.demuxer?.fallbackReason,
            demuxerReadBytes: NativeDemuxing.byteTotals.read,
            demuxerPayloadBytes: NativeDemuxing.byteTotals.payload,
            renderPath: last.renderPath,
            audioBackend: last.audioBackend,
            processingChain: video.processingChain,
            enhancement: video.enhancement,
            displayPeakNits: last.displayPeakNits,
            videoBitrate: Summary.Spread(samples.compactMap(\.videoBitrate)),
            audioBitrate: Summary.Spread(samples.compactMap(\.audioBitrate)),
            nominalVideoBitrate: viewModel.player.videoInfo?.nominalVideoBitRate,
            nominalAudioBitrate: viewModel.player.videoInfo?.nominalAudioBitRate,
            nominalContainerBitrate: viewModel.player.videoInfo?.nominalContainerBitRate,
            decodedFrames: video.decodedFrames - start.decodedFrames,
            directSoftwareFrames: video.directSoftwareFrames - start.directSoftwareFrames,
            metalAV1GrainFrames: video.metalAV1GrainFrames - start.metalAV1GrainFrames,
            softwareDecode: video.softwareDecode.since(start.softwareDecode),
            cpuPercent: lastResources.cpuPercent(since: firstResources),
            peakFootprintMB: Double(max(peakFootprint, lastResources.footprint)) / 1_048_576,
            footprintMB: lastResources.footprintMB,
            presentedFrames: video.presentedFrames - start.presentedFrames
                + video.nativeInferredPresentedFrames - start.nativeInferredPresentedFrames,
            droppedFrames: video.droppedFrames - start.droppedFrames,
            nativeSubmittedFrames: video.nativeSubmittedFrames - start.nativeSubmittedFrames,
            reconstructionFailures: video.reconstructionFailures - start.reconstructionFailures,
            reconstructionMisses: video.reconstructionMisses - start.reconstructionMisses,
            audioPTSDiscontinuities: last.audioDiagnostics.ptsDiscontinuities - first.audioDiagnostics.ptsDiscontinuities,
            audioAutomaticFlushes: last.audioDiagnostics.automaticFlushes - first.audioDiagnostics.automaticFlushes,
            drift: Summary.Spread(playingDrift),
            gpuMilliseconds: Summary.Spread(samples.map(\.gpuMilliseconds).filter { $0 > 0 }),
            neuralMilliseconds: Summary.Spread(samples.map(\.neuralMilliseconds).filter { $0 > 0 }),
            maxQualityReduction: samples.map(\.qualityReduction).max() ?? 0,
            failedShaders: video.failedShaders,
            unavailableStages: video.unavailableStages,
            neuralModelError: video.neuralModelError,
            seeks: seeks,
            skips: skips,
            samples: samples)

        let line = String(
            format: "Played %.2f s in %.2f s: %@, %d presented, %d dropped, drift p95 %.1f ms",
            summary.playedSeconds, summary.wallSeconds, summary.renderPath, summary.presentedFrames,
            summary.droppedFrames, (summary.drift?.p95 ?? 0) * 1000)
        write(summary, line: line, what: "playback stats", to: output)
    }

    /// Writes JSON to `output` and prints `line`; `-` or unwritable path goes to stdout for `open --stdout`.
    static func write(_ report: some Encodable, line: String, what: String, to output: URL?) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var toStandardOutput = output?.lastPathComponent == "-"
        if let output, !toStandardOutput {
            do {
                try encoder.encode(report).write(to: output, options: .atomic)
            } catch {
                FileHandle.standardError.write(Data(
                    "Could not write \(what) to \(output.path) (\(error.localizedDescription)); writing them to standard output.\n".utf8))
                toStandardOutput = true
            }
        }
        if toStandardOutput, let json = try? encoder.encode(report) {
            FileHandle.standardError.write(Data((line + "\n").utf8))
            FileHandle.standardOutput.write(json + Data("\n".utf8))
        } else {
            print(line)
        }
        fflush(stdout)
    }
}

private extension Duration {
    var milliseconds: Double { seconds * 1000 }

    var seconds: Double {
        let (whole, attoseconds) = components
        return Double(whole) + Double(attoseconds) / 1e18
    }
}
