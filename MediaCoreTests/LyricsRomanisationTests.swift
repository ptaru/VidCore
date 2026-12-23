import MediaCore
import XCTest

final class LyricsRomanisationTests: XCTestCase {
    private func check(_ cases: [(String, String?)], line: UInt = #line) {
        for (text, latin) in cases {
            XCTAssertEqual(LyricsRomanisation.lines([text]).first, .some(latin), text, line: line)
        }
    }

    func testSouthernLanguagesKeepEveryVowel() {
        check([("ఎక్కడో పుట్టి", "ekkado putti"), ("చెట్టు నీడలో", "chettu needalo"), ("ನಿನ್ನಿಂದಲೇ", "ninnindale"),
               ("എന്റെ ഹൃദയം", "ente hridayam"), ("என் கண்மணி உன் காதலி", "en kanmani un kaadhali"),
               ("என்று", "endru")])
    }

    func testNorthernLanguagesDropSilentVowels() {
        check([("तुम पास आए, यूँ मुस्कुराए", "tum paas aaye, yun muskuraaye"), ("दिल चाहता है", "dil chaahta hai"),
               ("धड़कन में", "dhadkan mein"), ("दोस्त मित्र न", "dost mitra na"),
               ("ਤੇਰਾ ਨਾਮ ਪੱਕਾ ਮੁੰਡਾ", "tera naam pakka munda"), ("আমি তোমাকে মন", "ami tomake mon")])
    }

    func testLettersTheSystemTransformGetsWrong() {
        // Malayalam o, ō and au signs.
        check([("കൊറിയൻ", "koriyan"), ("കൊസോവൊ", "kosovo"), ("ടോക്", "tok"), ("നൗറു", "nauru"), ("ഹൗസ", "hausa"),
               ("കൌ", "kau")])
        // Assamese ra and wa, with and without a vowel sign.
        check([("আন্দোৰা", "andora"), ("গুৱাটেমালা", "guwatemala"), ("ৰাজস্থানী", "rajosthani"), ("ৱৰ", "wor")])
        // Bengali anusvara, which adds no second g.
        check([("বাংলা", "bangla"), ("বাংলাদেশ", "bangladesh"), ("সংস্কৃত", "songskrit"), ("রারোটোংগান", "rarotongan"),
               ("হংকং", "honkong")])
        // Hindi kha with a nukta.
        check([("बशख़िर", "bashkhir"), ("ख़्वाब", "khvaab")])
    }

    func testKoreanFollowsPronunciation() {
        check([("사랑해요", "saranghaeyo"), ("같이 좋아", "gachi joa"), ("한국말", "hangungmal"), ("신라 설날", "silla seollal"),
               ("없어 않아 좋다 축하", "eopseo ana jota chuka"), ("독립 못해", "dongnip motae")])
    }

    func testJapaneseAndChineseReadings() {
        check([("女孩", "nühai"), ("月亮", "yueliang")])
        // Characters with several readings, in Traditional and Simplified.
        check([("還給", "huangei"), ("还给", "huangei"), ("飛行", "feixing"), ("音樂", "yinyue"), ("覺得", "juede"),
               ("還有", "haiyou"), ("長大", "zhangda"), ("我愛妳", "wo ai ni")])
        // Kana elsewhere in the song decides how a line of Han characters is read.
        let japanese = LyricsRomanisation.lines(["東京", "私は、ずっと"])
        XCTAssertEqual(japanese, ["toukyou", "watashi wa, zutto"])
        XCTAssertNotEqual(LyricsRomanisation.lines(["東京"]), ["toukyou"])
    }

    func testOtherTextIsUntouched() {
        check([("Hello café", nil), ("", nil), ("حبيبي", nil), ("ฉันรักเธอ", nil), ("Oh my గురు 넌!", "Oh my guru neon!")])
        XCTAssertFalse(LyricsRomanisation.applies(to: "Hello, Привет"))
        XCTAssertTrue(LyricsRomanisation.applies(to: "Hello 넌"))
    }
}
