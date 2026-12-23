import XCTest
import MediaReaderCore
@testable import ISOBMFF

/// Files that Apple's reader opens but that differ from tidy encoder output, and malformed ones that must not trap.
final class ISORobustnessTests: XCTestCase {
    private func u16(_ value: UInt16) -> Data { Data([UInt8(value >> 8), UInt8(value & 0xFF)]) }
    private func u32(_ values: UInt32...) -> Data {
        values.reduce(into: Data()) { data, value in
            data.append(contentsOf: stride(from: 24, through: 0, by: -8).map { UInt8(truncatingIfNeeded: value >> UInt32($0)) })
        }
    }
    private func u64(_ value: UInt64) -> Data { u32(UInt32(value >> 32), UInt32(truncatingIfNeeded: value)) }
    private func box(_ type: String, _ payload: Data) -> Data {
        u32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    private var pcmEntry: Data {
        box("sowt", u32(0) + u16(0) + u16(1) + u32(0, 0) + u16(2) + u16(16) + u32(0, 48_000 << 16))
    }
    private var proresEntry: Data {
        box("apcn", u32(0) + u16(0) + u16(1) + Data(count: 16) + u16(160) + u16(90) + Data(count: 50) + u32(0))
    }

    /// `stbl` with constant 4-byte samples in one chunk at 1000 unless overridden.
    private func track(id: UInt32 = 1, handler: String = "soun", entry: Data? = nil, stts: Data, count: UInt32,
                       chunkOffsets: Data? = nil, elst: Data? = nil) -> Data {
        let stbl = box("stbl", box("stsd", u32(0, 1) + (entry ?? pcmEntry)) + box("stts", stts)
            + box("stsc", u32(0, 1, 1, count, 1)) + box("stsz", u32(0, 4, count))
            + (chunkOffsets ?? box("stco", u32(0, 1, 1000))))
        let mdia = box("mdia", box("mdhd", u32(0, 0, 0, 48_000, 0, 0)) + box("hdlr", u32(0, 0) + Data(handler.utf8))
            + box("minf", stbl))
        return box("trak", box("tkhd", u32(1, 0, 0, id) + Data(count: 68)) + (elst.map { box("edts", box("elst", $0)) } ?? Data())
            + mdia)
    }
    private func movie(_ tracks: Data..., extra: Data = Data(), trailer: Data = Data()) -> Data {
        box("ftyp", Data("isom".utf8) + u32(0))
            + box("moov", box("mvhd", u32(0, 0, 0, 1000, 0)) + tracks.reduce(Data(), +) + extra) + trailer
    }
    private func load(_ data: Data) async throws -> ISOBMFFIndex {
        try await ISOBMFFIndexer().load(byteSource: DataByteSource(data, fileName: "test.mp4"))
    }
    private func assertRejected(_ data: Data, line: UInt = #line) async {
        do {
            _ = try await load(data)
            XCTFail("Expected rejection", line: line)
        } catch {
            XCTAssertTrue(error is MediaProviderError, "\(error)", line: line)
        }
    }

    // MARK: Compact storage

    func testRunColumnMatchesPlainArrays() {
        var state: UInt64 = 42
        func random(_ bound: Int64) -> Int64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int64(state >> 33) % bound
        }
        for _ in 0..<300 {
            var builder = ISORunColumn.Builder()
            var expected: [Int64] = []
            for _ in 0..<random(12) {
                let value = random(4), step = random(3), count = Int(random(9))
                builder.append(value, step: step, count: count)
                expected += (0..<count).map { value + step * Int64($0) }
            }
            let column = builder.finish()
            XCTAssertEqual(Array(column), expected)
            XCTAssertEqual(ISORunColumn(expected), column)
            XCTAssertEqual(column.total, expected.reduce(0, +))
            let lower = Int(random(Int64(expected.count + 1)))
            let range = lower..<(lower + Int(random(Int64(expected.count - lower + 1))))
            XCTAssertEqual(column.isUniform(in: range), Set(expected[range]).count <= 1, "\(expected) \(range)")
        }
    }

    func testHoursOfPCMIndexWithoutPerSampleStorage() async throws {
        // 24 hours at 48 kHz: more samples than Int32 and gigabytes if expanded.
        let count: UInt32 = 4_147_200_000
        let index = try await load(movie(track(stts: u32(0, 1, count, 1), count: count)))
        let table = try XCTUnwrap(index.tracks.first).sampleTable
        XCTAssertEqual(table.sampleCount, Int(count))
        XCTAssertEqual(index.durationSeconds ?? 0, 86_400, accuracy: 0.001)
        let last = Int(count) - 1
        let window = try table.canonicalSamples(range: (last - 1)..<Int(count))
        XCTAssertEqual(window.last?.offset, 1000 + 4 * Int64(last))
        XCTAssertNil(window.last?.nextDecodeOffset)
        let chunk = try XCTUnwrap(table.chunkInfo(forSampleIndex: last))
        XCTAssertEqual(chunk.sampleIndexInChunk, last)
        XCTAssertTrue(chunk.uniformSampleSizes && chunk.uniformSampleDurations)
    }

    func testCompactSampleSizeFieldFollowsReservedBytes() throws {
        let stbl = box("stts", u32(0, 1, 3, 100)) + box("stsc", u32(0, 1, 1, 3, 1)) + box("stco", u32(0, 1, 1000))
            + box("stz2", u32(0, 8, 3) + Data([5, 6, 7]))
        XCTAssertEqual(try ISOSampleTable.parse(data: stbl, stblRange: 0..<stbl.count, mediaTimescale: 1000).sizes, [5, 6, 7])
    }

    // MARK: Valid but untidy files

    func testZeroFinalDurationAndOutOfOrderChunksStayNavigable() async throws {
        let chunks = box("stco", u32(0, 3, 5000, 1000, 3000))
        let stts = u32(0, 2, 5, 100, 1, 0)
        let stbl = box("stts", stts) + box("stsc", u32(0, 1, 1, 2, 1)) + box("stsz", u32(0, 4, 6)) + chunks
        let samples = try ISOSampleTable.parse(data: stbl, stblRange: 0..<stbl.count, mediaTimescale: 1000).canonicalSamples()
        XCTAssertEqual(samples.map(\.offset), [5000, 5004, 1000, 1004, 3000, 3004])
        XCTAssertEqual(samples.last?.duration, 0)
        XCTAssertTrue(MediaCursorNavigationEvidence(samples: samples).provesTraversal(from: 0, to: 5))
        // The same records without table positions must still fail the offset-ordered proof.
        let unordered = samples.map { sample in var copy = sample; copy.decodeOrdinal = nil; return copy }
        XCTAssertFalse(MediaCursorNavigationEvidence(samples: unordered).provesTraversal(from: 0, to: 5))
    }

    func testTerminatorsAndTrailingBytesAreIgnored() async throws {
        let video = track(handler: "vide", entry: proresEntry, stts: u32(0, 1, 5, 1920), count: 5)
        for trailer in [Data(), Data(count: 4), u32(0xFFFF) + Data("mdat".utf8), Data(repeating: 1, count: 20)] {
            let index = try await load(movie(video, trailer: trailer))
            XCTAssertEqual(index.tracks.first?.model.codec, "V_PRORES")
            XCTAssertEqual(index.tracks.first?.sampleCount, 5)
        }
    }

    func testBrokenAuxiliaryTrackIsDroppedButBrokenMediaTrackFails() async throws {
        let audio = track(stts: u32(0, 1, 5, 1), count: 5)
        let index = try await load(movie(track(id: 2, handler: "tmcd", stts: u32(0, 9), count: 5), audio))
        XCTAssertEqual(index.tracks.map(\.trackID), [1])
        await assertRejected(movie(audio, track(id: 2, stts: u32(0, 9), count: 5)))
    }

    // MARK: Edits

    func testUnspecifiedEditDurationRunsToTheEndOfTheMedia() async throws {
        let unspecified = [u32(0, 1, 0, 4800, 0x10000), u32(0, 1, .max, 4800, 0x10000),
                           u32(0x0100_0000, 1) + u64(.max) + u64(4800) + u32(0x10000)]
        for elst in unspecified {
            let index = try await load(movie(track(stts: u32(0, 1, 48_000, 1), count: 48_000, elst: elst)))
            let track = try XCTUnwrap(index.tracks.first)
            XCTAssertEqual(track.resolvedEdits(), [ISOEditSegment(mediaStart: 4800, duration: 43_200, durationTimescale: 48_000)])
            XCTAssertEqual(track.durationSeconds ?? 0, 0.9, accuracy: 1e-9)
        }
        let delayed = u32(0, 2, 500, .max, 0x10000) + u32(0, 0, 0x10000)
        let index = try await load(movie(track(stts: u32(0, 1, 48_000, 1), count: 48_000, elst: delayed)))
        XCTAssertEqual(index.tracks.first?.durationSeconds ?? 0, 1.5, accuracy: 1e-9)
        XCTAssertEqual(index.tracks.first?.resolvedEdits().first?.mediaStart, nil)
    }

    // MARK: Fragments

    func testFragmentRunsWithoutSampleFieldsAreCompactAndIgnoreUnknownTracks() async throws {
        let mvex = box("mvex", box("trex", u32(0, 1, 1, 1, 4, 0x10000)))
        let count: UInt32 = 2_000_000_000
        func traf(_ id: UInt32, _ trun: Data) -> Data { box("traf", box("tfhd", u32(0x020000, id)) + box("trun", trun)) }
        // First-sample flags mark only the first sample as sync.
        let moof = box("moof", traf(9, u32(0, 1)) + traf(1, u32(0x000005, count, 200, 0)))
        let index = try await load(movie(track(stts: u32(0, 0), count: 0, chunkOffsets: box("stco", u32(0, 0))),
                                         extra: mvex, trailer: moof + moof))
        let table = try XCTUnwrap(index.tracks.first).sampleTable
        XCTAssertEqual(table.sampleCount, Int(count) * 2)
        XCTAssertEqual(table.chunks.count, 2)
        XCTAssertTrue(table.isSync(at: 0) && table.isSync(at: Int(count)))
        XCTAssertFalse(table.isSync(at: 1))
        XCTAssertEqual(table.decodeStarts[Int(count) + 5], Int64(count) + 5)
        XCTAssertEqual(table.offsets[Int(count)], table.chunks[1].start)
    }

    // MARK: Malformed input

    func testOutOfRangeValuesAreRejectedWithoutTrapping() async {
        let stts = u32(0, 1, 5, 1)
        await assertRejected(movie(track(stts: stts, count: 5, elst: u32(0x0100_0000, 1) + u64(1 << 63) + u64(0) + u32(0x10000))))
        await assertRejected(movie(track(stts: stts, count: 5, chunkOffsets: box("co64", u32(0, 1) + u64(.max)))))
        await assertRejected(movie(track(stts: stts, count: 5, chunkOffsets: box("co64", u32(0, 1) + u64(1 << 60)))))
        await assertRejected(movie(track(stts: stts, count: 5, chunkOffsets: box("stco", u32(0, .max)))))
    }

    private func openSession(_ data: Data) throws -> ISOBMFFDemuxSession {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try ISOBMFFDemuxSession(url: url)
    }

    private func assertUnsupported(_ data: Data, line: UInt = #line) {
        XCTAssertThrowsError(try openSession(data), line: line) { error in
            guard case ISOBMFFDemuxError.unsupported = error else { return XCTFail("\(error)", line: line) }
        }
    }

    // Found by fuzzing: a few bytes can claim more samples than can be walked one at a time.

    func testHugeReorderedTrackIsLeftToTheFallback() {
        let count: UInt32 = 21_000_000
        let stbl = box("stsd", u32(0, 1) + pcmEntry) + box("stts", u32(0, 1, count, 1))
            + box("ctts", u32(0, 2, count - 1, 0, 1, 10)) + box("stsc", u32(0, 1, 1, count, 1))
            + box("stsz", u32(0, 4, count)) + box("stco", u32(0, 1, 1000))
        let mdia = box("mdia", box("mdhd", u32(0, 0, 0, 48_000, 0, 0)) + box("hdlr", u32(0, 0) + Data("soun".utf8))
            + box("minf", box("stbl", stbl)))
        assertUnsupported(movie(box("trak", box("tkhd", u32(1, 0, 0, 1) + Data(count: 68)) + mdia)))
    }

    func testHugeFragmentOfKeyframesIsLeftToTheFallback() {
        let mvex = box("mvex", box("trex", u32(0, 1, 1, 1, 4, 0)))
        // Every sample but the first is a sync sample, so the keyframes cannot be summarised.
        let moof = box("moof", box("traf", box("tfhd", u32(0x020000, 1))
            + box("trun", u32(0x000004, 2_000_000_000, 0x10000))))
        assertUnsupported(movie(track(handler: "vide", entry: proresEntry, stts: u32(0, 0), count: 0,
                                      chunkOffsets: box("stco", u32(0, 0))), extra: mvex, trailer: moof))
    }

    func testSeekingAConstantCompositionOffsetDoesNotWalkEverySample() throws {
        let count: UInt32 = 4_000_000_000
        let stbl = box("stsd", u32(0, 1) + pcmEntry) + box("stts", u32(0, 1, count, 1))
            + box("ctts", u32(0, 1, count, 5)) + box("stsc", u32(0, 1, 1, count, 1))
            + box("stsz", u32(0, 4, count)) + box("stco", u32(0, 1, 1000))
        let mdia = box("mdia", box("mdhd", u32(0, 0, 0, 48_000, 0, 0)) + box("hdlr", u32(0, 0) + Data("soun".utf8))
            + box("minf", box("stbl", stbl)))
        let session = try openSession(movie(box("trak", box("tkhd", u32(1, 0, 0, 1) + Data(count: 68)) + mdia)))
        let index = try XCTUnwrap(session.tracks.first).trackIndex
        XCTAssertEqual(try session.seek(to: 3600, trackIndex: index), 3600, accuracy: 0.001)
    }

    func testAStartBeyondTheTickRangeIsRejectedWithoutTrapping() {
        // An empty edit of 2^59 seconds, then the media: too late to express at 48 kHz.
        let elst = u32(0x0100_0000, 2) + u64(1 << 59) + u64(.max) + u32(0x10000) + u64(1) + u64(0) + u32(0x10000)
        var data = movie(track(stts: u32(0, 1, 5, 1), count: 5, elst: elst))
        // The helper's movie timescale is 1000; make it 1 so the edit stays in seconds.
        data.replaceSubrange(data.range(of: u32(0, 0, 0, 1000, 0))!, with: u32(0, 0, 0, 1, 0))
        XCTAssertThrowsError(try openSession(data)) { XCTAssertTrue($0 is ISOBMFFDemuxError, "\($0)") }
    }

    func testARangeReadOverEndlessZeroDurationSamplesStops() throws {
        let count: UInt32 = 4_000_000_000
        let session = try openSession(movie(track(stts: u32(0, 1, count, 0), count: count)))
        let index = try XCTUnwrap(session.tracks.first).trackIndex
        XCTAssertThrowsError(try session.frames(trackIndex: index, from: -1, to: 1))
    }

    /// Every fixture, with bytes of its tables overwritten: any outcome but a trap or runaway allocation is fine.
    func testMutatedFixturesNeverTrap() async throws {
        var state: UInt64 = 7
        func random(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33) % bound
        }
        for (name, ext) in [("h264-aac", "mp4"), ("fragmented-multiple", "mp4"), ("prores", "mov"), ("opus", "mp4"), ("pcm-ipcm", "mp4")] {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext))
            let original = try Data(contentsOf: url)
            // Only boxes are worth corrupting, so aim after a box type each time.
            let targets = ["moov", "mvhd", "tkhd", "elst", "mdhd", "stsd", "stts", "ctts", "stsc", "stsz", "stco", "stss",
                           "trex", "tfhd", "tfdt", "trun", "moof"].flatMap { type in original.ranges(of: Data(type.utf8)).map(\.upperBound) }
            for _ in 0..<300 {
                var data = original
                for _ in 0...random(3) {
                    let position = targets[random(targets.count)] + random(48)
                    guard position < data.count else { continue }
                    data[position] = [0, 1, 0x7F, 0x80, 0xFF, UInt8(random(256))][random(6)]
                }
                guard let index = try? await load(data) else { continue }
                for track in index.tracks where track.sampleCount > 0 {
                    _ = track.resolvedEdits()
                    _ = try? track.sampleTable.canonicalSamples(range: max(0, track.sampleCount - 64)..<track.sampleCount)
                    _ = track.sampleTable.chunkInfo(forSampleIndex: track.sampleCount - 1)
                }
            }
        }
    }
}
