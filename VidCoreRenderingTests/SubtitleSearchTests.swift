import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import VidCoreEngine

@Suite("Subtitle Search")
struct SubtitleSearchTests {
    @Test("A long silence is queued as a length")
    func longSilenceQueue() {
        var queue = SpeechSampleQueue()
        queue.append([1, 2])
        queue.appendSilence(.max)
        queue.append([3])
        #expect(queue.read(4) == [1, 2, 0, 0])
        #expect(queue.read(1000) == [Float](repeating: 0, count: 1000))

        queue.removeAll()
        queue.appendSilence(3)
        queue.append([1, 2, 3])
        queue.appendSilence(1)
        queue.appendSilence(1)
        queue.append([4])
        #expect(queue.count == 9)
        #expect(queue.read(4) == [0, 0, 0, 1])
        #expect(queue.read(9) == [2, 3, 0, 0, 4])
        #expect(queue.read(1) == [])
        #expect(queue.count == 0)
        queue.append([5])
        #expect(queue.read(1) == [5])
    }

    @Test("Matches case-insensitively and diacritic-insensitively")
    func caseAndDiacriticInsensitive() {
        let cues = [
            SubtitleSearchCue(id: 0, startTime: 1.0, endTime: 3.0, text: "Café au lait"),
            SubtitleSearchCue(id: 1, startTime: 4.0, endTime: 6.0, text: "Another line"),
        ]

        let matches = SubtitleSearch.search("CAFE", in: cues)
        #expect(matches.count == 1)
        #expect(matches[0].cue.id == 0)
        #expect(matches[0].ranges.count == 1)
        #expect(String(matches[0].cue.searchableText[matches[0].ranges[0]]) == "Café")
    }

    @Test("Matches phrases spanning line breaks and normalises query whitespace")
    func multilinePhraseMatch() {
        let cues = [
            SubtitleSearchCue(id: 0, startTime: 10.0, endTime: 13.0, text: "Hello\nworld!"),
            SubtitleSearchCue(id: 1, startTime: 14.0, endTime: 16.0, text: "Goodbye"),
        ]

        let matches = SubtitleSearch.search("  hello   world  ", in: cues)
        #expect(matches.count == 1)
        #expect(matches[0].cue.id == 0)
    }

    @Test("Finds multiple non-overlapping matches within one cue")
    func multipleMatchesInCue() {
        let cues = [
            SubtitleSearchCue(id: 0, startTime: 1.0, endTime: 4.0, text: "Run, Forrest, run!"),
        ]

        let matches = SubtitleSearch.search("run", in: cues)
        #expect(matches.count == 1)
        #expect(matches[0].ranges.count == 2)
    }

    @Test("Empty or whitespace-only query returns no matches")
    func emptyQuery() {
        let cues = [
            SubtitleSearchCue(id: 0, startTime: 1.0, endTime: 2.0, text: "Hello"),
        ]

        #expect(SubtitleSearch.search("", in: cues).isEmpty)
        #expect(SubtitleSearch.search("   \n\t ", in: cues).isEmpty)
    }

    @Test("Nearest cue lookup handles active, between, before, and after")
    func nearestCueLookup() {
        let cues = [
            SubtitleSearchCue(id: 0, startTime: 10.0, endTime: 12.0, text: "First"),
            SubtitleSearchCue(id: 1, startTime: 20.0, endTime: 25.0, text: "Second"),
            SubtitleSearchCue(id: 2, startTime: 30.0, endTime: nil, text: "Third"),
        ]

        #expect(SubtitleSearch.nearestCueIndex(in: [], to: 5.0) == nil)
        #expect(SubtitleSearch.nearestCueIndex(in: cues, to: 2.0) == 0)
        #expect(SubtitleSearch.nearestCueIndex(in: cues, to: 11.0) == 0)
        #expect(SubtitleSearch.nearestCueIndex(in: cues, to: 13.0) == 0)
        #expect(SubtitleSearch.nearestCueIndex(in: cues, to: 18.0) == 1)
        #expect(SubtitleSearch.nearestCueIndex(in: cues, to: 22.0) == 1)
        #expect(SubtitleSearch.nearestCueIndex(in: cues, to: 45.0) == 2)
    }

    @Test("Playback position reports active cue or gap between cues")
    func playbackPositionLookup() {
        let cues = [
            SubtitleSearchCue(id: 0, startTime: 10.0, endTime: 12.0, text: "First"),
            SubtitleSearchCue(id: 1, startTime: 20.0, endTime: 25.0, text: "Second"),
            SubtitleSearchCue(id: 2, startTime: 30.0, endTime: nil, text: "Third"),
        ]

        #expect(SubtitleSearch.playbackPosition(in: [], at: 5.0) == nil)
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 2.0) == .between(beforeCueID: 0))
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 10.0) == .active(cueID: 0))
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 11.5) == .active(cueID: 0))
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 12.0) == .between(beforeCueID: 1))
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 18.0) == .between(beforeCueID: 1))
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 22.0) == .active(cueID: 1))
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 27.0) == .between(beforeCueID: 2))
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 32.0) == .active(cueID: 2))
        #expect(SubtitleSearch.playbackPosition(in: cues, at: 36.0) == .between(beforeCueID: nil))
    }

    @Test("SubtitlePlainText.plainText strips SRT/ASS markup and skips vector drawings")
    func plainTextFromCue() {
        let srtCue = SubtitleTextCue(
            start: 1.0,
            end: 3.0,
            text: "<i>Hello</i>\\N<font color=\"#fff\">World</font>",
            isASS: false
        )
        #expect(SubtitlePlainText.plainText(from: srtCue) == "Hello\\NWorld")

        let assCue = SubtitleTextCue(
            start: 1.0,
            end: 3.0,
            text: "0,0,Default,,0,0,0,,{\\i1}First{\\i0}\\NSecond\\hline",
            isASS: true
        )
        #expect(SubtitlePlainText.plainText(from: assCue) == "First\nSecond line")

        let drawingCue = SubtitleTextCue(
            start: 1.0,
            end: 3.0,
            text: "0,0,Sign,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100",
            isASS: true
        )
        #expect(SubtitlePlainText.plainText(from: drawingCue).isEmpty)
    }

    @Test("SubtitleOCR.makeOCRImage handles empty, single, and stacked bitmaps")
    func ocrImageComposition() {
        #expect(SubtitleOCR.makeOCRImage(from: []) == nil)

        let one = makeTextBitmap("Hello", width: 240, height: 60, rect: CGRect(x: 0.1, y: 0.8, width: 0.8, height: 0.1))
        let two = makeTextBitmap("World", width: 240, height: 60, rect: CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.1))
        let singleImage = SubtitleOCR.makeOCRImage(from: [one])
        #expect(singleImage != nil)
        #expect(singleImage?.width == 264)
        #expect(singleImage?.height == 84)

        let stacked = SubtitleOCR.makeOCRImage(from: [one, two])
        #expect(stacked != nil)
        #expect(stacked?.width == 264)
        #expect(stacked?.height == 156)
    }

    @Test("SubtitleOCR.deduplicatedBitmapFrames drops empty and merges identical consecutive frames")
    func deduplicateBitmapFrames() {
        let bitmapA = makeTextBitmap("Line A", width: 120, height: 40, rect: CGRect(x: 0.2, y: 0.8, width: 0.6, height: 0.1))
        let bitmapB = makeTextBitmap("Line B", width: 120, height: 40, rect: CGRect(x: 0.2, y: 0.8, width: 0.6, height: 0.1))
        let frames = [
            SubtitleFrame(content: .bitmaps([]), startTime: 0.5, endTime: 1.0),
            SubtitleFrame(content: .bitmaps([bitmapA]), startTime: 1.0, endTime: 2.0),
            SubtitleFrame(content: .bitmaps([bitmapA]), startTime: 2.0, endTime: 3.5),
            SubtitleFrame(content: .bitmaps([bitmapB]), startTime: 4.0, endTime: 5.5),
        ]

        let deduped = SubtitleOCR.deduplicatedBitmapFrames(frames)
        #expect(deduped.count == 2)
        #expect(deduped[0].startTime == 1.0)
        #expect(deduped[0].endTime == 3.5)
        #expect(deduped[1].startTime == 4.0)
    }

    @Test("SubtitleOCR.recognize reads rendered text at fast and accurate levels")
    func recognizeBitmapText() throws {
        let bitmap = makeTextBitmap("Hello World", width: 320, height: 80, rect: CGRect(x: 0.1, y: 0.8, width: 0.8, height: 0.1))
        for accuracy in SubtitleOCRAccuracy.allCases {
            let text = try SubtitleOCR.recognize(bitmaps: [bitmap], language: "en", accuracy: accuracy)
            let normalized = text?.lowercased() ?? ""
            #expect(normalized.contains("hello"))
            #expect(normalized.contains("world"))
        }
    }

    @Test("SubtitleOCR cache keys separate fast and accurate results")
    func ocrCacheKeySeparatesAccuracy() {
        let url = URL(fileURLWithPath: "/tmp/example.mkv")
        let fast = SubtitleOCRCache.cacheKey(
            fileURL: url, streamIndex: 2, codecName: "hdmv_pgs_subtitle", titleID: nil, accuracy: .fast)
        let accurate = SubtitleOCRCache.cacheKey(
            fileURL: url, streamIndex: 2, codecName: "hdmv_pgs_subtitle", titleID: nil, accuracy: .accurate)
        #expect(fast != accurate)
    }

    @Test("SubtitleOCRCache round-trips cues on disk")
    func ocrCacheRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cues = [
            SubtitleSearchCue(id: 0, startTime: 1.25, endTime: 3.5, text: "First line"),
            SubtitleSearchCue(id: 1, startTime: 5.0, endTime: nil, text: "Second\nline"),
        ]
        SubtitleOCRCache.save(cues, forKey: "test-key", directory: dir)
        let loaded = SubtitleOCRCache.load(key: "test-key", directory: dir)
        #expect(loaded == cues)
        #expect(SubtitleOCRCache.load(key: "missing-key", directory: dir) == nil)

        let summary = SubtitleOCRCache.summary(directory: dir)
        #expect(summary.entryCount == 1)
        #expect(summary.totalBytes > 0)

        SubtitleOCRCache.clear(directory: dir)
        #expect(SubtitleOCRCache.load(key: "test-key", directory: dir) == nil)
        #expect(SubtitleOCRCache.summary(directory: dir) == SubtitleOCRCache.Summary(entryCount: 0, totalBytes: 0))
    }

    @Test("SubtitleOCRCache reads plain JSON entries from earlier versions and compresses on rewrite")
    func ocrCacheReadsLegacyJSON() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let cues = [SubtitleSearchCue(id: 0, startTime: 2, endTime: 4, text: "Legacy line")]
        let legacy = dir.appendingPathComponent("old-key.json")
        try JSONEncoder().encode(cues).write(to: legacy)
        #expect(SubtitleOCRCache.load(key: "old-key", directory: dir) == cues)
        #expect(SubtitleOCRCache.summary(directory: dir).entryCount == 1)

        SubtitleOCRCache.save(cues, forKey: "old-key", directory: dir)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        let compressed = dir.appendingPathComponent("old-key.lzfse")
        let stored = try Data(contentsOf: compressed)
        #expect(stored.first != UInt8(ascii: "["))
        #expect(SubtitleOCRCache.load(key: "old-key", directory: dir) == cues)
        #expect(SubtitleOCRCache.summary(directory: dir).entryCount == 1)
    }

    private func makeTextBitmap(_ text: String, width: Int, height: Int, rect: CGRect) -> SubtitleBitmap {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { rawBuffer in
            guard let context = CGContext(
                data: rawBuffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 32, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            ]
            let attrString = NSAttributedString(string: text, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrString)
            context.textPosition = CGPoint(x: 16, y: 26)
            CTLineDraw(line, context)
        }
        return SubtitleBitmap(data: data, width: width, height: height, rect: rect)
    }
}
