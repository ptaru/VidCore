import MediaCore
import XCTest

final class PlaylistTests: XCTestCase {
    private let playlistURL = URL(fileURLWithPath: "/Volumes/Media/Shows/list.m3u8")

    private func parse(_ text: String, _ format: PlaylistDocument.Format, bom: Bool = false) -> PlaylistDocument {
        var data = Data(text.utf8)
        if bom { data.insert(contentsOf: [0xEF, 0xBB, 0xBF], at: 0) }
        return PlaylistDocument.parse(data, format: format, fileURL: playlistURL)
    }

    func testExtendedM3UReadsTitlesDurationsAndResolvesPaths() {
        let doc = parse("""
            #EXTM3U\r
            #PLAYLIST:Season 1\r
            #EXTINF:2592,The Expanse S01E04\r
            Season 1/E04.mkv\r
            #EXTINF:-1,\r
            /Users/me/Movies/a b.mp4\r
            file:///Users/me/Movies/c%20d.mov\r
            https://example.com/stream.m3u8\r
            C:\\Videos\\x.mkv\r
            ..\\Films\\y.mkv\r
            """, .m3u, bom: true)
        XCTAssertEqual(doc.name, "Season 1")
        XCTAssertEqual(doc.entries.map(\.location.path), [
            "/Volumes/Media/Shows/Season 1/E04.mkv",
            "/Users/me/Movies/a b.mp4",
            "/Users/me/Movies/c d.mov",
            "/Volumes/Media/Films/y.mkv",
        ])
        XCTAssertEqual(doc.entries[0].title, "The Expanse S01E04")
        XCTAssertEqual(doc.entries[0].duration, 2592)
        XCTAssertNil(doc.entries[1].title)
        XCTAssertNil(doc.entries[1].duration)
        XCTAssertNil(doc.entries[2].title, "EXTINF applies to the next entry only")
    }

    func testM3U8RoundTripKeepsBookmarksAndRelativePaths() {
        let bookmark = Data([1, 2, 3, 250])
        let doc = PlaylistDocument(name: "Mine", entries: [
            PlaylistEntry(location: URL(fileURLWithPath: "/Volumes/Media/Shows/Season 1/E01.mkv"),
                          title: "Pilot", duration: 2700.4, bookmark: bookmark),
            PlaylistEntry(location: URL(fileURLWithPath: "/Volumes/Media/Films/F.mkv")),
            PlaylistEntry(location: URL(fileURLWithPath: "/Users/me/x.mp4")),
        ])
        let text = doc.m3u8(fileURL: playlistURL)
        XCTAssertTrue(text.hasPrefix("#EXTM3U\n#PLAYLIST:Mine\n#EXTINF:2700,Pilot\n#VIDCORE-BOOKMARK:AQID+g==\nSeason 1/E01.mkv\n"))
        XCTAssertTrue(text.contains("\n../Films/F.mkv\n"))
        XCTAssertTrue(text.contains("\n/Users/me/x.mp4\n"), "Only the root in common: absolute")
        let back = parse(text, .m3u)
        XCTAssertEqual(back.name, "Mine")
        XCTAssertEqual(back.entries.map(\.location), doc.entries.map(\.location))
        XCTAssertEqual(back.entries[0].bookmark, bookmark)
        XCTAssertNil(back.entries[1].bookmark)
        XCTAssertEqual(back.entries[1].title, "F")
    }

    func testFileNamesThatLookLikeCommentsSurviveARoundTrip() {
        let names = ["#1 song.mp3", "~/b.mp3", "c.mp3"]
        let doc = PlaylistDocument(entries: names.map {
            PlaylistEntry(location: URL(fileURLWithPath: "/Volumes/Media/Shows/" + $0))
        })
        let back = parse(doc.m3u8(fileURL: playlistURL), .m3u)
        XCTAssertEqual(back.entries.map(\.location), doc.entries.map(\.location))
    }

    func testUnusableDurationsAreDroppedAndNeverTrapOnSave() {
        for value in ["inf", "1e300", "nan", "-inf", "0"] {
            let doc = parse("#EXTINF:\(value),T\na.mp4\n", .m3u)
            XCTAssertEqual(doc.entries.count, 1)
            XCTAssertNil(doc.entries.first?.duration, value)
            XCTAssertNil(parse("File1=a.mp4\nLength1=\(value)\n", .pls).entries.first?.duration, value)
        }
        for value in [Double.infinity, .nan, 1e300] {
            let doc = PlaylistDocument(entries: [PlaylistEntry(location: playlistURL, duration: value)])
            XCTAssertTrue(doc.m3u8(fileURL: playlistURL).contains("#EXTINF:-1,"))
        }
    }

    func testNamesWithColonsAndBackslashesSurviveARoundTrip() {
        let names = ["5:1 Concert.mp4", "A:B.mp4", "C:/x.mp4", "AC\\DC.mp4", "Live/AC\\DC.mp4"]
        let doc = PlaylistDocument(entries: names.map {
            PlaylistEntry(location: URL(fileURLWithPath: "/Volumes/Media/Shows/" + $0))
        })
        XCTAssertEqual(parse(doc.m3u8(fileURL: playlistURL), .m3u).entries.map(\.location), doc.entries.map(\.location))
        XCTAssertEqual(parse("5:1 Concert.mp4\nD:/x.mkv\nD:\\x.mkv\n", .m3u).entries.map(\.location.path),
                       ["/Volumes/Media/Shows/5:1 Concert.mp4"])
    }

    func testRecencyListEvictsTheLeastRecentlyUsed() {
        var (order, evicted) = RecencyList.touch("a", order: ["a", "b"], existing: ["a", "b", "old"], limit: 3)
        XCTAssertEqual(order, ["old", "b", "a"], "Entries saved before the order was kept go first")
        XCTAssertEqual(evicted, [])
        (order, evicted) = RecencyList.touch("c", order: order, existing: ["a", "b", "old", "c"], limit: 3)
        XCTAssertEqual(order, ["b", "a", "c"])
        XCTAssertEqual(evicted, ["old"])
        (order, evicted) = RecencyList.touch("a", order: order, existing: ["a", "c"], limit: 3)
        XCTAssertEqual(order, ["c", "a"], "Removed entries leave the order")
    }

    func testHLSDetection() {
        XCTAssertTrue(PlaylistDocument.isHLS(Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\nseg0.ts\n".utf8)))
        XCTAssertTrue(PlaylistDocument.isHLS(Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n".utf8)))
        XCTAssertFalse(PlaylistDocument.isHLS(Data("#EXTM3U\n#EXTINF:5,a\na.mkv\n".utf8)))
    }

    func testPLSUsesEntryNumbers() {
        let doc = parse("""
            [playlist]
            File2=b.mkv
            Title2=Second
            File1=a.mkv
            Length1=61
            NumberOfEntries=2
            """, .pls)
        XCTAssertEqual(doc.entries.map(\.location.lastPathComponent), ["a.mkv", "b.mkv"])
        XCTAssertEqual(doc.entries[0].duration, 61)
        XCTAssertEqual(doc.entries[1].title, "Second")
    }

    func testXSPF() {
        let doc = parse("""
            <?xml version="1.0" encoding="UTF-8"?>
            <playlist version="1" xmlns="http://xspf.org/ns/0/">
              <title>Films</title>
              <trackList>
                <track><location>file:///Users/me/A%20Film.mkv</location><title>A Film</title><duration>5400000</duration></track>
                <track><location>http://example.com/x.mp4</location></track>
                <track><location>B.mp4</location></track>
              </trackList>
            </playlist>
            """, .xspf)
        XCTAssertEqual(doc.name, "Films")
        XCTAssertEqual(doc.entries.map(\.location.path), ["/Users/me/A Film.mkv", "/Volumes/Media/Shows/B.mp4"])
        XCTAssertEqual(doc.entries[0].title, "A Film")
        XCTAssertEqual(doc.entries[0].duration, 5400)
    }

    func testCUEListsEachFileOnce() {
        let doc = parse("""
            TITLE "Concert"
            FILE "Part 1.mkv" MOTION
              TRACK 01 AUDIO
            FILE "Part 1.mkv" MOTION
            FILE Part2.mp4 MP4
            """, .cue)
        XCTAssertEqual(doc.name, "Concert")
        XCTAssertEqual(doc.entries.map(\.location.lastPathComponent), ["Part 1.mkv", "Part2.mp4"])
    }

    func testFormatFromExtension() {
        XCTAssertEqual(PlaylistDocument.Format(pathExtension: "M3U8"), .m3u)
        XCTAssertEqual(PlaylistDocument.Format(pathExtension: "xspf"), .xspf)
        XCTAssertNil(PlaylistDocument.Format(pathExtension: "mkv"))
    }

    func testNaturalOrderSortsNumbersAndKeepsFilesBeforeSubfolders() {
        let urls = ["/s/Episode 10.mkv", "/s/Season 2/E1.mkv", "/s/Episode 2.mkv", "/s/Season 10/E1.mkv",
                    "/s/Season 2/E10.mkv", "/s/Season 2/E9.mkv"].map { URL(fileURLWithPath: $0) }
        XCTAssertEqual(PlaylistOrder.natural(urls).map(\.path), [
            "/s/Episode 2.mkv", "/s/Episode 10.mkv",
            "/s/Season 2/E1.mkv", "/s/Season 2/E9.mkv", "/s/Season 2/E10.mkv", "/s/Season 10/E1.mkv",
        ])
    }

    func testShuffleStartsWithCurrentAndVisitsEveryItemOnce() {
        var generator = SeededGenerator(seed: 7)
        for count in [1, 2, 5, 40] {
            for first in [nil, 0, count - 1] {
                let order = PlaylistOrder.shuffled(count: count, startingWith: first, using: &generator)
                XCTAssertEqual(order.sorted(), Array(0..<count))
                if let first { XCTAssertEqual(order.first, first) }
            }
        }
        XCTAssertEqual(PlaylistOrder.shuffled(count: 0, startingWith: nil, using: &generator), [])
    }

    func testReshuffleAvoidsRepeatingAcrossTheSeam() {
        var generator = SeededGenerator(seed: 1)
        for _ in 0..<200 {
            let order = PlaylistOrder.shuffled(count: 4, startingWith: nil, avoidingFirst: 2, using: &generator)
            XCTAssertNotEqual(order.first, 2)
            XCTAssertEqual(order.sorted(), [0, 1, 2, 3])
        }
    }

    func testDisplayTitles() {
        XCTAssertEqual(PlaylistOrder.displayTitle(forFileName: "The.Expanse.S01E04.mkv"), "The Expanse S01E04")
        XCTAssertEqual(PlaylistOrder.displayTitle(forFileName: "Holiday 2024.mov"), "Holiday 2024")
        XCTAssertEqual(PlaylistOrder.displayTitle(forFileName: "some_home_video.mp4"), "some home video")
        XCTAssertEqual(PlaylistOrder.displayTitle(forFileName: "v1.2.mp4"), "v1.2")
        XCTAssertEqual(PlaylistOrder.displayTitle(forFileName: "clip.mp4"), "clip")
    }

    func testSamples() {
        XCTAssertTrue(PlaylistOrder.isLikelySample(fileName: "show.s01e01.sample.mkv", size: 40_000_000))
        XCTAssertTrue(PlaylistOrder.isLikelySample(fileName: "Sample.mkv", size: nil))
        XCTAssertFalse(PlaylistOrder.isLikelySample(fileName: "Samples of Life.mkv", size: 1))
        XCTAssertFalse(PlaylistOrder.isLikelySample(fileName: "sample.mkv", size: 3_000_000_000))
    }
}

/// SplitMix64, so shuffle tests are repeatable.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
