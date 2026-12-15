import XCTest
@testable import VidCoreEngine

final class SubtitleTextIndexingTests: XCTestCase {
    func testSubRipMarkupIsRemoved() {
        let payload = Data("<i>Where are you</i>\n<font color=\"#ffff00\">going?</font> {\\an8}Tom &amp; Jerry".utf8)
        XCTAssertEqual(SubtitlePlainText.lines(from: payload, codec: "subrip"), ["Where are you", "going? Tom & Jerry"])
    }

    func testASSFieldsOverridesAndDrawingsAreRemoved() {
        let dialogue = Data("12,0,Default,,0,0,0,,{\\i1}Hello,{\\i0} there\\Nsecond\\hline".utf8)
        XCTAssertEqual(SubtitlePlainText.lines(from: dialogue, codec: "ass"), ["Hello, there", "second line"])
        let drawing = Data("13,0,Sign,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100".utf8)
        XCTAssertEqual(SubtitlePlainText.lines(from: drawing, codec: "ass"), [])
        XCTAssertEqual(SubtitlePlainText.lines(from: Data("not an ass event".utf8), codec: "ass"), [])
    }

    func testWebVTTTagsAreRemoved() {
        let payload = Data("<v Roger>Hi <b>there</b></v>\n<c.yellow>Bye</c>".utf8)
        XCTAssertEqual(SubtitlePlainText.lines(from: payload, codec: "webvtt"), ["Hi there", "Bye"])
    }

    func testLanguageCodesNormaliseToTwoLetters() {
        XCTAssertEqual(MediaMetadataProbe.languageCode("eng"), "en")
        XCTAssertEqual(MediaMetadataProbe.languageCode("en-GB"), "en")
        XCTAssertEqual(MediaMetadataProbe.languageCode("fre"), "fr")
        XCTAssertEqual(MediaMetadataProbe.languageCode("tel"), "te")
        XCTAssertEqual(MediaMetadataProbe.languageCode("ger"), "de")
        XCTAssertEqual(MediaMetadataProbe.languageCode("chi"), "zh")
        XCTAssertNil(MediaMetadataProbe.languageCode("und"))
    }

    func testTrackChoicePutsDefaultThenPreferredLanguagesAndFallsBackToTheFirst() {
        let tracks: [(stream: Int, language: String?, isDefault: Bool, isForced: Bool)] = [
            (2, "zh", false, false), (3, "fre", false, false), (4, "eng", false, true),
            (5, "eng", false, false), (6, "ger", true, false),
        ]
        XCTAssertEqual(MediaMetadataProbe.chooseTextTracks(tracks, languages: ["en-GB", "fr"], limit: 3), [6, 5, 3],
                       "default first, then languages in order, forced-only English after full French")
        XCTAssertEqual(MediaMetadataProbe.chooseTextTracks(tracks, languages: ["en-GB", "fr"], limit: 9), [6, 5, 3, 4])
        let undefaulted = tracks.map { ($0.stream, $0.language, false, $0.isForced) }
        XCTAssertEqual(MediaMetadataProbe.chooseTextTracks(undefaulted, languages: ["ja"], limit: 3), [2])
        XCTAssertEqual(MediaMetadataProbe.chooseTextTracks(tracks, languages: ["en"], limit: 0), [])
    }
}
