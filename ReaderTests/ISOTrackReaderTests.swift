import XCTest
import CoreMedia
import MediaExtension
import MediaReaderCore
import ISOBMFF
import MKV

final class ISOTrackReaderTests: XCTestCase {
    private func makeReader(
        count: Int, durations: ISORunColumn? = nil, compositionOffsets: ISORunColumn? = nil, offsets: ISORunColumn? = nil,
        edits: [ISOEditListEntry] = [], type: MediaTrackType = .video
    ) throws -> ISOTrackReader {
        let table = try ISOSampleTable(
            timescale: 1000, durations: durations ?? ISORunColumn(repeating: 100, count: count),
            compositionOffsets: compositionOffsets ?? ISORunColumn(repeating: 0, count: count),
            offsets: offsets ?? ISORunColumn((0..<count).lazy.map { 1000 + Int64($0) * 10 }),
            sizes: ISORunColumn(repeating: 10, count: count), syncFlags: ISORunColumn(repeating: 1, count: count))
        let video = type == .video
        let model = MediaTrackModel(
            index: 0, type: type, codec: video ? "V_PRORES" : "A_PCM/INT/LIT", width: video ? 160 : 0,
            height: video ? 90 : 0, extradata: nil, effectiveExtradata: nil, codecConfigSource: nil,
            dolbyVisionConfigurationData: nil, fourcc: video ? "apcn" : "lpcm", timescale: 1000, nominalFPS: nil,
            frameDuration: nil, sampleRate: 1000, channels: 2, audioBitDepth: 16, samplesPerFrame: nil, codecDelay: nil,
            seekPreRoll: nil, videoMetadata: nil, containerVideoMetadata: nil, maxReorderFrames: 2, isEnabledTrack: true,
            isDefaultTrack: true, metadata: MediaTrackMetadata(language: nil), samples: [])
        return ISOTrackReader(
            trackIndex: ISOBMFFTrackIndex(model: model, sampleTable: table, editList: edits, mediaTimescale: 1000,
                                          movieTimescale: 600, handlerType: video ? "vide" : "soun", sampleEntryData: Data(),
                                          durationSeconds: nil, trackID: 1),
            formatReader: nil, revision: 1)
    }

    private func makeCursor(_ reader: ISOTrackReader) throws -> SampleCursor {
        let snapshot = reader.cursorCacheSnapshot()
        let view = try XCTUnwrap(try reader.prepareCursorView(snapshot), "Host-ready view must build")
        return SampleCursor(trackReader: reader, startIndex: 0, cursorSession: reader.makeCursorSession(),
                            initialCache: snapshot, preparedView: view)
    }

    private func step(_ cursor: SampleCursor, by count: Int64, presentation: Bool = false) async throws -> Int64 {
        try await withCheckedThrowingContinuation { continuation in
            let finish: (Int64, (any Error)?) -> Void = { moved, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: moved) }
            }
            if presentation { cursor.stepInPresentationOrder(by: count, completionHandler: finish) }
            else { cursor.stepInDecodeOrder(by: count, completionHandler: finish) }
        }
    }

    private func trackInfo(_ reader: ISOTrackReader) async throws -> METrackInfo {
        try await withCheckedThrowingContinuation { continuation in
            reader.loadTrackInfo { info, error in
                if let info { continuation.resume(returning: info) }
                else { continuation.resume(throwing: error ?? MEError(.internalFailure)) }
            }
        }
    }

    func testOnlyISOCursorsOfferChunkDetails() throws {
        let matroskaTrack = MKVTrackModel(
            index: 0, type: .audio, codec: "A_AC3", width: 0, height: 0, extradata: nil, effectiveExtradata: nil,
            codecConfigSource: nil, dolbyVisionConfigurationData: nil, fourcc: "ac-3", timescale: 1000, nominalFPS: nil,
            frameDuration: nil, sampleRate: 48_000, channels: 2, audioBitDepth: nil, samplesPerFrame: 1536,
            codecDelay: nil, seekPreRoll: nil, videoMetadata: nil, containerVideoMetadata: nil, maxReorderFrames: nil,
            isEnabledTrack: true, isDefaultTrack: true, metadata: MediaTrackMetadata(language: nil), samples: [])
        let matroska = MKVSampleCursor(trackReader: MKVTrackReader(trackModel: matroskaTrack, revision: 1), startIndex: 0)
        let selector = #selector(SampleCursor.chunkDetails)
        // Offering it for Matroska makes Core Media request sample buffers for audio, which leaves playback silent.
        XCTAssertFalse(matroska.responds(to: selector))
    }

    func testCursorReportsPresentationBeforeDecodeLikeAppleReader() async throws {
        // ffmpeg's negative_cts_offsets pattern: I P B B with PTS 0 3 1 2.
        let reader = try makeReader(count: 4, compositionOffsets: [0, 200, -100, -100])
        let cursor = try makeCursor(reader)
        var pts: [Int64] = [], dts: [Int64] = []
        for _ in 0..<4 {
            pts.append(cursor.presentationTimeStamp.value)
            dts.append(cursor.decodeTimeStamp.value)
            _ = try await step(cursor, by: 1)
        }
        XCTAssertEqual(pts, [0, 300, 100, 200])
        XCTAssertEqual(dts, [0, 100, 200, 300])
        let ordered = try makeCursor(reader)
        var presented: [Int64] = []
        for _ in 0..<4 {
            presented.append(ordered.presentationTimeStamp.value)
            _ = try await step(ordered, by: 1, presentation: true)
        }
        XCTAssertEqual(presented, [0, 100, 200, 300])
    }

    func testCursorWalksOutOfOrderOffsetsAcrossWindows() async throws {
        // Chunks of 100 samples stored back to front.
        let count = 3000
        let offsets = (0..<count).map { Int64(1000 + (29 - $0 / 100) * 1000 + ($0 % 100) * 10) }
        let cursor = try makeCursor(makeReader(count: count, offsets: ISORunColumn(offsets)))
        for index in 1..<count {
            let moved = try await step(cursor, by: 1)
            XCTAssertEqual(moved, 1)
            guard cursor.decodeTimeStamp.value == Int64(index) * 100 else { return XCTFail("Lost position at \(index)") }
        }
        let past = try await step(cursor, by: 1)
        XCTAssertEqual(past, 0)
        let back = try await step(cursor, by: -Int64(count))
        XCTAssertEqual(back, -Int64(count - 1))
        XCTAssertEqual(cursor.decodeTimeStamp.value, 0)
    }

    func testZeroFinalDurationIsReportedAsZero() async throws {
        let cursor = try makeCursor(makeReader(count: 3, durations: [100, 100, 0]))
        let moved = try await step(cursor, by: 2)
        XCTAssertEqual(moved, 2)
        XCTAssertEqual(cursor.currentSampleDuration.value, 0)
        XCTAssertTrue(cursor.currentSampleDuration.isNumeric)
    }

    func testLongPCMStepsAndSeeks() async throws {
        let count = 1_000_000
        let table = ISORunColumn(repeating: 1, count: count)
        let cursor = try makeCursor(makeReader(count: count, durations: table, type: .audio))
        for (delta, expected, position) in [(600_000, 600_000, 600_000), (-100_000, -100_000, 500_000),
                                            (Int64.max, 499_999, 999_999), (Int64.min, -999_999, 0)] as [(Int64, Int64, Int64)] {
            for presentation in [false, true] {
                let copy = cursor.copy() as! SampleCursor
                let moved = try await step(copy, by: delta, presentation: presentation)
                XCTAssertEqual(moved, expected)
                XCTAssertEqual(copy.presentationTimeStamp.value, position)
            }
            _ = try await step(cursor, by: delta)
        }
    }

    func testTrackInfoCarriesEditsAndFormat() async throws {
        let edits = [ISOEditListEntry(segmentDuration: 300, mediaTime: -1, mediaRate: 1),
                     ISOEditListEntry(segmentDuration: 0, mediaTime: 200, mediaRate: 1)]
        let info = try await trackInfo(makeReader(count: 10, edits: edits))
        XCTAssertEqual(info.naturalSize, CGSize(width: 160, height: 90))
        let mappings = try XCTUnwrap(info.__trackEdits).map(\.timeMappingValue)
        XCTAssertEqual(mappings.count, 2)
        XCTAssertFalse(mappings[0].source.start.isValid)
        XCTAssertEqual(mappings[0].target.duration.seconds, 0.5, accuracy: 1e-9)
        XCTAssertEqual(mappings[1].source.start.seconds, 0.2, accuracy: 1e-9)
        XCTAssertEqual(mappings[1].source.duration.seconds, 0.8, accuracy: 1e-9)
        XCTAssertEqual(mappings[1].target.start.seconds, 0.5, accuracy: 1e-9)
        let audio = try await trackInfo(makeReader(count: 10, type: .audio))
        XCTAssertNil(audio.__trackEdits)
        XCTAssertEqual(audio.naturalTimescale, 1000)
    }
}
