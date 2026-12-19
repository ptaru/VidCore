import MediaCore
import XCTest

final class TranscriptCuesTests: XCTestCase {
    /// Words spaced `step` seconds apart from `start`, each lasting `length`.
    private func words(_ text: String, start: Double = 0, step: Double = 0.3, length: Double = 0.25) -> [TranscribedWord] {
        text.split(separator: " ").enumerated().map { index, word in
            let begin = start + Double(index) * step
            return TranscribedWord(text: String(word), start: begin, end: begin + length)
        }
    }

    func testSentenceEndsCueOnceLongEnough() {
        let cues = TranscriptCueBuilder().cues(from: words("Get the police here. Right now please."))
        XCTAssertEqual(cues.map { $0.lines.joined(separator: " ") }, ["Get the police here.", "Right now please."])
    }

    func testShortSentenceStaysWithNext() {
        let cues = TranscriptCueBuilder().cues(from: words("Yes. I will go there."))
        XCTAssertEqual(cues.count, 1)
    }

    func testPauseStartsNewCue() {
        let cues = TranscriptCueBuilder().cues(from: words("look out") + words("over there", start: 3))
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[1].start, 3, accuracy: 1e-9)
    }

    func testLongTextWrapsToTwoBalancedLines() {
        let text = "We need an eight hundred metre radius perimeter around the whole site"
        let cues = TranscriptCueBuilder().cues(from: words(text))
        for cue in cues {
            XCTAssertLessThanOrEqual(cue.lines.count, 2)
            for line in cue.lines { XCTAssertLessThanOrEqual(line.count, 42) }
        }
        XCTAssertEqual(cues.flatMap(\.lines).joined(separator: " "), text)
    }

    func testCueNeverExceedsTwoLines() {
        let text = Array(repeating: "word", count: 60).joined(separator: " ")
        let cues = TranscriptCueBuilder().cues(from: words(text, step: 0.1, length: 0.08))
        XCTAssertGreaterThan(cues.count, 1)
        for cue in cues { XCTAssertLessThanOrEqual(cue.lines.joined(separator: " ").count, 84) }
    }

    func testDurationCappedAndReadableWithoutOverlap() {
        let cues = TranscriptCueBuilder().cues(
            from: words("Hello there, everyone.", step: 0.15, length: 0.1)
                + words("Are you coming with us tonight?", start: 0.6))
        guard cues.count == 2 else { return XCTFail("expected two cues, got \(cues.count)") }
        XCTAssertLessThanOrEqual(cues[0].end, cues[1].start - 0.08 + 1e-9)
        let slow = TranscriptCueBuilder().cues(from: words("one two three four five six seven", step: 1.5, length: 1.4))
        for cue in slow { XCTAssertLessThanOrEqual(cue.end - cue.start, 7 + 1e-9) }
    }

    func testShortCueHeldForMinimumDuration() {
        let cues = TranscriptCueBuilder().cues(from: [TranscribedWord(text: "Go!", start: 10, end: 10.2)])
        XCTAssertEqual(cues[0].end - cues[0].start, 1, accuracy: 1e-9)
    }

    func testPunctuationTokensJoinPreviousWord() {
        let input = [
            TranscribedWord(text: " Hello", start: 0, end: 0.3),
            TranscribedWord(text: ",", start: 0.3, end: 0.3),
            TranscribedWord(text: "world", start: 0.4, end: 0.7),
            TranscribedWord(text: "?", start: 0.7, end: 0.7),
        ]
        XCTAssertEqual(TranscriptCueBuilder().cues(from: input).first?.lines, ["Hello, world?"])
    }

    func testTimeOffsetShiftsCues() {
        var builder = TranscriptCueBuilder()
        builder.timeOffset = 0.15
        let cues = builder.cues(from: words("hello there", start: 2))
        XCTAssertEqual(cues[0].start, 2.15, accuracy: 1e-9)
    }

    func testSRTFormatting() {
        let srt = TranscriptCueBuilder.srt([TranscriptCue(start: 3661.5, end: 3663.25, lines: ["One", "Two"])])
        XCTAssertEqual(srt, "1\n01:01:01,500 --> 01:01:03,250\nOne\nTwo\n\n")
    }

    func testQuietestCutFindsSilence() {
        // 10 s of loud envelope at 0.1 s hops, with a quiet stretch at 6.0–6.5 s.
        var envelope = [Float](repeating: 1, count: 100)
        for i in 60..<65 { envelope[i] = 0.01 }
        let cut = SpeechPiecePlanner.quietestCut(envelope: envelope, origin: 100, hop: 0.1, from: 102, to: 109)
        XCTAssertEqual(cut, 106.2, accuracy: 0.11)
    }

    func testQuietestCutFallsBackToEnd() {
        XCTAssertEqual(SpeechPiecePlanner.quietestCut(envelope: [], origin: 0, hop: 0.1, from: 1, to: 2), 2)
    }
}
