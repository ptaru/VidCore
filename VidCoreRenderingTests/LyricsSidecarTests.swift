import Foundation
import MediaCore
import XCTest
@testable import VidCore

final class LyricsSidecarTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var audio: URL { directory.appendingPathComponent("Test.song.mp3") }
    private var yaml: URL { directory.appendingPathComponent("Test.song.lyricsfile.yaml") }
    private let header = """
    version: '1.0'
    metadata: {title: 'Test Song', artist: 'Artist'}
    """ + "\n"

    @MainActor
    func testDelayIsRememberedForEachSetOfLyrics() throws {
        let suite = "LyricsDelay-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func source(_ name: String, _ line: String) throws -> LyricsSource {
            let song = try XCTUnwrap(SynchronisedLyrics(lrc: "[00:01]" + line))
            return .file(URL(fileURLWithPath: "/" + name), song: .timed(song))
        }
        let lyrics = PlaybackLyrics(delays: LyricsDelayStore(defaults: defaults))
        lyrics.select(try source("a.lrc", "One"))
        for _ in 0..<3 { lyrics.setDelay(lyrics.delay + 0.1) }
        XCTAssertEqual(lyrics.delay, 0.3)
        lyrics.select(try source("b.lrc", "Two"))
        XCTAssertEqual(lyrics.delay, 0)

        // The same words are recognised in a later session, wherever they come from.
        let later = PlaybackLyrics(delays: LyricsDelayStore(defaults: defaults))
        later.select(try source("moved.lrc", "One"))
        XCTAssertEqual(later.delay, 0.3)
        later.setDelay(0)
        later.select(.file(URL(fileURLWithPath: "/plain"), song: .plain("One")))
        XCTAssertFalse(later.canDelay)
        later.setDelay(1)
        XCTAssertEqual(later.delay, 0)
        later.select(try source("a.lrc", "One"))
        XCTAssertEqual(later.delay, 0)
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: audio)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testSiblingPriorityAndFallback() throws {
        let lrc = directory.appendingPathComponent("Test.song.lrc")
        try "\u{feff}[00:01.50][00:08]Again\n[offset:+500]".write(to: lrc, atomically: true, encoding: .utf8)
        guard case .timed(let synced) = LyricsSidecar.sources(for: audio).first?.song else { return XCTFail("Missing LRC") }
        XCTAssertEqual(synced.lines.map(\.time), [1, 7.5])
        try (header + "plain: |\n  One\n\n  Two\n").write(to: yaml, atomically: true, encoding: .utf8)
        guard case .plain(let text) = LyricsSidecar.sources(for: audio).first?.song else { return XCTFail("Missing plain lyrics") }
        XCTAssertEqual(text, "One\n\nTwo\n")
        try "version: '2.0'".write(to: yaml, atomically: true, encoding: .utf8)
        guard case .timed = LyricsSidecar.sources(for: audio).first?.song else { return XCTFail("Missing fallback") }
        XCTAssertTrue(LyricsSidecar.sources(for: URL(string: "https://example.org/Test.song.mp3")!).isEmpty)
    }

    func testSubtitleSidecars() throws {
        let srt = directory.appendingPathComponent("Test.song.en.srt")
        try "1\r\n00:00:01,000 --> 00:00:03,500\r\n<i>First</i> line\r\nsecond &amp; more\r\n\r\n2\r\n00:00:05,000 --> 00:00:06,000\r\nNext\r\n"
            .write(to: srt, atomically: true, encoding: .utf8)
        guard case .timed(let song) = LyricsSidecar.sources(for: audio).first?.song else { return XCTFail("Missing SRT") }
        XCTAssertEqual(song.lines.map(\.text), ["First line\nsecond & more", "Next"])
        XCTAssertEqual(song.activeLines(at: 2), [0])
        XCTAssertEqual(song.activeLines(at: 4), [])

        let vtt = directory.appendingPathComponent("Test.song.vtt")
        try "WEBVTT\n\nNOTE hidden\n\n00:01.000 --> 00:02.000 align:start\n<v Singer>Hello\n"
            .write(to: vtt, atomically: true, encoding: .utf8)
        let sources = LyricsSidecar.sources(for: audio)
        XCTAssertEqual(sources.count, 2)
        guard case .timed(let web) = sources.first?.song else { return XCTFail("Exact name should win") }
        XCTAssertEqual(web.lines.map(\.text), ["Hello"])
        XCTAssertEqual(web.lines.first?.end, 2)
    }

    func testASSKaraokeAndStyles() throws {
        let ass = directory.appendingPathComponent("Test.song.ass")
        try """
        [Script Info]
        Title: Test
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:04.00,Lyrics,,0,0,0,,{\\kf50}Hel{\\k50}lo {\\k100}world,\\Nagain
        Dialogue: 0,0:00:05.00,0:00:06.00,Lyrics,,0,0,0,,{\\an8}Plain
        Dialogue: 0,0:00:00.00,0:00:09.00,Sign,,0,0,0,,{\\pos(10,10)}Shop sign
        """.write(to: ass, atomically: true, encoding: .utf8)
        guard case .timed(let song) = LyricsSidecar.read(ass) else { return XCTFail("Missing ASS") }
        XCTAssertEqual(song.lines.map(\.text), ["Hello world,\nagain", "Plain"])
        let words = try XCTUnwrap(song.lines.first?.words)
        XCTAssertEqual(words.map(\.text), ["Hel", "lo ", "world,\nagain"])
        XCTAssertEqual(words.map(\.time), [1, 1.5, 2])
        XCTAssertEqual(words.last?.end, 4)
        XCTAssertTrue(song.lines.last?.words.isEmpty ?? false)
    }

    func testWordsAndOverlappingLines() throws {
        let text = header + """
        lines:
          - {text: No, start_ms: 2000, end_ms: 4000}
          - text: Hello world
            start_ms: 1000
            end_ms: 3000
            words:
              - {text: 'Hello ', start_ms: 1000, end_ms: 1500}
              - {text: world, start_ms: 1500}
        plain: Fallback
        """
        try text.write(to: yaml, atomically: true, encoding: .utf8)
        guard case .timed(let song) = LyricsSidecar.read(yaml) else { return XCTFail("Missing timed lyrics") }
        XCTAssertEqual(song.lines.last?.text, "No")
        XCTAssertEqual(song.lines.first?.words.map(\.time), [1, 1.5])
        XCTAssertEqual(song.lines.first?.words.first?.text, "Hello ")
        XCTAssertEqual(song.activeLines(at: 2), [0, 1])
        XCTAssertEqual(song.activeLines(at: 3), [1])
        XCTAssertEqual(song.activeLines(at: 4), [])
    }

    func testInstrumentalAndInvalidDocuments() throws {
        let instrumental = "version: '1.0'\nmetadata: {title: Song, artist: Artist, instrumental: true}\n"
        try instrumental.write(to: yaml, atomically: true, encoding: .utf8)
        guard case .instrumental = LyricsSidecar.read(yaml) else { return XCTFail("Missing instrumental flag") }
        for text in [
            instrumental + "plain: Words",
            header + "plain: !custom Words",
            header + "plain: Words\nplain: Duplicate",
            header + "lines: [{text: Words, start_ms: -1}]",
            header + "lines: [{text: Words, start_ms: 12, end_ms: 11}]",
            header + "plain: Words\n---\nplain: More",
            header.replacingOccurrences(of: "'1.0'", with: "1.0") + "plain: Words",
            header.replacingOccurrences(of: "1.0", with: "2.0") + "plain: Words"
        ] {
            try text.write(to: yaml, atomically: true, encoding: .utf8)
            XCTAssertNil(LyricsSidecar.read(yaml), text)
        }
    }
}

extension LyricsSidecarTests {
    func testEmbeddedID3AndSidecarPriority() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "audio-cover", withExtension: "mp3"))
        let source = try Data(contentsOf: fixture)
        let tagSize = source[6..<10].reduce(0) { ($0 << 7) + Int($1) }
        let packets = source.dropFirst(10 + tagSize)
        // Replace the fixture's ID3 tag with short ID3v2.3 frames.
        func frame(_ name: String, _ payload: Data) -> Data {
            Data(name.utf8) + Data([0, 0, 0, UInt8(payload.count), 0, 0]) + payload
        }
        func write(_ frames: Data) throws {
            let header = Data("ID3".utf8) + Data([3, 0, 0, 0, 0, 0, UInt8(frames.count)])
            try (header + frames + packets).write(to: audio, options: .atomic)
        }
        let uslt = frame("USLT", Data("\0eng\0Plain words".utf8))
        try write(uslt)
        guard case .plain(let plain) = await SongLyrics.sources(for: audio, tags: [:]).first?.song
        else { return XCTFail("Missing USLT") }
        XCTAssertEqual(plain, "Plain words")

        let sylt = frame("SYLT", Data([0, 101, 110, 103, 2, 1, 0]) + Data("Timed".utf8) + Data([0, 0, 0, 3, 232]))
        try write(uslt + sylt)
        guard case .timed(let embedded) = await SongLyrics.sources(for: audio, tags: [:]).first?.song
        else { return XCTFail("SYLT should win over USLT") }
        XCTAssertEqual(embedded.lines.first?.text, "Timed")
        XCTAssertEqual(embedded.lines.first?.time, 1)

        try "[00:02]Local".write(to: audio.deletingPathExtension().appendingPathExtension("lrc"),
                                atomically: true, encoding: .utf8)
        let sources = await SongLyrics.sources(for: audio, tags: ["LYRICS-ENG": "Plain words"])
        XCTAssertEqual(sources.map(\.title), ["Test.song.lrc", "Embedded · SYLT", "Embedded · USLT"])
        guard case .timed(let local) = sources.first?.song
        else { return XCTFail("Missing sidecar") }
        XCTAssertEqual(local.lines.first?.text, "Local")
    }

    func testEmbeddedTextTagsWithoutOpeningStream() async {
        let url = URL(string: "https://example.org/song")!
        let tags = ["LYRICS": "Plain", "LYRICS-ENG": "[00:02]Timed"]
        guard case .timed(let lyrics) = await SongLyrics.sources(for: url, tags: tags).first?.song
        else { return XCTFail("Missing embedded LRC") }
        XCTAssertEqual(lyrics.lines.first?.text, "Timed")
        let empty = await SongLyrics.sources(for: url, tags: ["LYRICS": "   "])
        XCTAssertTrue(empty.isEmpty)
    }
}

extension LyricsSidecarTests {
    @MainActor
    func testLyricsSelectionAndTrackChange() throws {
        let lyrics = PlaybackLyrics()
        let sidecar = LyricsSource.file(yaml, song: .plain("Local"))
        let embedded = LyricsSource(id: .embedded(0), title: "Embedded", song: .plain("Embedded"))
        lyrics.discovered([sidecar, embedded])
        XCTAssertEqual(lyrics.selected, sidecar.id)
        lyrics.manualLookup = UUID()
        let previous = lyrics.selected
        lyrics.show(embedded.id)
        lyrics.addOnline(try XCTUnwrap(SynchronisedLyrics(lrc: "[00:01]Online")), replacing: previous)
        XCTAssertEqual(lyrics.selected, embedded.id)
        XCTAssertEqual(lyrics.sources.map(\.id), [sidecar.id, embedded.id, .online])
        lyrics.show(.online)
        XCTAssertTrue(lyrics.visible)
        lyrics.reset(for: nil)
        XCTAssertTrue(lyrics.sources.isEmpty)
        XCTAssertNil(lyrics.song)
        XCTAssertNil(lyrics.manualLookup)
    }

    @MainActor
    func testImportWhileDiscoveringLyrics() {
        let lyrics = PlaybackLyrics()
        let imported = LyricsSource.file(yaml, song: .plain("Imported"))
        lyrics.select(imported)
        lyrics.discovered([.init(id: .embedded(0), title: "Embedded", song: .plain("Other")), imported])
        XCTAssertEqual(lyrics.selected, imported.id)
        XCTAssertEqual(lyrics.sources.count, 2)
        lyrics.select(.file(yaml, song: .plain("Updated")))
        XCTAssertEqual(lyrics.sources.count, 2)
        guard case .plain("Updated") = lyrics.song else { return XCTFail("Expected replacement") }
    }
}
