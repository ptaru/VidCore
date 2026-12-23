import MediaCore
import XCTest

final class SynchronisedLyricsTests: XCTestCase {
    func testLookupRequiresTagsAndEncodesSpecialCharacters() throws {
        XCTAssertNil(LyricsTrack(tags: ["TITLE": "Track"], duration: 80))
        XCTAssertNil(LyricsTrack(tags: ["TITLE": "Track", "ARTIST": " "], duration: 80))
        let track = try XCTUnwrap(LyricsTrack(tags: ["TITLE": "A+B & C", "ARTIST": "Test"], duration: 80))
        let url = try XCTUnwrap(track.lookupURL)
        XCTAssertTrue(url.absoluteString.contains("A%2BB%20%26%20C"))
        XCTAssertFalse(url.absoluteString.contains("album_name"))
    }

    func testMatching() throws {
        let track = try XCTUnwrap(LyricsTrack(tags: ["TITLE": "Track", "ARTIST": "Test"], duration: 80))
        let record = #"{"trackName":"track","artistName":"Test","duration":81,"instrumental":false,"syncedLyrics":"[00:02]Start"}"#
        XCTAssertNotNil(track.lyrics(from: Data(record.utf8)))
        for (value, replacement) in [("81", "83"), ("Test", "Other"), ("track\"", "different\""),
                                     ("false", "true"), ("syncedLyrics", "plainLyrics")] {
            XCTAssertNil(track.lyrics(from: Data(record.replacingOccurrences(of: value, with: replacement).utf8)))
        }
    }

    func testAutomaticMatchToleratesCreditSpellingsButNotOtherSongs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tags = ["TITLE": "Song", "ARTIST": " First, Soumya", "ALBUM": "Film (2005)", "ALBUM_ARTIST": "M.M. Composer",
                    "GENRE": "Soundtrack - Telugu"]
        let track = try XCTUnwrap(LyricsTrack(tags: tags, duration: 200))
        func record(title: String = "Song", _ artist: String, album: String = "Other", _ duration: String = "200",
                    _ line: String = "గిచ్చి") -> Data {
            Data(#"[{"trackName":"\#(title)","artistName":"\#(artist)","albumName":"\#(album)","duration":\#(duration),"instrumental":false,"syncedLyrics":"[00:01]\#(line)"}]"#.utf8)
        }
        // One shared singer, the album artist, or the album is enough.
        XCTAssertNotNil(track.bestMatch(from: [record("First, Sowmya")]))
        XCTAssertNotNil(track.bestMatch(from: [record("M. M. Composer")]))
        XCTAssertNotNil(track.bestMatch(from: [record("Someone", album: "Film (Original Motion Picture Soundtrack)")]))
        XCTAssertNotNil(track.bestMatch(from: [record(title: "Song (From \\\"Film\\\")", "First")]))
        XCTAssertNil(track.bestMatch(from: [record("Someone")]))
        // A matching artist allows slightly more difference in length than the album alone.
        XCTAssertNotNil(track.bestMatch(from: [record("First", "202.5")]))
        XCTAssertNil(track.bestMatch(from: [record("Someone", album: "Film", "202.5")]))
        XCTAssertNil(track.bestMatch(from: [record("First", "203")]))
        XCTAssertNil(track.bestMatch(from: [record("First", "null")]))
        XCTAssertNil(track.bestMatch(from: [record(title: "Song (Live)", "First")]))
        // A dubbed version is rejected; a romanised one is kept only until the real script turns up.
        XCTAssertNil(track.bestMatch(from: [record("First", "200", "प्यारी")]))
        let latin = record("First", "200", "gicchi")
        XCTAssertEqual(track.bestMatch(from: [latin])?.isExpectedScript, false)
        let best = track.bestMatch(from: [latin, record("First", "201")], cachingIn: directory)
        XCTAssertEqual(best?.lyrics.lines.first?.text, "గిచ్చి")
        XCTAssertEqual(track.cachedLyrics(in: directory)?.lines.first?.text, "గిచ్చి")
        // Placeholder credits don't connect two songs.
        let chorus = try XCTUnwrap(LyricsTrack(tags: ["TITLE": "Song", "ARTIST": "First, Chorus"], duration: 200))
        XCTAssertNil(chorus.bestMatch(from: [record("Second, Chorus")]))
    }

    func testSearchCleansDownloadClutterButKeepsRealTitles() throws {
        func title(_ value: String, artist: String = "Singer", extra: [String: String] = [:]) throws -> String? {
            let tags = ["TITLE": value, "ARTIST": artist].merging(extra) { $1 }
            let url = try XCTUnwrap(LyricsTrack(tags: tags, duration: 80)?.searchURLs.first)
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "track_name" }?.value
        }
        XCTAssertEqual(try title("Night Drive :: freetunes.net"), "Night Drive")
        XCTAssertEqual(try title("Night Drive | Example Uploads", extra: ["PUBLISHER": "Example Uploads"]), "Night Drive")
        XCTAssertEqual(try title("Singer - Night Drive (Official Music Video) [320kbps]"), "Night Drive")
        XCTAssertEqual(try title("Mr. Night Drive"), "Mr. Night Drive")
        XCTAssertEqual(try title("Night Drive (Live at the Hall)"), "Night Drive (Live at the Hall)")
        XCTAssertEqual(try title("www.example.com"), "www.example.com")
    }

    func testSearchTriesEachArtistAndRanksCreditedCloseResults() throws {
        let track = try XCTUnwrap(LyricsTrack(tags: ["TITLE": "Song", "ARTIST": "First, Second"], duration: 200))
        let queries = track.searchURLs.compactMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.query }
        XCTAssertEqual(queries, ["track_name=Song&artist_name=First, Second", "track_name=Song&artist_name=First",
                                 "track_name=Song&artist_name=Second", "q=Song"])
        func record(_ id: Int, _ artist: String, _ duration: Int, _ line: String) -> String {
            #"{"id":\#(id),"trackName":"Song","artistName":"\#(artist)","duration":\#(duration),"instrumental":false,"syncedLyrics":"[00:01]\#(line)"}"#
        }
        let first = Data("[\(record(1, "Other", 201, "a")),\(record(2, "Second, Third", 203, "b"))]".utf8)
        let second = Data("[\(record(2, "Second, Third", 203, "b")),\(record(3, "First", 290, "c"))]".utf8)
        XCTAssertEqual(track.candidates(from: [first, second]).map(\.id), [2, 1, 3])
    }

    func testTypedSearchRanksByLengthAlone() throws {
        XCTAssertNil(LyricsCandidate.searchURL(for: "  \n"))
        XCTAssertEqual(LyricsCandidate.searchURL(for: " a+b గురు ")?.absoluteString,
                       "https://lrclib.net/api/search?q=a%2Bb%20%E0%B0%97%E0%B1%81%E0%B0%B0%E0%B1%81")
        func record(_ id: Int, _ duration: String, _ line: String) -> String {
            #"{"id":\#(id),"trackName":"T\#(id)","artistName":"A","duration":\#(duration),"instrumental":false,"syncedLyrics":"[00:01]\#(line)"}"#
        }
        let data = Data("[\(record(1, "null", "a")),\(record(2, "260", "b")),\(record(3, "201", "c")),\(record(4, "190", "d")),\(record(5, "230", "c"))]".utf8)
        // Identical lyrics appear once, at their closest length.
        XCTAssertEqual(LyricsCandidate.results(from: data, closestTo: 200).map(\.id), [3, 4, 2, 1])
    }

    func testLanguageTagRanksLyricsInItsScriptFirst() throws {
        let tags = ["TITLE": "Song", "ARTIST": "Singer", "GENRE": "Telugu"]
        let track = try XCTUnwrap(LyricsTrack(tags: tags, duration: 200))
        func record(_ id: Int, _ line: String) -> String {
            #"{"id":\#(id),"trackName":"Song","artistName":"Singer","duration":200,"instrumental":false,"syncedLyrics":"[00:01]\#(line)"}"#
        }
        let data = Data("[\(record(1, "प्यारी आ गई")),\(record(2, "యారీ ఆగ Why?"))]".utf8)
        let candidates = track.candidates(from: data)
        XCTAssertEqual(candidates.map(\.id), [2, 1])
        XCTAssertTrue(track.isSatisfied(by: candidates))
        XCTAssertFalse(track.isSatisfied(by: Array(candidates.dropFirst())))
        // Without a language, close results never cut the broader searches short.
        let plain = try XCTUnwrap(LyricsTrack(tags: ["TITLE": "Song", "ARTIST": "Singer", "GENRE": "Pop"], duration: 200))
        XCTAssertFalse(plain.isSatisfied(by: plain.candidates(from: data)))
    }

    func testTimingRepeatsGapsAndBackwardSeek() throws {
        let lyrics = try XCTUnwrap(SynchronisedLyrics(lrc: """
        [ar:Example]
        [00:02.50][01:01.500]Again
        [00:05]
        [00:65]Invalid
        [offset:+500]
        """))
        XCTAssertEqual(lyrics.lines.map(\.time), [2, 4.5, 61])
        XCTAssertNil(lyrics.activeIndex(at: 1.99))
        XCTAssertEqual(lyrics.activeIndex(at: 61), 2)
        XCTAssertEqual(lyrics.activeIndex(at: 2), 0)
        XCTAssertEqual(lyrics.activeIndex(at: 5), 1)
        XCTAssertEqual(lyrics.lines[1].text, "")
        XCTAssertNil(SynchronisedLyrics(lrc: "[00:00]\nUntimed"))
    }

    func testCompressedLyricsCache() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tags = ["TITLE": "Track", "ARTIST": "Singer", "ALBUM": "Live"]
        let track = try XCTUnwrap(LyricsTrack(tags: tags, duration: 80))
        let record = #"{"trackName":"Track","artistName":"Singer","duration":82.7,"instrumental":false,"syncedLyrics":"[00:02]Start","plainLyrics":"unused"}"#
        XCTAssertNil(track.cachedLyrics(in: directory))
        XCTAssertNotNil(track.lyrics(from: Data(record.utf8), cachingIn: directory))
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(file.pathExtension, "lzfse")
        XCTAssertFalse(file.lastPathComponent.contains("Singer"))
        let data = try Data(contentsOf: file)
        let json = try (data as NSData).decompressed(using: .lzfse) as Data
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("plainLyrics"))
        let replay = try XCTUnwrap(LyricsTrack(tags: tags, duration: 80.1))
        XCTAssertEqual(replay.cachedLyrics(in: directory)?.lines.first?.text, "Start")
        // The same rounded lookup URL must still pass the duration tolerance.
        XCTAssertNil(LyricsTrack(tags: tags, duration: 79.6)?.cachedLyrics(in: directory))
        var other = tags
        other["ALBUM"] = "Studio"
        XCTAssertNil(LyricsTrack(tags: other, duration: 80)?.cachedLyrics(in: directory))
        try Data("corrupt".utf8).write(to: file)
        XCTAssertNil(track.cachedLyrics(in: directory))
        XCTAssertNotNil(track.lyrics(from: Data(record.utf8), cachingIn: directory))
        XCTAssertNotNil(track.cachedLyrics(in: directory))
    }

    func testRejectedLyricsAreNotCached() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = try XCTUnwrap(LyricsTrack(tags: ["TITLE": "Track", "ARTIST": "Singer"], duration: 80))
        let record = #"{"trackName":"Track","artistName":"Singer","duration":80,"instrumental":false,"syncedLyrics":"Untimed"}"#
        XCTAssertNil(track.lyrics(from: Data(record.utf8), cachingIn: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}

extension SynchronisedLyricsTests {
    func testSYLTWordsAndLineBreaks() throws {
        var frame = Data([3, 101, 110, 103, 2, 1, 0])
        for (text, stamp) in [("Hello", 500), (" world", 750), ("\nNext", 2000)] {
            frame.append(contentsOf: text.utf8)
            frame.append(contentsOf: [0, 0, 0, UInt8(stamp >> 8), UInt8(stamp & 255)])
        }
        let song = try XCTUnwrap(SynchronisedLyrics(sylt: frame))
        XCTAssertEqual(song.lines.map(\.text), ["Hello world", "Next"])
        XCTAssertEqual(song.lines.first?.words.map(\.time), [0.5, 0.75])
        XCTAssertEqual(song.lines.last?.time, 2)
        XCTAssertNil(SynchronisedLyrics(sylt: frame.dropLast()))
        frame[5] = 5 // Chords
        XCTAssertNil(SynchronisedLyrics(sylt: frame))
    }

    func testSYLTUTF16AndMPEGFrameUnits() throws {
        var frame = Data([1, 101, 110, 103, 1, 1, 0xff, 0xfe, 0, 0])
        frame.append(try XCTUnwrap("音楽".data(using: .utf16LittleEndian)))
        frame.append(contentsOf: [0, 0, 0, 0, 0, 10])
        XCTAssertNil(SynchronisedLyrics(sylt: frame))
        let song = try XCTUnwrap(SynchronisedLyrics(sylt: frame, mpegFrameDuration: 1152.0 / 48000))
        XCTAssertEqual(song.lines.first?.text, "音楽")
        XCTAssertEqual(song.lines.first?.time, 0.24)
    }
}
