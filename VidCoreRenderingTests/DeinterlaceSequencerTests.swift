import CoreVideo
import XCTest
@testable import VidCoreEngine

/// Automatic deinterlacing from synthetic comb measurements: hard-telecined film must be
/// field-matched wherever its pattern starts; interlaced video with chance clean weaves never.
final class DeinterlaceSequencerTests: XCTestCase {
    private let buffer: CVPixelBuffer = {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        return buffer!
    }()

    private enum Kind { case clean, combedMatching, combedUnmatched }

    /// A 29.97 fps top-field-first frame. Combed frames measure 0.05; a matching one weaves
    /// cleanly (0.0002) with the previous bottom field, as 3:2 pulldown does.
    private func frame(_ index: Int, _ kind: Kind) -> VideoFrame {
        var frame = VideoFrame(pixelBuffer: buffer, presentationTime: Double(index) / 29.97, fieldOrder: .topFirst)
        frame.combing = switch kind {
        case .clean: CombMeasurement(current: 0.0005, previousBottom: 0.0005, previousTop: 0.0005)
        case .combedMatching: CombMeasurement(current: 0.05, previousBottom: 0.0002, previousTop: 0.04)
        case .combedUnmatched: CombMeasurement(current: 0.05, previousBottom: 0.04, previousTop: 0.04)
        }
        return frame
    }

    private func makeSequencer() -> DeinterlaceSequencer {
        var sequencer = DeinterlaceSequencer()
        sequencer.settings.mode = .automatic
        return sequencer
    }

    private func feed(_ sequencer: inout DeinterlaceSequencer, _ kinds: [Kind], from start: Int = 0) -> [DeinterlaceTreatment] {
        kinds.enumerated().map { index, kind in
            _ = sequencer.pictures(for: frame(start + index, kind), frameRate: 29.97)
            return sequencer.lastTreatment
        }
    }

    private func run(_ kinds: [Kind]) -> [DeinterlaceTreatment] {
        var sequencer = makeSequencer()
        return feed(&sequencer, kinds)
    }

    /// 50i: every frame combed; one in four happens to weave cleanly with its predecessor.
    private func interlaced(_ count: Int) -> [Kind] {
        (0..<count).map { $0 % 4 == 3 ? Kind.combedMatching : .combedUnmatched }
    }

    /// 3:2 pulldown: two of every five frames are combed and weave with their predecessor.
    private func telecine(cycles: Int) -> [Kind] {
        Array(repeating: [Kind.clean, .clean, .combedMatching, .combedMatching, .clean], count: cycles).flatMap { $0 }
    }

    private func matchedFraction(_ treatments: ArraySlice<DeinterlaceTreatment>, kinds: ArraySlice<Kind>) -> Double {
        let combed = zip(treatments, kinds).filter { $0.1 == .combedMatching }
        let matched = combed.filter { if case .fieldMatch = $0.0 { true } else { false } }
        return Double(matched.count) / Double(max(combed.count, 1))
    }

    func testHardTelecineStartingOnACombedFrameIsFieldMatched() {
        // The stream starts on the combed half: the first frame has nothing to weave with.
        let kinds = Array(telecine(cycles: 40).dropFirst(2))
        let treatments = run(kinds)
        XCTAssertEqual(matchedFraction(treatments[10...], kinds: kinds[10...]), 1,
                       "inverse telecine never engaged: \(treatments.prefix(30))")
    }

    func testHardTelecineResumesFieldMatchingAfterAnUnmatchedCombedFrame() {
        // One unmatched combed frame (a cut) may deinterlace for a while, but field matching must return.
        var kinds = telecine(cycles: 10) + [.combedUnmatched] + telecine(cycles: 30)
        kinds[0] = .clean
        let treatments = run(kinds)
        let tail = kinds.count - 50
        XCTAssertEqual(matchedFraction(treatments[tail...], kinds: kinds[tail...]), 1,
                       "inverse telecine stayed locked out after one unmatched combed frame")
    }

    func testInterlacedVideoWithChanceWeaveMatchesIsNeverFieldMatched() {
        let treatments = run(interlaced(120))
        XCTAssertTrue(treatments.allSatisfy { $0 == .deinterlace }, "interlaced frames were field-matched")
    }

    /// A seek drops the previous frame (`reset()`) but keeps cadence history; settled telecine
    /// must field-match from the first frame after the seek that has a predecessor.
    func testSeekIntoSettledTelecineKeepsFieldMatching() {
        var sequencer = makeSequencer()
        let settled = feed(&sequencer, telecine(cycles: 30))
        XCTAssertEqual(matchedFraction(settled[100...], kinds: telecine(cycles: 30)[100...]), 1, "telecine did not settle")
        sequencer.reset()
        let after = Array(telecine(cycles: 10).dropFirst(3))  // lands on the second combed frame
        let treatments = feed(&sequencer, after, from: 1_000)
        XCTAssertEqual(treatments[0], .deinterlace, "nothing to weave with straight after a seek")
        XCTAssertEqual(matchedFraction(treatments[1...], kinds: after[1...]), 1,
                       "field matching did not resume after the seek: \(treatments.prefix(12))")
    }

    /// Settled interlaced video stays deinterlaced after a seek: a reset must not make a chance weave
    /// look trustworthy.
    func testSeekIntoSettledInterlacedVideoNeverFieldMatches() {
        var sequencer = makeSequencer()
        _ = feed(&sequencer, interlaced(120))
        sequencer.reset()
        let after = Array(interlaced(40).dropFirst(3))  // lands on a chance-matching frame
        let treatments = feed(&sequencer, after, from: 1_000)
        XCTAssertTrue(treatments.allSatisfy { $0 == .deinterlace }, "interlaced frames field-matched after a seek")
    }

    /// Stills must reconstruct as playback does: chance weaves in interlaced video interpolate;
    /// settled telecine weaves.
    func testStillsAgreeWithPlaybackOnChanceWeaves() {
        var video = makeSequencer()
        _ = feed(&video, interlaced(120))
        let chance = video.still(frame(2_000, .combedMatching), previous: buffer)
        XCTAssertEqual(chance.deinterlace?.weavesPrevious, false, "a still of interlaced video was woven")
        XCTAssertNotNil(chance.deinterlace, "a still of interlaced video was not deinterlaced")

        var film = makeSequencer()
        _ = feed(&film, telecine(cycles: 30))
        let telecined = film.still(frame(2_000, .combedMatching), previous: buffer)
        XCTAssertEqual(telecined.deinterlace?.weavesPrevious, true, "a still of settled telecine was not woven")
    }

    /// A clean interlaced-flagged frame during the combing hold is interpolated in stills and
    /// playback alike; in settled telecine it is progressive both ways.
    func testStillsApplyTheCombingHoldToCleanFrames() {
        var video = makeSequencer()
        _ = feed(&video, interlaced(120))
        let clean = frame(2_000, .clean)
        XCTAssertNotNil(video.still(clean, previous: buffer).deinterlace, "a still dropped the hold")
        XCTAssertEqual(feed(&video, [.clean], from: 2_001), [.deinterlace], "playback dropped the hold")

        var film = makeSequencer()
        _ = feed(&film, telecine(cycles: 30))
        XCTAssertNil(film.still(clean, previous: buffer).deinterlace, "a clean still of settled telecine was deinterlaced")
        XCTAssertEqual(feed(&film, [.clean], from: 2_001), [.progressive])
    }
}
