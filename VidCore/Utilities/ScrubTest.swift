import AVFoundation
import Foundation
import IOSurface
@_spi(Benchmark) import VidCoreEngine

/// `--scrub-test <seconds>`: drags the timeline through the real scrub path at 60 Hz over
/// 10–90% of the file and prints one JSON line with displayed frames, rate and gaps.
@MainActor
enum ScrubTest {
    // Measure the thumbnail worker with/without final capture along the same 60 Hz trajectory.
    private static func reference(_ vm: PlayerViewModel, seconds: Double, mode: String) async {
        guard let stream = vm.player.decoder?.selectedVideoStreamIndex else { return }
        let duration = vm.duration
        await TimelineThumbnails.withThumbnailDecoder(url: vm.url, streamIndex: stream, playlistID: vm.selectedPlaylistID, allowHDR: true) { decoder, capture in
            let start = ContinuousClock.now
            var tick = -1
            var previous: Double?
            var frames = 0
            while !Task.isCancelled {
                let elapsed = (ContinuousClock.now - start).seconds
                if elapsed >= seconds { break }
                let next = Int(elapsed * 60)
                if tick == next {
                    try? await Task.sleep(for: .seconds(Double(next + 1) / 60 - elapsed))
                    continue
                }
                tick = next
                let target = duration * (0.1 + 0.8 * Double(tick) / 60 / seconds)
                guard let frame = await TimelineThumbnails.thumbnailFrame(decoder, at: target),
                    mode != "hover" || capture(frame) != nil else { continue }
                if previous != frame.presentationTime { frames += 1 }
                previous = frame.presentationTime
            }
            let wall = (ContinuousClock.now - start).seconds
            print(#"{"mode":"\#(mode)","framesProduced":\#(frames),"fps":\#(Double(frames) / wall)}"#)
            fflush(stdout)
        }
    }

    // -ScrubBenchmark surface -ScrubSpan 12 with --scrub-test 6 drives the video
    // surface at 2×. Add -ScrubReverse YES for the same interval backwards.
    @MainActor static func run(_ viewModel: PlayerViewModel, seconds: Double) async {
        let player = viewModel.player
        let duration = viewModel.duration
        guard duration > 10 else { return }
        let warm = UserDefaults.standard.bool(forKey: "ScrubWarm")
        if warm { try? await Task.sleep(for: .seconds(1)) }
        viewModel.pause()
        if warm { try? await Task.sleep(for: .milliseconds(250)) }
        // The picture already on screen is not a response to a drag request.
        var lastPTS = player.videoPresentationStatistics.displayedPresentationTime
        let mode = UserDefaults.standard.string(forKey: "ScrubBenchmark") ?? "adaptive"
        if mode == "hover" || mode == "keyframe" {
            await reference(viewModel, seconds: seconds, mode: mode)
            return
        }
        var reportedProgress: [Double: Int] = [:]
        var previousProgress: Set<Double> = []
        var currentLeg = 0
        var lateAfterTurn = 0
        player.exactScrubBenchmark = mode == "exact"
        var awaitingFirst: Set<Double>? = []
        var firstSubmission: ContinuousClock.Instant?
        player.scrubPreviewSubmitted = { pts, progress in
            awaitingFirst?.insert(pts)
            if firstSubmission == nil { firstSubmission = .now }
            if progress { reportedProgress[pts] = currentLeg }
        }
        defer { player.scrubPreviewSubmitted = nil; player.exactScrubBenchmark = false }
        let hz = UserDefaults.standard.integer(forKey: "ScrubHz") == 120 ? 120.0 : 60.0
        let turns = UserDefaults.standard.bool(forKey: "ScrubTurn")
        let span = UserDefaults.standard.double(forKey: "ScrubSpan")
        let end = UserDefaults.standard.double(forKey: "ScrubEnd")
        let ease = UserDefaults.standard.bool(forKey: "ScrubEase")
        let distance = end > duration * 0.1 && end < duration ? end - duration * 0.1
            : span > 0 ? min(span, duration * 0.8) : duration * 0.8
        var legStart = 0
        var lastLeg = 0
        var progressFrames = 0
        var mismatches = 0
        var betweenSamples = 0
        let frameDuration = (player.videoInfo?.frameRate).flatMap { $0 > 0 ? 1 / $0 : nil } ?? 0
        let reverse = UserDefaults.standard.bool(forKey: "ScrubReverse")
        let surface = mode == "surface"
        if surface {
            await player.seek(to: duration * 0.1 + (reverse ? distance : 0))
            try? await Task.sleep(for: .milliseconds(250))
            lastPTS = player.videoPresentationStatistics.displayedPresentationTime
            player.startScrub(prefersBufferedVideo: true)
        } else {
            viewModel.beginScrub()
        }
        func request(_ target: Double) {
            if surface {
                player.scrubSurface(to: target)
            } else {
                viewModel.scrub(to: target)
            }
        }
        let clock = ContinuousClock()
        let initialStats = player.videoPresentationStatistics
        // Match the paused renderer's displayed IOSurface to an actual
        // submission. The ordinary native statistics infer display at enqueue.
        let output = player.renderer as? VideoPresentationTarget
        var submittedSurfaces: [IOSurfaceID: Double] = [:]
        var nativeMatches = 0
        var nativeMisses = 0
        output?.onNativeSample = { pixels, pts in
            if let io = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue() {
                submittedSurfaces[IOSurfaceGetID(io)] = pts
            }
        }
        defer { output?.onNativeSample = nil }
        func displayedTime() -> Double? {
            if #available(macOS 14.4, iOS 17.4, *), let layer = output?.sampleBufferDisplayLayer,
                !layer.isHidden, !submittedSurfaces.isEmpty {
                guard let pixels = layer.sampleBufferRenderer.displayedPixelBuffer(),
                    let io = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue(),
                    let pts = submittedSurfaces[IOSurfaceGetID(io)]
                else {
                    nativeMisses += 1
                    return nil
                }
                nativeMatches += 1
                return pts
            }
            return player.videoPresentationStatistics.displayedPresentationTime
        }
        let started = clock.now
        var lastChange = started
        var gaps: [Double] = []
        var firstPictureMs: Double?
        var frames = 0
        var ticks = 0
        var targets: [Double] = []
        var wrongFrames: [Double] = []
        var directionViolations = 0
        var turnedAt: ContinuousClock.Instant?
        var turnResponseMs: Double?
        var lag: [Double] = []
        while true {
            let elapsed = (clock.now - started).seconds
            if elapsed >= seconds { break }
            let linear = elapsed / seconds
            let progress = ease ? 1 - pow(1 - linear, 3) : linear
            let fraction = turns ? 1 - abs(2 * progress - 1) : progress
            let target = duration * 0.1 + distance * (reverse ? 1 - fraction : fraction)
            // The first sample after halfway can still be further along than
            // the last sample before halfway. Follow the actual input direction.
            let returning = targets.last.map { reverse ? target > $0 : target < $0 } ?? false
            let leg = turns && (returning || lastLeg == 1) ? 1 : 0
            if leg != lastLeg {
                legStart = max(0, targets.count - 1)
                lastLeg = leg
                turnedAt = clock.now
                previousProgress = Set(reportedProgress.keys)
                reportedProgress.removeAll()
            }
            currentLeg = leg
            targets.append(target)
            request(target)
            ticks += 1
            let nextTick = (floor(elapsed * hz) + 1) / hz
            try? await Task.sleep(until: started + .seconds(nextTick), clock: clock)
            // Read the presenter directly: `debugStats` refreshes at most every 200 ms.
            let pts = displayedTime()
            // The system layer can hand back an older playback frame to Metal.
            // Only a submitted scrub picture can start the response timer.
            if let pts, pts != lastPTS, surface || awaitingFirst?.contains(pts) != false {
                awaitingFirst = nil
                let now = clock.now
                if frames == 0 { firstPictureMs = (now - started).seconds * 1000 }
                if frames > 0 { gaps.append((now - lastChange).seconds * 1000) }
                let backwards = reverse != (leg == 1)
                if frames > 0, let lastPTS, backwards ? pts > lastPTS : pts < lastPTS {
                    directionViolations += 1
                } else if let turnedAt, turnResponseMs == nil, frames > 0 {
                    turnResponseMs = (now - turnedAt).seconds * 1000
                }
                lag.append(abs(target - pts) * seconds * 1000 / (distance * (turns ? 2 : 1)))
                lastPTS = pts
                lastChange = now
                frames += 1
                let exact = targets[legStart...].contains { $0 >= pts - 0.002 && $0 < pts + 1.5 * frameDuration }
                if !exact { mismatches += 1 }
                let first = targets[legStart]
                if let shownLeg = reportedProgress.removeValue(forKey: pts) {
                    if shownLeg == leg { progressFrames += 1 } else { lateAfterTurn += 1 }
                } else if surface, !exact, pts >= min(first, target) - frameDuration,
                    pts <= max(first, target) + 0.002 {
                    // The display link can show pictures between device samples.
                    // Keep counting sample misses and measure their lag separately.
                    betweenSamples += 1
                } else if !exact {
                    if previousProgress.remove(pts) != nil { lateAfterTurn += 1 }
                    wrongFrames.append(pts)
                }
            }
        }
        let wall = (clock.now - started).seconds
        let finalStats = player.videoPresentationStatistics
        // Releasing the slider: how long until the picture at the final position is on screen.
        let finalTarget = end > 0 && !reverse && !turns ? duration * 0.1 + distance : targets.last ?? 0
        if finalTarget != targets.last { request(finalTarget) }
        var settleMs: Double?
        let hold = UserDefaults.standard.bool(forKey: "ScrubHold")
        if hold {
            let stopped = clock.now
            while clock.now - stopped < .seconds(3) {
                if let pts = displayedTime(),
                    pts <= finalTarget + 0.002, finalTarget < pts + 1.5 * max(frameDuration, 0.001) {
                    settleMs = (clock.now - stopped).seconds * 1000
                    break
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        let released = clock.now
        if surface { await player.endScrub() } else { viewModel.endScrub() }
        var releaseMs: Double?
        while clock.now - released < .seconds(3) {
            if let pts = displayedTime(),
                pts <= finalTarget + 0.002, finalTarget < pts + 1.5 * max(frameDuration, 0.001)
            {
                releaseMs = (clock.now - released).seconds * 1000
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        while viewModel.isScrubbing, clock.now - released < .seconds(3) {
            try? await Task.sleep(for: .milliseconds(5))
        }

        lag.sort()
        let finalPTS = displayedTime()
        gaps.sort()
        func pct(_ p: Double) -> Double? { gaps.isEmpty ? nil : gaps[min(gaps.count - 1, Int(Double(gaps.count) * p))] }
        let report: [String: Any?] = [
            "ease": ease, "releaseStages": player.scrubReleaseStages,
            "scrubTest": true, "mode": mode, "progressFrames": progressFrames, "explicitMisses": mismatches,
            "file": viewModel.url.lastPathComponent, "hz": hz, "turn": turns, "reverse": reverse,
            "lateAfterTurn": lateAfterTurn, "span": distance, "hold": hold, "settleMs": settleMs,
            "betweenSamples": betweenSamples,
            "firstSubmissionMs": firstSubmission.map { ($0 - started).seconds * 1000 },
            "warm": warm, "felCount": finalStats.felCount - initialStats.felCount,
            "reconstructedFrames": finalStats.reconstructedFrames - initialStats.reconstructedFrames,
            "reconstructionFailures": finalStats.reconstructionFailures - initialStats.reconstructionFailures,
            "reconstructionGpuMs": finalStats.reconstructionMetrics.gpuMilliseconds - initialStats.reconstructionMetrics.gpuMilliseconds,
            "reconstructionLatencyMs": finalStats.reconstructionMetrics.totalLatencyMilliseconds - initialStats.reconstructionMetrics.totalLatencyMilliseconds,
            "nativeMatches": nativeMatches, "nativeMisses": nativeMisses,
            "renderMode": finalStats.renderMode,
            "nativeSubmitted": finalStats.nativeSubmittedFrames - initialStats.nativeSubmittedFrames,
            "metalSubmitted": finalStats.metalSubmittedFrames - initialStats.metalSubmittedFrames,
            "scheduled": finalStats.scheduledFrames - initialStats.scheduledFrames,
            "reconstructionMisses": finalStats.reconstructionMisses - initialStats.reconstructionMisses,
            "commitMs": (clock.now - released).seconds * 1000,
            "finalTarget": finalTarget, "finalPTS": finalPTS, "releaseTimedOut": releaseMs == nil,
            "turnResponseMs": turnResponseMs,
            "directionViolations": directionViolations, "gapMsP99": pct(0.99),
            "pointerLagMsP90": ease || lag.isEmpty ? nil : lag[Int(Double(lag.count) * 0.9)],
            "demuxer": player.videoInfo?.demuxer?.name,
            "demuxerIndex": player.videoInfo?.demuxer?.index,
            "wallSeconds": wall, "requests": ticks, "framesShown": frames, "firstPictureMs": firstPictureMs,
            "wrongFrames": frameDuration > 0 ? wrongFrames.count : -1,
            "wrongFramePTS": Array(wrongFrames.prefix(10)),
            "fps": Double(frames) / wall,
            "releaseMs": releaseMs, "gapMsP50": pct(0.5), "gapMsP90": pct(0.9), "gapMsMax": gaps.last,
        ]
        let compact = report.compactMapValues { $0 }
        if let data = try? JSONSerialization.data(withJSONObject: compact, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) * 1e-18 }
}
