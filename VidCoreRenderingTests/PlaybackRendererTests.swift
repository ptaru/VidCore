import AppKit
import XCTest
@testable import VidCoreEngine

/// Plays the generated clip through the real presentation path: a `MetalVideoView` in a
/// window supplies the display link, layer and screen, driving `VideoPresentationTarget`.
@MainActor
final class PlaybackRendererTests: XCTestCase {
    private static var clipURL: URL?
    private var window: NSWindow?
    private var view: MetalVideoView?

    /// One frame of the 24 fps clip, plus a frame of slack for rounding.
    private let frameTolerance = 2.0 / 24

    override class func tearDown() {
        if let url = clipURL { try? FileManager.default.removeItem(at: url) }
        super.tearDown()
    }

    override func tearDown() async throws {
        window?.orderOut(nil)
        window = nil
        view = nil
        try await super.tearDown()
    }

    private func clip() async throws -> URL {
        if let url = Self.clipURL { return url }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreRendererFixture-\(UUID().uuidString).mov")
        try await FixtureClip.write(to: url, seconds: 4)
        Self.clipURL = url
        return url
    }

    /// A player attached to a visible on-screen view, or skips when no visible screen exists (locked/headless CI).
    private func makeAttachedPlayer() async throws -> MediaPlayer {
        let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        self.window = window
        self.view = view

        await waitUntil("window to become visible", timeout: 3, failing: false) {
            window.occlusionState.contains(.visible)
        }
        guard window.occlusionState.contains(.visible) else {
            throw XCTSkip("No visible screen: renderer tests need a logged-in, unlocked session")
        }

        let player = MediaPlayer()
        player.setDisplayLinkSource(view)
        await player.setRenderer(view.output)
        return player
    }

    private func waitUntil(
        _ what: String, timeout: TimeInterval = 5, failing: Bool = true, _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if failing { XCTAssertTrue(condition(), "Timed out waiting for \(what)") }
    }

    private func statistics() -> VideoRendererStatistics {
        view?.output.statistics ?? VideoRendererStatistics()
    }

    private func presentedTime() -> Double? {
        view?.output.presentedFrame?.presentationTime
    }

    private func assertNoError(_ player: MediaPlayer, file: StaticString = #filePath, line: UInt = #line) {
        if case .error(let error) = player.state {
            XCTFail("Player error: \(error)", file: file, line: line)
        }
    }

    func testPausedHistoryHandsOffWithoutAnotherGestureOrSeek() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        await player.seek(to: 2.5)
        XCTAssertNotNil(player.surfaceHistory)
        player.startScrub(prefersBufferedVideo: true)
        await player.scrubPreparationTask?.value
        XCTAssertNil(player.surfaceHistory)
        // No gesture event has asked the foreground decoder for these pictures.
        await waitUntil("earlier pictures from paused history") {
            player.surfaceScrub?.window.picture(at: 2.25) != nil
        }
        XCTAssertEqual(player.currentTime, 2.5, accuracy: frameTolerance)
        player.scrub(to: 2.25, fromSlider: false)
        await player.endScrub()
        XCTAssertEqual(player.currentTime, 2.25, accuracy: frameTolerance)
        player.play()
        XCTAssertNil(player.surfaceHistory)
        await waitUntil("playback after using paused history") { player.currentTime > 2.5 }
        await player.close()
    }

    func testPlayingSurfaceGestureStartsFromTheVisiblePicture() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("video on screen") {
            (self.statistics().displayedPresentationTime ?? 0) > 0.6
        }
        let gesture = TrackpadScrubber()
        let visible = try XCTUnwrap(statistics().displayedPresentationTime)
        // Simulate controls that have not refreshed while playback advances.
        player.currentTime = visible - 0.15
        XCTAssertTrue(gesture.begin(for: player, timestamp: 1))
        let start = try XCTUnwrap(gesture.position)
        XCTAssertEqual(start, visible + 0.5 / 24, accuracy: 1.0 / 24)
        gesture.scrub(by: -4, timestamp: 1.02, for: player)
        XCTAssertEqual(try XCTUnwrap(gesture.position), start - 0.04, accuracy: 0.001)
        await player.scrubPreparationTask?.value
        await waitUntil("one previous frame") {
            guard let pts = self.statistics().displayedPresentationTime else { return false }
            return abs(pts - (start - 1.5 / 24)) < 0.005
        }
        gesture.finish(for: player)
        await waitUntil("gesture release") { gesture.position == nil }
        await player.close()
    }

    func testSurfaceScrubReversesAndReleasesWithoutUsingSliderSession() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        await player.seek(to: 2.5)
        await waitUntil("initial picture") { (self.presentedTime() ?? 0) > 2 }
        player.startScrub(prefersBufferedVideo: true)
        await player.scrubPreparationTask?.value
        XCTAssertNotNil(player.surfaceScrub)
        player.scrub(to: 0.5, fromSlider: false)
        await waitUntil("backward preview before release") {
            abs((self.presentedTime() ?? -1) - 0.5) < self.frameTolerance
        }
        player.scrub(to: 1.25, fromSlider: false)
        await waitUntil("forward preview after reversing") {
            abs((self.presentedTime() ?? -1) - 1.25) < self.frameTolerance
        }
        XCTAssertNil(player.activeScrubSession)
        player.scrub(to: 0.85, fromSlider: false)
        await player.endScrub()
        XCTAssertNil(player.surfaceScrub)
        await waitUntil("final seek") {
            abs((self.presentedTime() ?? -1) - 0.85) < self.frameTolerance
        }
        XCTAssertEqual(player.currentTime, 0.85, accuracy: frameTolerance)
        player.startScrub()
        player.scrub(to: 2.2)
        await waitUntil("slider preview after surface scrub") {
            abs((self.presentedTime() ?? -1) - 2.2) < self.frameTolerance
        }
        XCTAssertNil(player.surfaceScrub)
        await player.endScrub()
        await player.close()
    }

    func testSliderScrubKeepsNativeVideoAndHandsBackOnAdjustment() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        await player.seek(to: 2.5)
        await waitUntil("system video") { self.view?.output.systemLayerShowsVideo == true }
        let before = statistics()
        await player.beginScrub()
        XCTAssertEqual(view?.output.isSystemScrub, true)
        for target in [1.5, 2.0] {
            player.scrub(to: target)
            await waitUntil("system slider preview") {
                let stats = self.statistics()
                return stats.nativeSubmittedFrames > before.nativeSubmittedFrames
                    && abs((stats.displayedPresentationTime ?? -1) - target) < self.frameTolerance
            }
        }
        XCTAssertEqual(statistics().metalSubmittedFrames, before.metalSubmittedFrames)
        XCTAssertEqual(statistics().reconstructedFrames, before.reconstructedFrames)
        player.pictureAdjustments.brightness = 0.1
        await waitUntil("slider hand-back to Metal") {
            self.view?.output.isSystemScrub == false && self.statistics().metalSubmittedFrames > before.metalSubmittedFrames
        }
        XCTAssertNotNil(view?.output.thumbnailFrame)
        player.scrub(to: 1.25)
        await player.endScrub()
        XCTAssertEqual(player.currentTime, 1.25, accuracy: frameTolerance)
        assertNoError(player)
        await player.close()
    }

    func testForcedMetalSliderScrubReturnsToNativeVideo() async throws {
        let key = VideoPresentationTarget.sliderScrubPresentationKey
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defaults.set("metal", forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        await player.seek(to: 2.5)
        await waitUntil("system video") { self.view?.output.systemLayerShowsVideo == true }
        let before = statistics()
        await player.beginScrub()
        XCTAssertEqual(view?.output.isSystemScrub, false)
        player.scrub(to: 1.5)
        await waitUntil("Metal slider preview") {
            abs((self.statistics().displayedPresentationTime ?? -1) - 1.5) < self.frameTolerance
                && self.statistics().metalSubmittedFrames > before.metalSubmittedFrames
        }
        await player.endScrub()
        await waitUntil("native playback restored") { self.view?.output.systemLayerShowsVideo == true }
        assertNoError(player)
        await player.close()
    }

    func testSurfaceScrubStaysOnTheSystemLayer() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        await player.seek(to: 2.5)
        // Visible is not enough: Metal stands down only once the system layer is ready to display.
        await waitUntil("system video") { self.view?.output.systemLayerShowsVideo == true }
        let metalBefore = statistics().metalSubmittedFrames
        let nativeBefore = statistics().nativeSubmittedFrames
        player.startScrub(prefersBufferedVideo: true)
        await player.scrubPreparationTask?.value
        XCTAssertEqual(view?.output.isSystemScrub, true)
        player.scrub(to: 1.5, fromSlider: false)
        await waitUntil("system-layer preview") {
            abs((self.presentedTime() ?? -1) - 1.5) < self.frameTolerance
                && self.statistics().nativeSubmittedFrames > nativeBefore
        }
        player.scrub(to: 2.0, fromSlider: false)
        await waitUntil("forward after reversing") {
            abs((self.presentedTime() ?? -1) - 2.0) < self.frameTolerance
        }
        XCTAssertEqual(statistics().renderMode, "System video")
        await player.endScrub()
        XCTAssertEqual(view?.output.isSystemScrub, false)
        await waitUntil("final seek") { abs((self.presentedTime() ?? -1) - 2.0) < self.frameTolerance }
        XCTAssertEqual(statistics().renderMode, "System video")
        XCTAssertEqual(statistics().metalSubmittedFrames, metalBefore, "Metal drew during a system-layer scrub")
        assertNoError(player)
        await player.close()
    }

    func testSurfaceScrubSettingKeepsScrubOnMetal() async throws {
        let key = VideoPresentationTarget.surfaceScrubPresentationKey
        UserDefaults.standard.set("metal", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        await player.seek(to: 2.5)
        await waitUntil("system video") { self.view?.output.systemLayerShowsVideo == true }
        let metalBefore = statistics().metalSubmittedFrames
        player.startScrub(prefersBufferedVideo: true)
        await player.scrubPreparationTask?.value
        XCTAssertEqual(view?.output.isSystemScrub, false)
        player.scrub(to: 1.5, fromSlider: false)
        await waitUntil("Metal preview") {
            abs((self.presentedTime() ?? -1) - 1.5) < self.frameTolerance
                && self.statistics().metalSubmittedFrames > metalBefore
        }
        await player.endScrub()
        await player.close()
    }

    func testPictureAdjustmentMovesSystemScrubToMetalWithoutBlanking() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        await player.seek(to: 2.5)
        await waitUntil("system video") { self.view?.output.systemLayerShowsVideo == true }
        player.startScrub(prefersBufferedVideo: true)
        await player.scrubPreparationTask?.value
        player.scrub(to: 2.0, fromSlider: false)
        await waitUntil("system-layer preview") { abs((self.presentedTime() ?? -1) - 2.0) < self.frameTolerance }
        let metalBefore = statistics().metalSubmittedFrames
        player.pictureAdjustments.brightness = 0.1
        await waitUntil("Metal takes over the scrub") {
            self.view?.output.isSystemScrub == false && self.statistics().metalSubmittedFrames > metalBefore
        }
        XCTAssertNotNil(view?.output.thumbnailFrame, "picture blanked on the hand-over")
        player.scrub(to: 1.5, fromSlider: false)
        await waitUntil("Metal preview after the hand-over") {
            abs((self.presentedTime() ?? -1) - 1.5) < self.frameTolerance
        }
        await player.endScrub()
        await waitUntil("final seek") { abs((self.presentedTime() ?? -1) - 1.5) < self.frameTolerance }
        assertNoError(player)
        player.pictureAdjustments.brightness = 0
        await player.close()
    }

    func testPlayingPresentsFramesOnScreen() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("playing") { player.state == .playing }

        let start = statistics().nativeInferredPresentedFrames
        try await Task.sleep(for: .seconds(1))
        let stats = statistics()
        // 24 fps for a second; allow for start-up and a slow display.
        XCTAssertGreaterThanOrEqual(stats.nativeInferredPresentedFrames - start, 12, "frames presented in 1 s")
        XCTAssertGreaterThan(stats.nativeSubmittedFrames, 0)
        XCTAssertEqual(stats.renderMode, "System video")
        XCTAssertLessThanOrEqual(stats.droppedFrames, 4, "frames dropped in 1 s")
        XCTAssertFalse(stats.renderMode.isEmpty)

        let shown = try XCTUnwrap(presentedTime())
        XCTAssertEqual(shown, player.currentTime, accuracy: 0.25, "presented frame tracks the clock")
        assertNoError(player)
        await player.close()
    }

    func testPictureAdjustmentSwitchesToMetalAndBack() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("system video") { statistics().renderMode == "System video" }
        let before = statistics().metalSubmittedFrames
        player.pictureAdjustments.brightness = 0.1
        await waitUntil("adjusted Metal picture") {
            statistics().metalSubmittedFrames > before && statistics().renderMode != "System video"
        }
        player.pictureAdjustments.brightness = 0
        await waitUntil("system video restored") { statistics().renderMode == "System video" }
        await player.close()
    }

    func testSeekWhilePausedShowsTargetFrame() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())

        for target in [2.0, 0.5, 3.5] {
            await player.seek(to: target)
            await waitUntil("frame at \(target)") {
                presentedTime().map { abs($0 - target) <= frameTolerance } ?? false
            }
            XCTAssertNotEqual(player.state, .playing)
        }
        assertNoError(player)
        await player.close()
    }

    func testSeekWhilePlayingResumesPresentation() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("playing") { player.state == .playing }

        await player.seek(to: 2.5)
        await waitUntil("playing after seek") { player.state == .playing }
        let afterSeek = statistics().nativeInferredPresentedFrames
        await waitUntil("presentation to continue past the target") {
            statistics().nativeInferredPresentedFrames >= afterSeek + 6 && (presentedTime() ?? 0) > 2.5
        }
        let shown = try XCTUnwrap(presentedTime())
        XCTAssertLessThan(shown, 3.6, "presentation restarted near the target, not at the old position")
        assertNoError(player)
        await player.close()
    }

    func testBackwardSeekAfterReadAheadKeepsMetalFed() async throws {
        let player = try await makeAttachedPlayer()
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "hevc-srt", withExtension: "mkv"))
        try await player.load(url: url)
        await player.selectSubtitleTrack(at: 0)
        player.play()
        await waitUntil("read ahead on the short clip") { player.currentTime > 1.2 }
        player.pictureAdjustments.brightness = 0.08
        await player.seek(to: 0.5)
        let submitted = statistics().metalSubmittedFrames
        await waitUntil("Metal to present beyond the primed frames") {
            statistics().metalSubmittedFrames >= submitted + 12 && (presentedTime() ?? 0) > 1.2
        }
        assertNoError(player)
        await player.close()
    }

    func testHiddenWindowKeepsPlaybackMovingAndRecovers() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("playing") { player.state == .playing }

        window?.orderOut(nil)
        let hiddenAt = player.currentTime
        await waitUntil("time to advance while hidden") { player.currentTime > hiddenAt + 0.4 }

        window?.orderFrontRegardless()
        let shownAgain = statistics().nativeInferredPresentedFrames
        await waitUntil("frames presented after showing again") {
            statistics().nativeInferredPresentedFrames >= shownAgain + 6
        }
        let shown = try XCTUnwrap(presentedTime())
        XCTAssertEqual(shown, player.currentTime, accuracy: 0.25, "no stale frames after showing again")
        assertNoError(player)
        await player.close()
    }

    /// Seeking while the window is hidden or covered must not wait for the screen.
    func testSeeksWhileHiddenComplete() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("playing") { player.state == .playing }

        window?.orderOut(nil)
        await waitUntil("window hidden") { !(window?.occlusionState.contains(.visible) ?? true) }
        for target in [2.5, 0.5, 3.0] {
            await player.seek(to: target)
            await waitUntil("seek to \(target) while hidden") { player.state != .seeking }
        }
        player.pause()
        await player.seek(to: 1.5)
        await waitUntil("paused seek while hidden") { player.state != .seeking }

        window?.orderFrontRegardless()
        await waitUntil("frame at 1.5 s after showing again") {
            presentedTime().map { abs($0 - 1.5) <= frameTolerance } ?? false
        }
        assertNoError(player)
        await player.close()
    }

    /// Mean and spread of grey level once drawn into 8-bit sRGB, the common representation for
    /// capture and the clip's BGRA source frames.
    private func greyLevel(_ image: CGImage) throws -> (mean: Double, spread: Double) {
        let width = 64, height = 48
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let greys = stride(from: 0, to: pixels.count, by: 4).map {
            (Double(pixels[$0]) + Double(pixels[$0 + 1]) + Double(pixels[$0 + 2])) / 3
        }
        let mean = greys.reduce(0, +) / Double(greys.count)
        return (mean, (greys.max() ?? 0) - (greys.min() ?? 0))
    }

    /// Frame `n` is flat grey `n * 5 % 256` (see `FixtureClip`). H.264 4:2:0 round trip and colour
    /// conversion move greys a few levels; ±12 still separates the compared levels 120, 240 and 0.
    private let greyTolerance = 12.0

    private func capture(_ player: MediaPlayer) async throws -> CGImage {
        let shot = await player.captureScreenshot(includeSubtitles: false)
        return try XCTUnwrap(shot, "no capture").image
    }

    /// A capture is the picture on screen for the frame presented now (not an earlier one),
    /// with the current picture adjustments applied.
    func testCaptureReturnsThePresentedPicture() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        defer { Task { await player.close() } }

        for (time, level) in [(1.0, 120.0), (2.0, 240.0), (1.0, 120.0)] {
            await player.seek(to: time)
            // A capture is what is on screen, so wait for the picture to be drawn, not just selected.
            await waitUntil("frame at \(time) s on screen") {
                view?.output.thumbnailFrame.map { abs($0.presentationTime - time) <= frameTolerance } ?? false
            }
            let image = try await capture(player)
            XCTAssertEqual(image.width, 320)
            XCTAssertEqual(image.height, 240)
            let grey = try greyLevel(image)
            XCTAssertEqual(grey.mean, level, accuracy: greyTolerance, "capture at \(time) s is not frame \(Int(time * 24))")
            XCTAssertLessThan(grey.spread, 8, "the clip's frames are flat")
        }

        let unadjusted = try greyLevel(try await capture(player)).mean
        player.pictureAdjustments.brightness = -0.25
        // The adjustment reaches the presenter asynchronously; allow it a bounded time.
        var adjusted = unadjusted
        let deadline = Date().addingTimeInterval(2)
        while adjusted >= unadjusted - 20, Date() < deadline {
            adjusted = try greyLevel(try await capture(player)).mean
            if adjusted >= unadjusted - 20 { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertLessThan(adjusted, unadjusted - 20, "the capture omits the brightness adjustment")
        assertNoError(player)
    }

    /// Reverse then forward playback, checked by pictures actually shown: presentation times
    /// fall while reversing and rise again after returning forward.
    func testReverseThenForwardPresentsFramesInDirectionOrder() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        defer { Task { await player.close() } }
        guard player.canReversePlayback else { throw XCTSkip("reverse playback is unavailable for the fixture") }
        await player.seek(to: 3.0)
        player.play()
        await waitUntil("playing") { player.state == .playing }

        func shownTimes(for seconds: Double) async throws -> [Double] {
            var times: [Double] = []
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let time = presentedTime(), times.last != time { times.append(time) }
                try await Task.sleep(for: .milliseconds(10))
            }
            return times
        }

        await player.setPlaybackDirection(.backward)
        let backward = try await shownTimes(for: 0.8).dropFirst(2)  // the picture at the turn may repeat
        XCTAssertGreaterThanOrEqual(backward.count, 4, "too few pictures shown while reversing")
        XCTAssertTrue(zip(backward, backward.dropFirst()).allSatisfy { $0.0 > $0.1 }, "reverse order: \(Array(backward))")

        await player.setPlaybackDirection(.forward)
        await waitUntil("playing forward") { player.state == .playing }
        let forward = try await shownTimes(for: 0.6).dropFirst(1)
        XCTAssertGreaterThanOrEqual(forward.count, 4, "too few pictures shown after returning forward")
        XCTAssertTrue(zip(forward, forward.dropFirst()).allSatisfy { $0.0 < $0.1 }, "forward order: \(Array(forward))")
        if let turn = backward.last, let first = forward.first {
            XCTAssertEqual(first, turn, accuracy: 0.5, "forward playback resumed far from where reversing stopped")
        }
        assertNoError(player)
    }

    /// The picture follows the audio-driven clock: at 1× and 2×, the presented frame stays within
    /// a few frames of the clock (not `currentTime`, updated at a lower rate), which advances at rate.
    func testPresentedPictureStaysInSyncWithTheClock() async throws {
        let player = try await makeAttachedPlayer()
        try await player.load(url: try await clip())
        defer { Task { await player.close() } }
        for rate in [1.0, 2.0] {
            await player.seek(to: 0.5)
            player.playbackRate = rate
            player.play()
            await waitUntil("playing at \(rate)×") { player.state == .playing && player.currentTime > 0.6 }
            var offsets: [Double] = []
            let clock = player.playbackClock
            let startClock = clock.getCurrentTime(), startWall = Date()
            while Date().timeIntervalSince(startWall) < 1.0 {
                if let shown = presentedTime() { offsets.append(shown - clock.getCurrentTime()) }
                try await Task.sleep(for: .milliseconds(25))
            }
            let elapsed = Date().timeIntervalSince(startWall)
            let advanced = clock.getCurrentTime() - startClock
            player.pause()
            XCTAssertGreaterThan(offsets.count, 20)
            let sorted = offsets.map(abs).sorted()
            let p90 = sorted[sorted.count * 9 / 10]
            // The presenter picks a picture for the next refresh, a lead fixed in wall time and
            // so proportional to rate in media time, plus up to two frames. Drift or a stalled
            // picture exceeds this within the second sampled.
            XCTAssertLessThan(p90, 0.08 * rate + 2.0 / 24, "picture out of sync at \(rate)×: offsets \(offsets)")
            XCTAssertEqual(advanced / elapsed, rate, accuracy: 0.25 * rate,
                           "clock does not run at \(rate)×")
        }
        assertNoError(player)
    }

    /// Interlaced 25 fps MPEG-2: field-rate deinterlacing shows ~50 pictures/s, off shows 25.
    /// Automatic is adaptive (uncombed frames fall back to one picture), so it must detect the
    /// interlacing and show more than 25, without a fixed count.
    func testFieldRateDeinterlacingDoublesThePicturesShown() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mpeg2-interlaced", withExtension: "mkv"))
        var perSecond: [VideoDeinterlaceMode: Double] = [:], dropped: [VideoDeinterlaceMode: Int] = [:]
        for mode in [VideoDeinterlaceMode.forced, .automatic, .off] {
            let player = try await makeAttachedPlayer()
            player.pictureAdjustments.deinterlace.mode = mode
            player.pictureAdjustments.deinterlace.rate = .field
            try await player.load(url: url)
            player.play()
            await waitUntil("playing") { player.state == .playing && player.currentTime > 0.3 }
            let start = statistics().presentedFrames, drops = statistics().droppedFrames
            let clock = player.playbackClock.getCurrentTime()
            await waitUntil("a second of playback") { player.playbackClock.getCurrentTime() > clock + 1.5 }
            let elapsed = player.playbackClock.getCurrentTime() - clock
            perSecond[mode] = Double(statistics().presentedFrames - start) / elapsed
            dropped[mode] = statistics().droppedFrames - drops
            if mode == .automatic {
                XCTAssertTrue(statistics().isInterlaced, "the stream was not detected as interlaced")
            }
            assertNoError(player)
            await player.close()
        }
        let forced = try XCTUnwrap(perSecond[.forced]), off = try XCTUnwrap(perSecond[.off])
        let automatic = try XCTUnwrap(perSecond[.automatic])
        XCTAssertEqual(off, 25, accuracy: 4, "one picture per frame with deinterlacing off")
        XCTAssertEqual(forced, 50, accuracy: 8, "one picture per field when deinterlacing at field rate")
        XCTAssertGreaterThan(automatic, off + 4, "automatic deinterlacing showed no field pictures")
        // Every frame of this video is interlaced, so automatic mode should show it as
        // forced mode does. A frame mistaken for telecine is one picture, not two, and
        // its missing field pictures show as drops when the picture rate flips.
        let automaticDrops = try XCTUnwrap(dropped[.automatic]), forcedDrops = try XCTUnwrap(dropped[.forced])
        XCTAssertLessThanOrEqual(automaticDrops, forcedDrops + 2, "automatic deinterlacing changed picture rate mid-stream")
    }

    /// Metal starts the clock at the display link's next refresh, so the first pictures after
    /// start or seek are shown rather than passed over while the first drawable is in flight.
    /// Interlaced MPEG-2 stays on Metal at field rate.
    func testMetalPlaybackStartsWithoutDroppingPictures() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mpeg2-interlaced", withExtension: "mkv"))
        let player = try await makeAttachedPlayer()
        player.pictureAdjustments.deinterlace.mode = .forced
        player.pictureAdjustments.deinterlace.rate = .field
        try await player.load(url: url)
        defer { Task { await player.close() } }
        for target in [nil, 1.0] {
            if let target {
                await player.seek(to: target)
            }
            let start = player.playbackClock.getCurrentTime()
            let drops = statistics().droppedFrames
            player.play()
            await waitUntil("playing") { player.state == .playing }
            await waitUntil("250 ms of playback") { player.playbackClock.getCurrentTime() > start + 0.25 }
            XCTAssertEqual(statistics().droppedFrames - drops, 0,
                           "pictures dropped starting at \(target ?? 0) s")
            player.pause()
        }
        assertNoError(player)
    }

    func testCloseAndReloadPresentsAgain() async throws {
        let url = try await clip()
        let player = try await makeAttachedPlayer()
        for _ in 0..<3 {
            try await player.load(url: url)
            player.play()
            let before = statistics().nativeInferredPresentedFrames
            await waitUntil("frames after reload") { statistics().nativeInferredPresentedFrames >= before + 6 }
            await player.seek(to: 2)
            await player.close()
        }
        assertNoError(player)
    }

    func testPictureInPictureRestorePrewarmsMetalBeforeExitingPiP() async throws {
        let player = try await makeAttachedPlayer()
        let target = try XCTUnwrap(view?.output)
        target.setPictureInPictureStandby(true)
        try await player.load(url: try await clip())
        player.pictureAdjustments.brightness = 0.1
        player.play()
        await waitUntil("playing on Metal") { player.state == .playing && target.metalIsCurrent }

        target.setPictureInPictureActive(true)
        await waitUntil("system layer covers Metal in PiP") {
            target.metalIsCovered && !target.metalIsCurrent && target.nativeViewport.zPosition == 0
        }

        var ready = false
        target.prepareForPictureInPictureRestore { ready = true }
        XCTAssertTrue(target.isRestoringFromPictureInPicture)
        XCTAssertFalse(target.metalIsCovered)
        await waitUntil("Metal draws current frame before PiP stops") { ready && target.metalIsCurrent }
        XCTAssertEqual(target.nativeViewport.zPosition, 0)
        await waitUntil("Metal reveals once PiP has landed") { target.nativeViewport.zPosition == -1 }
        XCTAssertFalse(target.metalIsCovered)

        target.setPictureInPictureActive(false)
        XCTAssertFalse(target.isRestoringFromPictureInPicture)
        XCTAssertFalse(target.metalIsCovered)
        assertNoError(player)
        await player.close()
    }

    func testPictureInPictureRestoreBridgesNativeReturnWithMetal() async throws {
        let player = try await makeAttachedPlayer()
        let target = try XCTUnwrap(view?.output)
        target.setPictureInPictureStandby(true)
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("playing natively") { player.state == .playing && target.systemLayerShowsVideo }

        target.setPictureInPictureActive(true)
        await waitUntil("system layer covers Metal in PiP") {
            target.metalIsCovered && !target.metalIsCurrent && target.nativeViewport.zPosition == 0
        }

        var ready = false
        target.prepareForPictureInPictureRestore { ready = true }
        XCTAssertTrue(target.isRestoringFromPictureInPicture)
        XCTAssertFalse(target.metalIsCovered)
        await waitUntil("Metal bridges native PiP restore") { ready && target.metalIsCurrent }
        XCTAssertEqual(target.nativeViewport.zPosition, 0)
        await waitUntil("Metal reveals once PiP has landed") { target.nativeViewport.zPosition == -1 }

        target.setPictureInPictureActive(false)
        XCTAssertTrue(target.isFinishingPictureInPictureRestore)
        XCTAssertEqual(target.nativeViewport.zPosition, -1)
        await waitUntil("native layer returns in front after indicator fade") {
            !target.isFinishingPictureInPictureRestore && target.nativeViewport.zPosition == 0 && target.metalIsCovered
        }
        assertNoError(player)
        await player.close()
    }
}
