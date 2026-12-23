import CoreVideo
import XCTest
@testable import VidCoreEngine

/// Scrub previews must match a discrete seek and full decode; fixtures have 1 s keyframes and unreferenced pictures.
@MainActor
final class ScrubPreviewTests: XCTestCase {
    /// Jumps across the file, out of order, including times just before a keyframe and one on it.
    private static let fixtures: [(name: String, targets: [Double])] = [
        ("hevc-eac3", [0.5, 3.37, 1.93, 5.5, 2.98, 0.04, 4.62, 1.0, 2.5]),
        ("h264-nonref-b", [0.5, 2.37, 1.93, 3.5, 2.98, 0.04, 1.0, 2.5]),
        ("hevc-temporal-layers", [0.5, 2.37, 1.93, 3.5, 2.98, 0.04, 1.0, 2.5]),
        ("av1-hierarchical", [0.5, 2.37, 1.93, 3.5, 2.98, 0.04, 1.0, 2.5]),
    ]

    func testBufferedForwardSeekMatchesFullDecode() async throws {
        for (name, _) in Self.fixtures {
            let buffered = try MediaDecoder(url: try fixture(name))
            let full = try MediaDecoder(url: try fixture(name))
            defer {
                buffered.close()
                full.close()
            }
            let session = try XCTUnwrap(full.makeScrubSession())
            var packets: [FFmpegDemuxerPacket] = []
            while let packet = try await buffered.demuxerActor.demuxNextPacket(videoOnly: true) {
                if packet.isVideo { packets.append(packet) }
            }
            for target in [1.93, 2.5] {
                var queue = packets
                let result = try await buffered.seekForwardInBufferedPackets(to: target, videoPackets: &queue)
                let picture = try XCTUnwrap(result, name)
                let expected = try await preview(full, session, target, skipping: false, name)
                XCTAssertEqual(picture.sourcePresentationTime, expected.sourcePresentationTime, accuracy: 0.001, name)
                XCTAssertEqual(try samples(picture.pixelBuffer), try samples(expected.pixelBuffer), name)
            }
        }
    }

    func testScrubRateIsSymmetricAndIndependentOfEventFrequency() {
        for limit in [4.0, 9.0] {
            for hz in [60.0, 120.0] {
                for speed in [-1200.0, -100, -20, 20, 100, 1200] {
                    let offset = TrackpadScrubber.displacement(points: speed / hz, elapsed: 1 / hz, limit: limit)
                    XCTAssertEqual(offset * hz, min(max(speed / 100, -limit), limit), accuracy: 1e-9)
                }
            }
        }
    }

    func testTouchAccelerationKeepsSlowDragsExactAndGrowsWithSpeed() {
        func rate(_ speed: Double) -> Double { speed / 100 * TrackpadScrubber.gain(pointsPerSecond: speed) }
        XCTAssertEqual(rate(100), 1)
        XCTAssertEqual(rate(-150), -1.5)
        XCTAssertEqual(rate(600), -rate(-600))
        var previous = 0.0
        for speed in stride(from: 50.0, through: 2000, by: 50) {
            XCTAssertGreaterThan(rate(speed), previous)
            previous = rate(speed)
        }
    }

    func testFlingDecaysInBothDirectionsAndStopsAtTheSameDistance() throws {
        XCTAssertNil(SurfaceFling(rate: 0.1))
        XCTAssertNil(SurfaceFling(rate: .nan))
        for limit in [4.0, 7.0] {
            for hz in [60.0, 120.0] {
                var forward = try XCTUnwrap(SurfaceFling(rate: 20))
                var reverse = try XCTUnwrap(SurfaceFling(rate: -20))
                let distance = forward.remaining
                var travelled = 0.0
                var lastStep = limit / hz
                while !forward.isFinished {
                    let step = forward.advance(by: 1 / hz, limit: limit)
                    XCTAssertEqual(reverse.advance(by: 1 / hz, limit: limit), -step, accuracy: 1e-12)
                    XCTAssertGreaterThan(step, 0)
                    XCTAssertLessThanOrEqual(step, lastStep + 1e-9)
                    lastStep = step
                    travelled += step
                }
                XCTAssertTrue(reverse.isFinished)
                // Everything but the last fraction of a second of the tail.
                XCTAssertEqual(travelled, distance - 0.2 * SurfaceFling.decay, accuracy: 0.01)
            }
        }
    }

    func testFurtherFlicksAddUpToTheCap() throws {
        var first = try XCTUnwrap(SurfaceFling(rate: 12))
        _ = first.advance(by: 0.2, limit: 6)
        let second = try XCTUnwrap(SurfaceFling(rate: 8, carrying: first.remaining))
        XCTAssertEqual(second.remaining, first.remaining + 8 * SurfaceFling.reach, accuracy: 1e-9)
        let large = try XCTUnwrap(SurfaceFling(rate: 35))
        XCTAssertEqual(large.remaining, SurfaceFling.maximum)
        XCTAssertEqual(try XCTUnwrap(SurfaceFling(rate: 35, carrying: first.remaining)).remaining, SurfaceFling.maximum)
        let reversed = try XCTUnwrap(SurfaceFling(rate: -12, carrying: first.remaining))
        XCTAssertEqual(reversed.remaining, -12 * SurfaceFling.reach, accuracy: 1e-9)
    }

    func testPointerHistoryDetectsTurnsAndMovement() {
        var motion = ScrubTraversal()
        let now = ContinuousClock.now
        XCTAssertFalse(motion.isMoving(now: now))
        motion.append(1, now: now - .milliseconds(16))
        motion.append(10, now: now)
        XCTAssertTrue(motion.isMoving(now: now + .milliseconds(69)))
        XCTAssertFalse(motion.isMoving(now: now + .milliseconds(70)))
        motion.append(6, now: now + .milliseconds(16))
        XCTAssertEqual(motion.turn, 1)
        XCTAssertFalse(motion.preparingRelease)
    }

    func testProgressPicturesOnlyMoveCloserToLatestTarget() async throws {
        let decoder = try MediaDecoder(url: try fixture())
        defer { decoder.close() }
        let sought = try await decoder.seek(to: 1)
        let picture = try XCTUnwrap(sought)
        let player = MediaPlayer.muted()
        XCTAssertTrue(player.shouldDisplayScrubProgress(picture, toward: 1.25, replacing: nil))
        XCTAssertTrue(player.shouldDisplayScrubProgress(picture, toward: 1.25, replacing: 0.5))
        XCTAssertFalse(player.shouldDisplayScrubProgress(picture, toward: 1.25, replacing: 1.1))
    }

    func testFirstReversePreviewCanAdvanceFromPlaybackPosition() async throws {
        let decoder = try MediaDecoder(url: try fixture())
        defer { decoder.close() }
        let frame = try await decoder.seek(to: 1)
        let picture = try XCTUnwrap(frame)
        let player = MediaPlayer.muted()
        player.sliderRequests.append(3)
        player.sliderRequests.append(2)
        XCTAssertTrue(player.shouldDisplayScrubProgress(picture, toward: 2, replacing: 0))
        player.sliderRequests.notePreview(composited: false)
        XCTAssertFalse(player.shouldDisplayScrubProgress(picture, toward: 2, replacing: 0))
    }

    func testReversePreviewsDoNotFallShortOfThePointer() async throws {
        let decoder = try MediaDecoder(url: try fixture())
        defer { decoder.close() }
        let frame = try await decoder.seek(to: 1)
        let picture = try XCTUnwrap(frame)
        let player = MediaPlayer.muted()
        player.sliderRequests.append(3)
        player.sliderRequests.append(2)
        player.sliderRequests.notePreview(composited: false)
        XCTAssertFalse(player.shouldDisplayScrubProgress(picture, toward: 2, replacing: 3))
        XCTAssertTrue(player.shouldDisplayScrubProgress(picture, toward: 1, replacing: 3))
    }

    func testCompositeCoalescingResetsOnTurn() {
        let now = ContinuousClock.now
        var motion = ScrubTraversal()
        motion.append(1, now: now)
        motion.append(2, now: now + .milliseconds(4))
        XCTAssertFalse(motion.coalescesComposite(now: now))
        motion.notePreview(composited: true, now: now + .milliseconds(5))
        XCTAssertTrue(motion.coalescesComposite(now: now + .milliseconds(14)))
        XCTAssertFalse(motion.coalescesComposite(now: now + .milliseconds(15)))
        motion.append(1, now: now + .milliseconds(9))
        XCTAssertFalse(motion.coalescesComposite(now: now + .milliseconds(9)))
    }

    func testProgressPreviewsApproachTheExactPicture() async throws {
        let decoder = try MediaDecoder(url: try fixture())
        let reference = try MediaDecoder(url: try fixture())
        defer { decoder.close(); reference.close() }
        let session = try XCTUnwrap(decoder.makeScrubSession())
        let target = 3.37
        var progress: [Double] = []
        var exact: VideoFrame?
        for _ in 0..<400 {
            switch try await decoder.scrubPreview(
                to: target, session: session, skipsUnreferenced: true,
                reportsProgress: true, moving: true
            ) {
            case .needsMore(let frame):
                if let frame { progress.append(frame.sourcePresentationTime) }
            case .frame(let frame):
                exact = frame
            }
            if exact != nil { break }
        }
        let frame = try XCTUnwrap(exact)
        let sought = try await reference.seek(to: target)
        let expected = try XCTUnwrap(sought)
        XCTAssertEqual(try samples(frame.pixelBuffer), try samples(expected.pixelBuffer))
        XCTAssertFalse(progress.isEmpty, "the anchor should be reported before the exact picture")
        XCTAssertTrue(progress.allSatisfy { $0 <= target + 0.002 })
        XCTAssertEqual(progress, progress.sorted(), "progress should move toward the target")
    }

    func testSlowdownUsesPointerEventsEvenWhenWorkerIsBusy() {
        var motion = ScrubTraversal()
        let now = ContinuousClock.now
        motion.append(1, now: now)
        motion.append(10, now: now + .milliseconds(16))
        motion.notePreview(composited: false)
        XCTAssertFalse(motion.preparingRelease)
        motion.append(10.1, now: now + .milliseconds(32))
        XCTAssertTrue(motion.preparingRelease)
        motion.append(9.9, now: now + .milliseconds(48))
        XCTAssertFalse(motion.preparingRelease)
    }

    func testReverseWindowPreservesPicturesAcrossPrefetch() async throws {
        let decoder = try MediaDecoder(url: try fixture())
        defer { decoder.close() }
        let session = try XCTUnwrap(decoder.makeScrubSession(retainAudioForCommit: true))
        _ = try await preview(decoder, session, 3.7, skipping: false, "start")
        let expected = try await preview(decoder, session, 3.5, skipping: false, "reverse")
        try await decoder.prefetchSliderReverse(near: 3.5, session: session)
        XCTAssertFalse(session.reverseWindow.frames.isEmpty)
        let actual = try await preview(decoder, session, 3.5, skipping: false, "window")
        XCTAssertEqual(actual.sourcePresentationTime, expected.sourcePresentationTime)
        XCTAssertEqual(try samples(actual.pixelBuffer), try samples(expected.pixelBuffer))
    }

    func testSliderReleaseContinuesFromCompleteBatchOnly() async throws {
        let decoder = try MediaDecoder(url: try fixture())
        let reference = try MediaDecoder(url: try fixture())
        defer { decoder.close(); reference.close() }
        let session = try XCTUnwrap(decoder.makeScrubSession(retainAudioForCommit: true))
        _ = try await preview(decoder, session, 0.1, skipping: false, "start")
        let last = try XCTUnwrap(session.activeSegment?.frames.last)
        let target = last.presentationTime + 0.12
        session.markDirty()
        let interrupted = try await decoder.finishSliderDecode(session, at: target)
        XCTAssertNil(interrupted)
        session.withActiveSegment { $0.isCommitClean = true }
        let result = try await decoder.finishSliderDecode(session, at: target)
        let frame = try XCTUnwrap(result)
        let sought = try await reference.seek(to: target)
        let expected = try XCTUnwrap(sought)
        XCTAssertEqual(frame.sourcePresentationTime, expected.sourcePresentationTime, accuracy: 0.001)
        XCTAssertEqual(try samples(frame.pixelBuffer), try samples(expected.pixelBuffer))
    }

    private func fixture(_ name: String = "hevc-eac3") throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "mkv"), name)
    }

    func testPreviewsShowTheSeekTargetsPictureForEachCodecWithBothDemuxers() async throws {
        for (name, targets) in Self.fixtures {
            for native in [true, false] {
                try await checkPreviews(name, targets: targets, native: native)
            }
        }
    }

    private func checkPreviews(_ name: String, targets: [Double], native: Bool) async throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: NativeMatroskaDemuxing.preferenceKey)
        defaults.set(native, forKey: NativeMatroskaDemuxing.preferenceKey)
        defer { defaults.set(saved, forKey: NativeMatroskaDemuxing.preferenceKey) }

        let skipping = try MediaDecoder(url: try fixture(name))
        let full = try MediaDecoder(url: try fixture(name))
        let seeking = try MediaDecoder(url: try fixture(name))
        defer {
            skipping.close()
            full.close()
            seeking.close()
        }
        let sparseSession = try XCTUnwrap(skipping.makeScrubSession())
        let fullSession = try XCTUnwrap(full.makeScrubSession())
        let frameDuration = 1 / skipping.videoInfo.frameRate
        let run = "\(name), \(native ? "native" : "libavformat")"
        var skippedPictures = 0

        for target in targets {
            let label = "\(run) at \(target)"
            let sparse = try await preview(skipping, sparseSession, target, skipping: true, label)
            let decoded = try await preview(full, fullSession, target, skipping: false, label)
            let sought = try await seeking.seek(to: target)
            let expected = try XCTUnwrap(sought, label)
            XCTAssertLessThanOrEqual(expected.sourcePresentationTime, target + 0.001, label)
            XCTAssertGreaterThan(expected.sourcePresentationTime + frameDuration, target, label)
            for (picture, kind) in [(sparse, "skipping"), (decoded, "full")] {
                XCTAssertEqual(picture.sourcePresentationTime, expected.sourcePresentationTime,
                               accuracy: 0.001, "\(kind) \(label)")
                XCTAssertEqual(try samples(picture.pixelBuffer), try samples(expected.pixelBuffer), "\(kind) \(label)")
            }

            if let active = sparseSession.activeSegment, active.isSparse,
                let fullFrames = fullSession.activeSegment?.frames.count
            {
                XCTAssertLessThanOrEqual(active.frames.count, fullFrames, label)
                skippedPictures += fullFrames - active.frames.count
            }
        }
        XCTAssertGreaterThan(skippedPictures, 0, "\(run): no picture was skipped")
    }

    /// An open-GOP H.264 keyframe is not an IDR, so a reused decoder must still match a fresh one after jumps.
    func testReusedDecoderMatchesAFreshOneAfterJumpsInOpenGOPH264() async throws {
        let reused = try MediaDecoder(url: try fixture("h264-nonref-b"))
        defer { reused.close() }
        let stepper = try MediaDecoder(url: try fixture("h264-nonref-b"))
        defer { stepper.close() }
        let session = try XCTUnwrap(stepper.makeScrubSession())
        for target in [0.5, 2.37, 1.93, 3.5, 2.98, 1.0] {
            let fresh = try MediaDecoder(url: try fixture("h264-nonref-b"))
            defer { fresh.close() }
            let expectedFrame = try await fresh.seek(to: target)
            let expected = try samples(try XCTUnwrap(expectedFrame).pixelBuffer)
            let soughtFrame = try await reused.seek(to: target)
            XCTAssertEqual(try samples(try XCTUnwrap(soughtFrame).pixelBuffer), expected, "seek to \(target)")
            let preview = try await preview(stepper, session, target, skipping: false, "scrub to \(target)")
            XCTAssertEqual(try samples(preview.pixelBuffer), expected, "scrub to \(target)")
        }
    }

    /// Leading pictures after an open-GOP keyframe refer to pictures a jump never decoded.
    func testPicturesKeepComingAfterAJumpToAnOpenGOPKeyframeWithLeadingPictures() async throws {
        let sequential = try MediaDecoder(url: try fixture("h264-open-gop"))
        defer { sequential.close() }
        var expected: [(time: Double, pixels: Data)] = []
        while expected.count < 100, let packet = try await sequential.demuxNextPacket() {
            for case .video(let frame) in await sequential.decodePacket(packet) {
                expected.append((frame.sourcePresentationTime, try samples(frame.pixelBuffer)))
            }
        }

        for target in [1.0, 1.2, 3.0] {
            let decoder = try MediaDecoder(url: try fixture("h264-open-gop"))
            defer { decoder.close() }
            let soughtFrame = try await decoder.seek(to: target)
            var pictures = [try XCTUnwrap(soughtFrame)] + decoder.consumePendingSeekVideoFrames()
            while pictures.count < 15, let packet = try await decoder.demuxNextPacket() {
                for case .video(let frame) in await decoder.decodePacket(packet) { pictures.append(frame) }
            }
            XCTAssertGreaterThanOrEqual(pictures.count, 15, "seek to \(target)")
            for picture in pictures {
                let time = picture.sourcePresentationTime
                let match = try XCTUnwrap(expected.first { abs($0.time - time) < 0.001 }, "no picture at \(time)")
                XCTAssertEqual(try samples(picture.pixelBuffer), match.pixels, "picture at \(time) after \(target)")
            }
        }
    }

    func testSparseSegmentsAreNotSteppedThroughOrCommitted() async throws {
        let decoder = try MediaDecoder(url: try fixture())
        defer { decoder.close() }
        let session = try XCTUnwrap(decoder.makeScrubSession())

        let jumped = try await preview(decoder, session, 3.37, skipping: true, "jump")
        XCTAssertTrue(try XCTUnwrap(session.activeSegment).isSparse)

        // The covering picture is cached; times in a skipped picture's slot are not.
        XCTAssertEqual(session.cachedFrame(at: 3.37)?.presentationTime, jumped.sourcePresentationTime)
        XCTAssertNil(session.cachedFrameStep(.forward, from: jumped.sourcePresentationTime))
        XCTAssertNil(session.cachedFrameStep(.backward, from: jumped.sourcePresentationTime))
        XCTAssertNil(session.reversePreroll(near: jumped.sourcePresentationTime))
        let committed = try await decoder.commitScrubSession(session, at: 3.37)
        XCTAssertNil(committed, "a sparse segment must fall back to a full seek")
        let release = try XCTUnwrap(decoder.releasePreview(session, at: 3.37, displayedPTS: nil))
        XCTAssertTrue(release.pixelBuffer === jumped.pixelBuffer)
        XCTAssertNil(decoder.releasePreview(session, at: 3.37, displayedPTS: jumped.sourcePresentationTime))
        XCTAssertNil(decoder.releasePreview(session, at: 3.49, displayedPTS: nil))

        let reference = try MediaDecoder(url: try fixture())
        defer { reference.close() }
        let referenceSession = try XCTUnwrap(reference.makeScrubSession())
        for target in [3.41, 3.45, 3.49] {
            let picture = try await preview(decoder, session, target, skipping: false, "steady \(target)")
            let expected = try await preview(reference, referenceSession, target, skipping: false, "steady \(target)")
            XCTAssertEqual(picture.sourcePresentationTime, expected.sourcePresentationTime, accuracy: 0.001)
            XCTAssertEqual(try samples(picture.pixelBuffer), try samples(expected.pixelBuffer), "steady \(target)")
        }
        XCTAssertFalse(try XCTUnwrap(session.activeSegment).isSparse)
    }

    private func preview(
        _ decoder: MediaDecoder, _ session: MediaDecoder.DecodedScrubSession, _ target: Double,
        skipping: Bool, _ label: String
    ) async throws -> VideoFrame {
        for _ in 0..<50 {
            switch try await decoder.scrubPreview(to: target, session: session, skipsUnreferenced: skipping) {
            case .frame(let frame):
                return try XCTUnwrap(frame, label)
            case .needsMore(let progress):
                XCTAssertNil(progress, "Exact previews must suppress progress")
                continue
            }
        }
        XCTFail("\(label): no picture after 50 refinements")
        throw CancellationError()
    }

    /// The visible bytes of every plane, without row padding.
    private func samples(_ buffer: CVPixelBuffer) throws -> Data {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let eightBit = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            .contains(CVPixelBufferGetPixelFormatType(buffer))
        let planes = CVPixelBufferGetPlaneCount(buffer)
        var bytes = Data()
        for plane in 0..<planes {
            let sampleBytes = eightBit ? 1 : 2
            let perPixel = planes == 2 && plane == 1 ? 2 * sampleBytes : sampleBytes
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let rowBytes = min(CVPixelBufferGetBytesPerRowOfPlane(buffer, plane),
                               CVPixelBufferGetWidthOfPlane(buffer, plane) * perPixel)
            for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                let start = base.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
                bytes.append(start.assumingMemoryBound(to: UInt8.self), count: rowBytes)
            }
        }
        return bytes
    }
}
