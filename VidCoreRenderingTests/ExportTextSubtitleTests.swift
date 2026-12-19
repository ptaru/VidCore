import Foundation
import Testing
@testable import VidCoreEngine

@Suite("Export text subtitles")
struct ExportTextSubtitleTests {
    private let source: ExportSource = {
        var source = ExportSource(
            width: 1920, height: 1080, frameRate: 24, duration: 600, colorPrimaries: 1, colorTransfer: 1,
            colorSpace: 1, videoStreamIndex: 0, videoCodecName: "hevc",
            audio: [.init(streamIndex: 1, codecName: "eac3")])
        source.subtitles = [
            .init(streamIndex: 2, codecName: "srt"),
            .init(streamIndex: 3, codecName: "pgssub", isBitmapSubtitle: true),
        ]
        return source
    }()

    private func problems(_ settings: ExportSettings) -> [ExportProblem] {
        settings.problems(for: source) { _, _ in true }
    }

    @Test("Cues are clipped to the range and moved to the output's time zero")
    func clipsAndShifts() {
        let track = ExportTextTrack(language: "eng", title: "English (Generated)", cues: [
            .init(start: 5, end: 9, text: "Before and into the range"),
            .init(start: 12, end: 14, text: "Inside"),
            .init(start: 19.98, end: 25, text: "Too little inside"),
            .init(start: 30, end: 31, text: "After"),
        ])
        let cues = track.cues(in: 8...20, origin: 7.5)
        #expect(cues == [
            .init(start: 0.5, end: 1.5, text: "Before and into the range"),
            .init(start: 4.5, end: 6.5, text: "Inside"),
        ])
    }

    @Test("Recognised pictures without an end last until the next, at most seven seconds")
    func recognisedEnds() {
        let cues = ExportTextTrack.cues(from: [
            SubtitleSearchCue(id: 1, startTime: 10, endTime: nil, text: "B"),
            SubtitleSearchCue(id: 0, startTime: 2, endTime: nil, text: "A"),
            SubtitleSearchCue(id: 2, startTime: 30, endTime: 32, text: "C"),
        ])
        #expect(cues.map(\.text) == ["A", "B", "C"])
        #expect(cues.map(\.end) == [9, 17, 32])
    }

    @Test("Settings check the tracks text subtitles come from")
    func problemsName() {
        var settings = ExportSettings()
        settings.container = .mkv
        settings.textSubtitles = [.init(.recognised(subtitleStreamIndex: 3))]
        #expect(problems(settings).isEmpty)

        settings.textSubtitles = [.init(.recognised(subtitleStreamIndex: 2)), .init(.speech(audioStreamIndex: 5))]
        let found = problems(settings)
        #expect(found.contains(.noBitmapSubtitleToRecognise(2)))
        #expect(found.contains(.noSuchAudioForSpeech(5)))

        settings.textSubtitles = [.init(.speech(audioStreamIndex: 1))]
        settings.container = .gif
        #expect(problems(settings).contains(.gifHasNoSubtitles))
    }
}
