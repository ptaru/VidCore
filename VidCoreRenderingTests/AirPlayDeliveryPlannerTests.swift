import Foundation
import XCTest
@testable import VidCoreEngine

/// The delivery rules, without opening media.
final class AirPlayDeliveryPlannerTests: XCTestCase {
    private typealias Planner = AirPlayDeliveryPlanner

    private func config(
        _ path: String, editRange: ClosedRange<Double>? = nil,
        forceReencode: Bool = false, ladder: AirPlayLadder = .standard
    ) -> AirPlayStreamConfiguration {
        AirPlayStreamConfiguration(
            sourceURL: URL(fileURLWithPath: path), duration: 60, editRange: editRange,
            forceReencode: forceReencode, ladder: ladder)
    }

    private func encodes(_ ladder: AirPlayLadder, _ facts: AirPlaySourceFacts, copies: Bool) -> [AirPlayEncodeVideoPlan] {
        Planner.encodedVariants(configuration: config("/a.mkv", ladder: ladder), facts: facts, copiesVideo: copies)
    }

    /// A custom rung resolves against the source: never upscaled, SDR for H.264, rate capped, own bitrate.
    func testCustomLadderRungs() {
        let ladder = AirPlayLadder(rungs: [
            .init(codec: .h264, maximumHeight: 720, range: .source, bitrate: .fixed(3_000_000), maximumFrameRate: 30),
            .init(codec: .hevc, maximumHeight: 4320),
        ])
        let variants = encodes(ladder, facts(fps: 60), copies: false)
        XCTAssertEqual(variants.count, 2)
        XCTAssertEqual(variants[0].settings.videoCodec, .h264)
        XCTAssertEqual(variants[0].settings.dynamicRange, .sdr)
        XCTAssertEqual(variants[0].settings.size, .height(720))
        XCTAssertEqual(variants[0].frameRate, 30)
        XCTAssertTrue(variants[0].reducesFrameRate)
        XCTAssertEqual(variants[0].videoBitrate, 3_000_000)
        XCTAssertEqual(variants[1].settings.dynamicRange, .hdr10)
        XCTAssertEqual(variants[1].settings.size, .source, "never scaled up")
        XCTAssertNil(variants[1].videoBitrate)
    }

    /// Repeats of the copy or an earlier rung are skipped; an empty ladder falls back to the standard one.
    func testLadderSkipsRepeatsAndFallsBackWhenEmpty() {
        let repeats = AirPlayLadder(rungs: [.init(codec: .hevc), .init(codec: .hevc, maximumHeight: 2160), .init(codec: .hevc)])
        XCTAssertEqual(encodes(repeats, facts(), copies: false).count, 1)
        XCTAssertTrue(encodes(repeats, facts(), copies: true).isEmpty, "the copy already is this variant")
        // A lower frame rate is not the copy.
        let slower = AirPlayLadder(rungs: [.init(codec: .hevc, maximumFrameRate: 30)])
        XCTAssertEqual(encodes(slower, facts(fps: 60), copies: true).count, 1)

        let empty = AirPlayLadder(rungs: [])
        XCTAssertTrue(encodes(empty, facts(), copies: true).isEmpty)
        let fallback = encodes(empty, facts(codec: "av1"), copies: false)
        let standard = encodes(.standard, facts(codec: "av1"), copies: false)
        XCTAssertEqual(fallback.map(\.settings), standard.map(\.settings))
        XCTAssertEqual(fallback.map(\.videoBitrate), standard.map(\.videoBitrate))
    }

    /// Without the original in the ladder, nothing is copied and the ladder is all there is.
    func testLadderWithoutOriginalReencodes() {
        let only = AirPlayLadder(rungs: [.init(codec: .hevc, maximumHeight: 1080, bitrate: .fixed(8_000_000))])
        XCTAssertNotNil(Planner.copyRejection(configuration: config("/a.mkv", ladder: only), source: facts().source))
        let plan = Planner.planHLS(
            configuration: config("/a.mkv", ladder: only), facts: facts(), keyframeIndex: { .init(entries: keyframes) },
            fileSize: 60_000_000)
        XCTAssertNil(plan.copyVideo)
        XCTAssertEqual(plan.encodedVideo.count, 1)
        XCTAssertEqual(plan.encodedVideo.first?.settings.size, .height(1080))
        XCTAssertEqual(plan.encodedVideo.first?.videoBitrate, 8_000_000)
    }

    /// A rate a hair over a rung's limit fits it; clearly higher rates are divided down.
    func testRungFrameRateLimitAllowsRounding() {
        for (fps, limit, expected) in [(24.0003, 24.0, 24.0003), (23.976, 24, 23.976), (25.01, 25, 25.01),
                                       (48, 24, 24), (50, 25, 25), (59.94, 30, 29.97), (60, 60, 60)] {
            let rate = Planner.encodeRate(facts: facts(fps: fps), picture: .init(), maximum: limit)
            XCTAssertEqual(rate.frameRate, expected, accuracy: 0.001, "\(fps) fps capped at \(limit)")
        }
    }

    func testLadderRoundTripsThroughJSON() throws {
        let ladder = AirPlayLadder(rungs: AirPlayLadder.standard.rungs + [
            .init(codec: .h264, maximumHeight: 540, range: .sdr, bitrate: .fixed(1_500_000), maximumFrameRate: 30),
        ])
        let decoded = try JSONDecoder().decode(AirPlayLadder.self, from: JSONEncoder().encode(ladder))
        XCTAssertEqual(decoded, ladder)
        XCTAssertTrue(AirPlayLadder(rungs: AirPlayLadder.standard.rungs).isStandard)
        XCTAssertFalse(decoded.isStandard)
    }

    /// An original-only ladder offers the copy alone; an uncopyable source still gets the standard encodes.
    func testOriginalOnlyLadderLeavesCopyAlone() {
        let off = config("/a.mkv", ladder: AirPlayLadder(rungs: [.init(codec: .original)]))
        let copied = Planner.planHLS(
            configuration: off, facts: facts(), keyframeIndex: { .init(entries: keyframes) }, fileSize: 60_000_000)
        XCTAssertNotNil(copied.copyVideo)
        XCTAssertTrue(copied.encodedVideo.isEmpty)
        let encoded = Planner.planHLS(
            configuration: off, facts: facts(codec: "av1"), keyframeIndex: { .init(entries: keyframes) },
            fileSize: 60_000_000)
        XCTAssertNil(encoded.copyVideo)
        XCTAssertFalse(encoded.encodedVideo.isEmpty)
    }

    private func facts(
        codec: String = "hevc", doviProfile: Int? = nil, doviCompatibilityID: Int? = nil,
        audio: AirPlaySourceFacts.Audio? = .init(codecName: "eac3", channels: 6), height: Int = 2160, fps: Double = 24
    ) -> AirPlaySourceFacts {
        let source = ExportSource(
            width: height * 16 / 9, height: height, frameRate: fps, duration: 60,
            colorPrimaries: 9, colorTransfer: 16, colorSpace: 9, bitDepth: 10,
            doviProfile: doviProfile, doviCompatibilityID: doviCompatibilityID,
            videoStreamIndex: 0, videoCodecName: codec)
        return AirPlaySourceFacts(
            source: source, audio: audio, sourceSize: (height * 16 / 9, height), frameRate: fps,
            totalDuration: 60, lower: 0, upper: 60)
    }

    private let keyframes = stride(from: 0.0, to: 60, by: 2).map {
        AirPlayKeyframeIndexEntry(time: $0, byteOffset: Int64($0 * 1_000_000))
    }

    func testCopyRejection() {
        let hls = config("/a.mkv")
        XCTAssertNil(Planner.copyRejection(configuration: hls, source: facts().source))
        XCTAssertNil(Planner.copyRejection(configuration: hls, source: facts(doviProfile: 5, doviCompatibilityID: 0).source))
        XCTAssertNotNil(Planner.copyRejection(configuration: hls, source: facts(codec: "av1").source))
        XCTAssertNotNil(Planner.copyRejection(configuration: hls, source: facts(doviProfile: 7, doviCompatibilityID: 6).source))
        XCTAssertNotNil(Planner.copyRejection(
            configuration: config("/a.mkv", forceReencode: true), source: facts().source))
    }

    /// A copyable source: its video first on a 6 s keyframe timeline, an H.264 SDR variant,
    /// and an I-frame window per keyframe.
    func testPlanCopiesWithCompatibilityVariant() {
        let plan = Planner.planHLS(
            configuration: config("/a.mkv"), facts: facts(), keyframeIndex: { .init(entries: keyframes) },
            fileSize: 60_000_000)
        let copy = try? XCTUnwrap(plan.copyVideo)
        XCTAssertEqual(copy?.videoRange, "PQ")
        XCTAssertNil(copy?.supplementalBrand)
        XCTAssertEqual(plan.windows.count, 10)
        XCTAssertTrue(plan.windows.allSatisfy { abs($0.duration - 6) < 0.01 })
        XCTAssertEqual(plan.keyframeWindows.count, 30)
        XCTAssertEqual(plan.encodedVideo.count, 2)
        let lower = plan.encodedVideo[0]
        XCTAssertEqual(lower.settings.videoCodec, .hevc)
        XCTAssertEqual(lower.settings.dynamicRange, .hdr10)
        XCTAssertEqual(lower.settings.size, .height(1080))
        XCTAssertEqual(lower.videoBitrate, Planner.lowerVideoBitrate(isHDR: true))
        let h264 = plan.encodedVideo[1]
        XCTAssertEqual(h264.settings.videoCodec, .h264)
        XCTAssertEqual(h264.settings.dynamicRange, .sdr)
        XCTAssertEqual(h264.settings.size, .height(1080))

        // Profile 8.1 is copied as HEVC with Dolby Vision supplemental.
        let p81 = Planner.planHLS(
            configuration: config("/a.mkv"), facts: facts(doviProfile: 8, doviCompatibilityID: 1),
            keyframeIndex: { .init(entries: keyframes) }, fileSize: 60_000_000)
        XCTAssertEqual(p81.copyVideo?.supplementalBrand, "db1p")
        XCTAssertEqual(Planner.supplementalDolbyVisionBrand(for: facts(doviProfile: 8, doviCompatibilityID: 4).source), "db4h")
        XCTAssertNil(Planner.supplementalDolbyVisionBrand(for: facts(doviProfile: 5, doviCompatibilityID: 0).source))

        let sdr = ExportSource(
            width: 1920, height: 1080, frameRate: 24, duration: 60, colorPrimaries: 1, colorTransfer: 1,
            colorSpace: 1, bitDepth: 8, doviProfile: nil, doviCompatibilityID: nil, videoStreamIndex: 0,
            videoCodecName: "h264")
        let h264Facts = AirPlaySourceFacts(
            source: sdr, audio: nil, sourceSize: (1920, 1080), frameRate: 24, totalDuration: 60, lower: 0, upper: 60)
        let h264Plan = Planner.planHLS(
            configuration: config("/a.mkv"), facts: h264Facts, keyframeIndex: { .init(entries: keyframes) },
            fileSize: 60_000_000)
        XCTAssertNotNil(h264Plan.copyVideo)
        XCTAssertTrue(h264Plan.encodedVideo.isEmpty)
        XCTAssertTrue(h264Plan.audio.isEmpty)
    }

    /// Without a copy: HEVC at source size and range, lower-rate 1080p HEVC, then 1080p H.264 SDR;
    /// at most 60 fps, on fixed 6 s segments.
    func testPlanEncodesWhenCopyIsRejectedOrUnmeasurable() {
        let plan = Planner.planHLS(
            configuration: config("/a.mkv"), facts: facts(codec: "av1", fps: 120),
            keyframeIndex: { XCTFail("not read when copy is rejected"); return .init(entries: []) }, fileSize: nil)
        XCTAssertNil(plan.copyVideo)
        XCTAssertTrue(plan.keyframeWindows.isEmpty)
        XCTAssertEqual(plan.windows.count, 10)
        XCTAssertEqual(plan.encodedVideo.map(\.settings.videoCodec), [.hevc, .hevc, .h264])
        XCTAssertEqual(plan.encodedVideo[0].settings.dynamicRange, .hdr10)
        XCTAssertEqual(plan.encodedVideo[0].settings.size, .source)
        XCTAssertNil(plan.encodedVideo[0].videoBitrate)
        // Frame rates above 60 fps are never sent.
        XCTAssertTrue(plan.encodedVideo.allSatisfy { $0.frameRate == 60 && $0.reducesFrameRate })

        let unindexed = Planner.planHLS(
            configuration: config("/a.mkv"), facts: facts(), keyframeIndex: { .init(entries: []) }, fileSize: nil)
        XCTAssertNil(unindexed.copyVideo)
        XCTAssertEqual(unindexed.encodedVideo.count, 3)

        let openGOP = Planner.planHLS(
            configuration: config("/a.mkv"), facts: facts(),
            keyframeIndex: { .init(entries: keyframes, randomAccess: .rejected) }, fileSize: 60_000_000)
        XCTAssertNil(openGOP.copyVideo)
        XCTAssertEqual(openGOP.encodedVideo.first?.settings.size, .source)
        // Unread or unreadable evidence is no evidence.
        for evidence in [FFmpegRandomAccessEvidence.inconclusive, .notApplicable] {
            let unchecked = Planner.planHLS(
                configuration: config("/a.mkv"), facts: facts(),
                keyframeIndex: { .init(entries: keyframes, randomAccess: evidence) }, fileSize: 60_000_000)
            XCTAssertNil(unchecked.copyVideo)
            XCTAssertEqual(unchecked.encodedVideo.count, 3)
        }
    }

    /// Sources above 60 fps and interlaced sources are never copied. Interlaced video encodes
    /// one picture per field unless deinterlacing is off.
    func testFrameRateAndInterlaceRules() {
        let hls = config("/a.mkv")
        XCTAssertNotNil(Planner.copyRejection(configuration: hls, source: facts(fps: 120).source))
        XCTAssertNil(Planner.copyRejection(configuration: hls, source: facts(fps: 59.94).source))

        func interlaced(fps: Double) -> AirPlaySourceFacts {
            let base = facts(codec: "h264", height: 1080, fps: fps)
            var source = base.source
            source.isInterlaced = true
            return AirPlaySourceFacts(
                source: source, audio: base.audio, sourceSize: base.sourceSize, frameRate: fps,
                totalDuration: 60, lower: 0, upper: 60)
        }
        XCTAssertNotNil(Planner.copyRejection(configuration: hls, source: interlaced(fps: 25).source))
        let plan = Planner.planHLS(
            configuration: hls, facts: interlaced(fps: 25),
            keyframeIndex: { XCTFail("not read when copy is rejected"); return .init(entries: []) }, fileSize: nil)
        XCTAssertNil(plan.copyVideo)
        XCTAssertTrue(plan.encodedVideo.allSatisfy { $0.deinterlacesFields && $0.frameRate == 50 && !$0.reducesFrameRate })
        // A container that reports the field rate is not doubled again.
        let fieldRate = Planner.encodeRate(facts: interlaced(fps: 59.94), picture: VideoPictureAdjustments())
        XCTAssertEqual(fieldRate.frameRate, 59.94)
        XCTAssertTrue(fieldRate.deinterlacesFields)

        var off = VideoPictureAdjustments()
        off.deinterlace.mode = .off
        let offConfig = AirPlayStreamConfiguration(
            sourceURL: URL(fileURLWithPath: "/a.mkv"), duration: 60, picture: off)
        XCTAssertNil(Planner.copyRejection(configuration: offConfig, source: interlaced(fps: 25).source))
        XCTAssertFalse(Planner.encodeRate(facts: interlaced(fps: 25), picture: off).deinterlacesFields)
    }

    /// A copy starts at the requested start (a keyframe within a frame interval, or the stream's
    /// first keyframe); a mid-GOP range is encoded, and every variant covers the whole range.
    func testCopyTimelineStartsAtRequestedStart() {
        func plan(lower: Double, upper: Double = 60, keyframes times: [Double], fps: Double = 24) -> AirPlayHLSPlan {
            let base = facts(fps: fps)
            let ranged = AirPlaySourceFacts(
                source: base.source, audio: base.audio, sourceSize: base.sourceSize, frameRate: fps,
                totalDuration: 60, lower: lower, upper: upper)
            let entries = times.map { AirPlayKeyframeIndexEntry(time: $0, byteOffset: Int64($0 * 1_000_000)) }
            return Planner.planHLS(
                configuration: config("/a.mkv", editRange: lower...upper), facts: ranged,
                keyframeIndex: { .init(entries: entries) }, fileSize: 60_000_000)
        }
        func assertCovers(_ windows: [AirPlaySegmentWindow], _ lower: Double, _ upper: Double, _ message: String) {
            XCTAssertEqual(windows.first?.start, lower, message)
            XCTAssertEqual(windows.last?.end, upper, message)
            XCTAssertTrue(zip(windows, windows.dropFirst()).allSatisfy { $0.end == $1.start }, message)
            XCTAssertEqual(windows.map(\.duration).reduce(0, +), upper - lower, accuracy: 1e-9, message)
        }
        let everyTwo = Array(stride(from: 0.0, to: 60, by: 2))

        // Aligned: copied from the keyframe at the start.
        let aligned = plan(lower: 10, upper: 40, keyframes: everyTwo)
        XCTAssertNotNil(aligned.copyVideo)
        assertCovers(aligned.windows, 10, 40, "aligned")
        assertCovers(aligned.keyframeWindows, 10, 40, "aligned I-frames")

        // Unaligned: the next keyframe is 4 s late, so nothing is copied.
        let unaligned = plan(lower: 10, upper: 40, keyframes: [0, 6, 14, 20, 26, 32, 38])
        XCTAssertNil(unaligned.copyVideo)
        XCTAssertTrue(unaligned.keyframeWindows.isEmpty)
        XCTAssertEqual(unaligned.encodedVideo.count, 3)
        assertCovers(unaligned.windows, 10, 40, "unaligned")

        // Millisecond rounding and an edit between frames lose nothing; two frames late does.
        for keyframe in [9.999, 10.001, 10.04] {
            let near = plan(lower: 10, upper: 40, keyframes: [0, 4, keyframe] + Array(stride(from: 16.0, to: 60, by: 6)))
            XCTAssertNotNil(near.copyVideo, "keyframe at \(keyframe)")
            assertCovers(near.windows, 10, 40, "keyframe at \(keyframe)")
        }
        XCTAssertNil(plan(lower: 10, upper: 40, keyframes: [0, 4, 10.084, 16, 22, 28, 34]).copyVideo)

        // Video starting after other streams: its first keyframe is earliest, and the timeline starts at zero.
        let delayed = plan(lower: 0, keyframes: everyTwo.map { $0 + 0.125 })
        XCTAssertNotNil(delayed.copyVideo)
        assertCovers(delayed.windows, 0, 60, "delayed video")

        let whole = plan(lower: 0, keyframes: everyTwo)
        XCTAssertNotNil(whole.copyVideo)
        assertCovers(whole.windows, 0, 60, "whole file")

        // A range too short for two keyframes is encoded, covering the range.
        let short = plan(lower: 10, upper: 11, keyframes: everyTwo)
        XCTAssertNil(short.copyVideo)
        assertCovers(short.windows, 10, 11, "short range")
    }

    /// Rates above 60 fps are divided down by the smallest whole number that fits, keeping fractional rates.
    func testFrameRateReduction() {
        let expected: [(Double, Double)] = [
            (23.976, 23.976), (25, 25), (29.97, 29.97), (50, 50), (59.94, 59.94), (60, 60),
            (100, 50), (119.88, 59.94), (120, 60), (144, 48), (240, 60), (300, 60),
        ]
        for (source, output) in expected {
            let rate = Planner.encodeRate(facts: facts(codec: "h264", fps: source), picture: VideoPictureAdjustments())
            XCTAssertEqual(rate.frameRate, output, accuracy: 1e-9, "\(source) fps")
            XCTAssertEqual(rate.reducesFrameRate, source > 60.5, "\(source) fps")
            XCTAssertLessThanOrEqual(rate.frameRate, Planner.maximumFrameRate)
        }
    }

    /// I-frame windows: each segment split evenly into parts of at most the keyframe interval.
    func testSubdividedWindows() {
        let windows = [AirPlaySegmentWindow(index: 0, start: 10, end: 16), AirPlaySegmentWindow(index: 1, start: 16, end: 17)]
        let parts = Planner.subdivided(windows, maximumDuration: 2)
        XCTAssertEqual(parts.map(\.index), [0, 1, 2, 3])
        XCTAssertEqual(parts.map(\.start), [10, 12, 14, 16])
        XCTAssertEqual(parts.map(\.end), [12, 14, 16, 17])
    }

    /// Audio renditions: the source's own when copyable, multichannel AAC for other surround
    /// formats, and stereo AAC always.
    func testAudioRenditions() {
        typealias Audio = AirPlaySourceFacts.Audio
        XCTAssertEqual(Planner.audioRenditions(for: Audio(codecName: "eac3", channels: 6)),
                       [.copy(codecName: "eac3", channels: 6, hasJointObjectCoding: false), .aac(channels: 2)])
        let atmos = Planner.audioRenditions(for: Audio(codecName: "eac3", channels: 6, hasJointObjectCoding: true))
        XCTAssertEqual(atmos.first?.channelsAttribute, "16/JOC")
        XCTAssertEqual(atmos.first?.groupID, "ec3-atmos")
        XCTAssertEqual(Planner.audioRenditions(for: Audio(codecName: "truehd", channels: 8)), [.aac(channels: 6), .aac(channels: 2)])
        XCTAssertEqual(Planner.audioRenditions(for: Audio(codecName: "aac", channels: 2)),
                       [.copy(codecName: "aac", channels: 2, hasJointObjectCoding: false)])
        XCTAssertEqual(Planner.audioRenditions(for: Audio(codecName: "aac", channels: 6)).map(\.groupID), ["aac-mc", "aac-stereo"])
        XCTAssertEqual(Planner.audioRenditions(for: Audio(codecName: "flac", channels: 2)), [.aac(channels: 2)])
        XCTAssertTrue(Planner.audioRenditions(for: nil).isEmpty)
        // Late-starting audio is re-encoded (AAC fills the gap with silence); copied, the first
        // segments would hold no samples (Apple's validator, 641084).
        XCTAssertEqual(Planner.audioRenditions(for: Audio(codecName: "ac3", channels: 6, startsLate: true)),
                       [.aac(channels: 6), .aac(channels: 2)])
    }

    func testEncodedVideoCodecTags() {
        XCTAssertEqual(Planner.encodedVideoCodecTag(codec: .hevc, width: 3840, height: 2160, frameRate: 24, bitDepth: 10), "hvc1.2.4.L150.B0")
        XCTAssertEqual(Planner.encodedVideoCodecTag(codec: .hevc, width: 3840, height: 2160, frameRate: 60, bitDepth: 10), "hvc1.2.4.L153.B0")
        XCTAssertEqual(Planner.encodedVideoCodecTag(codec: .hevc, width: 1920, height: 1080, frameRate: 24, bitDepth: 8), "hvc1.1.6.L120.B0")
        XCTAssertEqual(Planner.encodedVideoCodecTag(codec: .h264, width: 1920, height: 1080, frameRate: 24, bitDepth: 8), "avc1.640028")
        XCTAssertEqual(Planner.encodedVideoCodecTag(codec: .h264, width: 1920, height: 1080, frameRate: 60, bitDepth: 8), "avc1.64002A")
    }
}
