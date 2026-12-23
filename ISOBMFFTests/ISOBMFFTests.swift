import XCTest
import Foundation
@testable import MediaReaderCore
@testable import ISOBMFF

final class DataByteSource: MediaByteSource, @unchecked Sendable {
    let data: Data
    let fileName: String
    let fileLength: Int64

    init(_ data: Data, fileName: String) {
        self.data = data
        self.fileName = fileName
        self.fileLength = Int64(data.count)
    }

    func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
        guard offset >= 0, offset <= fileLength else {
            completionHandler(nil, MediaProviderError.invalidData("Read outside source bounds"))
            return
        }
        let count = min(length, Int(fileLength - offset))
        guard count >= 0 else {
            completionHandler(nil, MediaProviderError.invalidData("Read outside source bounds"))
            return
        }
        let start = data.startIndex + Int(offset)
        completionHandler(Data(data[start..<(start + count)]), nil)
    }
}

final class ISOBMFFTests: XCTestCase {
    private func index(_ fixture: String, extension ext: String) async throws -> (ISOBMFFIndex, DetailSnapshot) {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: fixture, withExtension: ext))
        let data = try Data(contentsOf: url)
        let source = DataByteSource(data, fileName: url.lastPathComponent)
        let index = try await ISOBMFFIndexer().load(byteSource: source)
        return (index, DetailSnapshot(index: index))
    }

    private struct DetailSnapshot {
        let index: ISOBMFFIndex
        init(index: ISOBMFFIndex) { self.index = index }
    }

    func testH264AACFastStartFileIndexesVideoAndAudioWithoutReadingMediaPayload() async throws {
        let (index, _) = try await index("h264-aac", extension: "mp4")
        XCTAssertEqual(index.majorBrand, "isom")
        XCTAssertEqual(index.tracks.count, 2)
        let video = try XCTUnwrap(index.tracks.first(where: { $0.model.type == .video }))
        XCTAssertEqual(video.model.fourcc, "avc1")
        XCTAssertEqual(video.model.codec, "V_MPEG4/ISO/AVC")
        XCTAssertEqual(video.model.width, 160)
        XCTAssertEqual(video.model.height, 90)
        XCTAssertNotNil(video.model.extradata)
        XCTAssertGreaterThan(video.model.extradata?.count ?? 0, 7)
        XCTAssertEqual(video.sampleCount, 25)
        XCTAssertEqual(video.model.maxReorderFrames, 2)
        let samples = try video.canonicalSamples()
        XCTAssertEqual(samples.count, 25)
        XCTAssertTrue(samples.allSatisfy { $0.hasCanonicalTiming && $0.duration != nil })
        XCTAssertEqual(samples.first?.pts ?? -1, 0.08, accuracy: 0.001)
        XCTAssertEqual(video.editList.first?.mediaTime, 1024)
        XCTAssertTrue(samples.contains { sample in
            guard let index = samples.firstIndex(where: { $0.offset == sample.offset }), index > 0 else { return false }
            return sample.pts < samples[index - 1].pts
        }, "B-frame sample should present after a later-decoded sample")
        XCTAssertEqual(samples.first?.nextDecodeOffset, samples.dropFirst().first?.offset)
        XCTAssertEqual(samples.first?.nextDecodeTimestamp, samples.dropFirst().first?.dts)
        XCTAssertTrue(samples.contains { $0.keyframe })

        let audio = try XCTUnwrap(index.tracks.first(where: { $0.model.type == .audio }))
        XCTAssertEqual(audio.model.fourcc, "mp4a")
        XCTAssertEqual(audio.model.codec, "A_AAC")
        XCTAssertEqual(audio.model.channels, 2)
        XCTAssertEqual(audio.model.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertGreaterThan(audio.sampleCount, 40)
        XCTAssertNotNil(audio.model.extradata)
        XCTAssertNotNil(audio.model.samplesPerFrame)
        let audioSamples = try audio.canonicalSamples()
        XCTAssertEqual(audioSamples.count, audio.sampleCount)
        XCTAssertEqual(audioSamples.first?.pts ?? -1, 0, accuracy: 0.001)
        XCTAssertGreaterThan(audioSamples.first?.duration ?? 0, 0)
        XCTAssertLessThan(audioSamples.first?.duration ?? 0, 0.1)
        XCTAssertFalse(audio.editList.isEmpty)
    }

    func testMoovAtEndIsFoundByTopLevelSeek() async throws {
        let (index, _) = try await index("nofaststart", extension: "mp4")
        XCTAssertEqual(index.tracks.count, 2)
        XCTAssertEqual(index.tracks.first(where: { $0.model.type == .video })?.sampleCount, 25)
        let video = try XCTUnwrap(index.tracks.first(where: { $0.model.type == .video }))
        let samples = try video.canonicalSamples()
        XCTAssertEqual(samples.count, 25)
        XCTAssertTrue(samples.allSatisfy { $0.pts == $0.dts! })
    }

    func testVP9AndAV1SampleEntriesExposeARTDecodedConfiguration() async throws {
        let (vp9, _) = try await index("vp9", extension: "mp4")
        let vp9Track = try XCTUnwrap(vp9.tracks.first)
        XCTAssertEqual(vp9Track.model.fourcc, "vp09")
        XCTAssertEqual(vp9Track.model.codec, "V_VP9")
        XCTAssertEqual(vp9Track.model.width, 160)
        XCTAssertEqual(vp9Track.model.height, 90)
        XCTAssertNotNil(vp9Track.model.extradata)
        XCTAssertEqual(vp9Track.model.extradata?.first, 1)
        XCTAssertEqual(vp9Track.model.videoMetadata?.bitDepthLuma, 8)
        XCTAssertEqual(vp9Track.model.videoMetadata?.chromaFormat, 1)
        XCTAssertEqual(vp9Track.sampleCount, 25)
        XCTAssertEqual(try vp9Track.canonicalSamples().count, 25)

        let (av1, _) = try await index("av1", extension: "mp4")
        let av1Track = try XCTUnwrap(av1.tracks.first)
        XCTAssertEqual(av1Track.model.fourcc, "av01")
        XCTAssertEqual(av1Track.model.codec, "V_AV1")
        XCTAssertNotNil(av1Track.model.extradata)
        XCTAssertEqual(av1Track.model.videoMetadata?.bitDepthLuma, 8)
        XCTAssertEqual(av1Track.model.videoMetadata?.chromaFormat, 1)
        XCTAssertEqual(av1Track.sampleCount, 25)
        XCTAssertEqual(try av1Track.canonicalSamples().count, 25)
    }

    func testHEVCProResOpusPCMAndFragmentDetection() async throws {
        let (hevc, _) = try await index("hevc", extension: "mp4")
        let hevcTrack = try XCTUnwrap(hevc.tracks.first)
        XCTAssertEqual(hevcTrack.model.fourcc, "hvc1")
        XCTAssertEqual(hevcTrack.model.codec, "V_MPEGH/ISO/HEVC")
        XCTAssertEqual(hevcTrack.model.width, 160)
        XCTAssertEqual(hevcTrack.model.height, 90)
        XCTAssertNotNil(hevcTrack.model.extradata)
        XCTAssertEqual(hevcTrack.sampleCount, 25)

        let (prores, _) = try await index("prores", extension: "mov")
        let proresTrack = try XCTUnwrap(prores.tracks.first)
        XCTAssertEqual(proresTrack.model.codec, "V_PRORES")
        XCTAssertEqual(proresTrack.model.width, 160)
        XCTAssertEqual(proresTrack.model.height, 90)
        XCTAssertEqual(proresTrack.sampleCount, 25)

        let (opus, _) = try await index("opus", extension: "mp4")
        let opusTrack = try XCTUnwrap(opus.tracks.first)
        XCTAssertEqual(opusTrack.model.fourcc, "opus")
        XCTAssertEqual(opusTrack.model.codec, "A_OPUS")
        XCTAssertEqual(opusTrack.model.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertTrue(opusTrack.model.extradata?.starts(with: Data("OpusHead".utf8)) ?? false)
        XCTAssertGreaterThan(opusTrack.sampleCount, 10)
        XCTAssertEqual(try opusTrack.canonicalSamples().count, opusTrack.sampleCount)

        let (pcm, _) = try await index("pcm", extension: "mov")
        let pcmTrack = try XCTUnwrap(pcm.tracks.first)
        XCTAssertEqual(pcmTrack.model.codec, "A_PCM/INT/LIT")
        XCTAssertEqual(pcmTrack.model.fourcc, "lpcm")
        XCTAssertEqual(pcmTrack.model.channels, 1)
        XCTAssertEqual(pcmTrack.model.audioBitDepth, 16)
        XCTAssertEqual(pcmTrack.model.sampleRate ?? 0, 48_000, accuracy: 1)
        XCTAssertGreaterThan(pcmTrack.sampleCount, 0)

        let (fragmented, _) = try await index("fragmented", extension: "mp4")
        XCTAssertEqual(fragmented.fragmentsStatus, .containsFragments)
        XCTAssertTrue(fragmented.canContainFragments)
        XCTAssertTrue(fragmented.containsFragments)
        XCTAssertEqual(fragmented.tracks.count, 2)
        let fragmentedVideo = try XCTUnwrap(fragmented.tracks.first(where: { $0.model.type == .video }))
        XCTAssertEqual(fragmentedVideo.sampleCount, 25)
        XCTAssertEqual(try fragmentedVideo.canonicalSamples().count, 25)
        let fragmentedAudio = try XCTUnwrap(fragmented.tracks.first(where: { $0.model.type == .audio }))
        XCTAssertEqual(fragmentedAudio.sampleCount, 48)
        XCTAssertGreaterThan(fragmentedAudio.durationSeconds ?? 0, 1.0)
    }

    func testMultipleMoofFragmentsAccumulateDecodeTimesAndOffsets() async throws {
        let (index, _) = try await index("fragmented-multiple", extension: "mp4")
        XCTAssertEqual(index.fragmentsStatus, .containsFragments)
        let video = try XCTUnwrap(index.tracks.first(where: { $0.model.type == .video }))
        XCTAssertEqual(video.sampleCount, 25)
        let samples = try video.canonicalSamples()
        XCTAssertEqual(samples.count, 25)
        XCTAssertEqual(samples.first?.dts ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(samples.first?.pts ?? -1, 0.08, accuracy: 0.001)
        XCTAssertTrue(samples.allSatisfy { $0.hasCanonicalTiming && $0.duration != nil })
        XCTAssertTrue(samples.contains { $0.keyframe })
        for index in 1..<samples.count {
            XCTAssertGreaterThan(samples[index].offset, samples[index - 1].offset)
            XCTAssertGreaterThan(samples[index].dts ?? 0, samples[index - 1].dts ?? 0)
            XCTAssertEqual(samples[index - 1].nextDecodeOffset, samples[index].offset)
            XCTAssertEqual(samples[index - 1].nextDecodeTimestamp ?? .nan, samples[index].dts ?? .nan, accuracy: 1e-9)
        }
        let audio = try XCTUnwrap(index.tracks.first(where: { $0.model.type == .audio }))
        XCTAssertEqual(audio.sampleCount, 48)
        XCTAssertEqual(try audio.canonicalSamples().count, 48)
        XCTAssertGreaterThan(audio.durationSeconds ?? 0, 1.0)
    }

    func testSyntheticEditListAndCompositionOffsets() throws {
        func u32(_ value: UInt32) -> Data { Data([UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]) }
        func i32(_ value: Int32) -> Data { u32(UInt32(bitPattern: value)) }
        func box(_ type: String, _ payload: Data) -> Data {
            u32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
        }
        let stts = box("stts", u32(0) + u32(1) + u32(3) + u32(100))
        let ctts = box("ctts", u32(0) + u32(1) + u32(3) + u32(10))
        let stsc = box("stsc", u32(0) + u32(1) + u32(1) + u32(3) + u32(1))
        let stsz = box("stsz", u32(0) + u32(0) + u32(3) + u32(10) + u32(20) + u32(30))
        let stco = box("stco", u32(0) + u32(1) + u32(1000))
        let stss = box("stss", u32(0) + u32(1) + u32(1))
        let stbl = stts + ctts + stsc + stsz + stco + stss
        let table = try ISOSampleTable.parse(data: stbl, stblRange: 0..<stbl.count,
                                             mediaTimescale: 1000)
        XCTAssertEqual(table.sampleCount, 3)
        XCTAssertEqual(table.offsets, [1000, 1010, 1030])
        XCTAssertEqual(table.sizes, [10, 20, 30])
        XCTAssertEqual(table.syncFlags, [1, 0, 0])
        let samples = try table.canonicalSamples()
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(samples[0].pts, 0.01, accuracy: 1e-9)
        XCTAssertEqual(samples[0].dts ?? 0, 0, accuracy: 1e-9)
        XCTAssertEqual(samples[1].pts, 0.11, accuracy: 1e-9)
        XCTAssertEqual(samples[1].dts ?? 0, 0.1, accuracy: 1e-9)
        XCTAssertEqual(samples[2].pts, 0.21, accuracy: 1e-9)
        XCTAssertEqual(samples[2].dts ?? 0, 0.2, accuracy: 1e-9)
        XCTAssertEqual(samples[0].nextDecodeOffset, 1010)
        XCTAssertEqual(samples[0].nextDecodeTimestamp ?? 0, 0.1, accuracy: 1e-9)
        XCTAssertEqual(samples[2].duration ?? 0, 0.1, accuracy: 1e-9)

        // Signed negative composition offsets in both versions: v1 per spec; v0 as AVFoundation/libavformat write them.
        for version in [UInt32(0), UInt32(0x01000000)] {
            let cttsSigned = box("ctts", u32(version) + u32(1) + u32(3) + i32(-10))
            let stblSigned = stts + cttsSigned + stsc + stsz + stco + stss
            let signedTable = try ISOSampleTable.parse(data: stblSigned, stblRange: 0..<stblSigned.count,
                                                       mediaTimescale: 1000)
            XCTAssertEqual(signedTable.compositionOffsets, [-10, -10, -10])
            XCTAssertEqual(try signedTable.canonicalSamples().map(\.pts), [-0.01, 0.09, 0.19])
        }

        // Playback parse path skips per-sample presentation durations; span and samples match.
        let reorderedCtts = box("ctts", u32(0) + u32(3) + u32(1) + i32(0) + u32(1) + i32(50) + u32(1) + i32(-25))
        let reorderedStbl = stts + reorderedCtts + stsc + stsz + stco + stss
        let fullTable = try ISOSampleTable.parse(data: reorderedStbl, stblRange: 0..<reorderedStbl.count,
                                                 mediaTimescale: 1000)
        let fastTable = try ISOSampleTable.parse(data: reorderedStbl, stblRange: 0..<reorderedStbl.count,
                                                 mediaTimescale: 1000, computePresentationDurations: false)
        XCTAssertEqual(fastTable.minimumPresentationTicks, fullTable.minimumPresentationTicks)
        XCTAssertEqual(fastTable.presentationEndTicks, fullTable.presentationEndTicks)
        XCTAssertEqual(fastTable.presentationDurationTicks, fullTable.presentationDurationTicks)
        XCTAssertEqual(fastTable.decodeStarts, fullTable.decodeStarts)
        XCTAssertEqual(fastTable.compositionOffsets, fullTable.compositionOffsets)
        XCTAssertEqual(fastTable.offsets, fullTable.offsets)
        XCTAssertEqual(fastTable.sizes, fullTable.sizes)
        let fullCanonical = try fullTable.canonicalSamples()
        let fastCanonical = try fastTable.canonicalSamples()
        XCTAssertEqual(fastCanonical.map(\.pts), fullCanonical.map(\.pts))
        XCTAssertEqual(fastCanonical.map(\.presentationDurationSeconds),
                       fullCanonical.map(\.presentationDurationSeconds))

        let noCTSStts = box("stts", u32(0) + u32(1) + u32(3) + u32(100))
        let plainStbl = noCTSStts + stsc + stsz + stco + stss
        let plain = try ISOSampleTable.parse(data: plainStbl, stblRange: 0..<plainStbl.count,
                                             mediaTimescale: 1000)
        let plainSamples = try plain.canonicalSamples()
        XCTAssertEqual(plainSamples.map(\.pts), [0, 0.1, 0.2])

        let count = 10_000
        let bigOffsets = (0..<count).map { Int64($0 * 4) }
        let big = try ISOSampleTable(timescale: 1000, durations: ISORunColumn(repeating: 1, count: count),
                                     compositionOffsets: ISORunColumn(repeating: 0, count: count),
                                     offsets: ISORunColumn(bigOffsets), sizes: ISORunColumn(repeating: 4, count: count),
                                     syncFlags: ISORunColumn(repeating: 1, count: count))
        let slice = try big.canonicalSamples(range: 100..<200)
        XCTAssertEqual(slice.count, 100)
        XCTAssertEqual(slice[0].pts, 0.1, accuracy: 1e-9)
        XCTAssertEqual(slice[0].nextDecodeOffset, bigOffsets[101])
        XCTAssertEqual(slice[0].nextDecodeTimestamp ?? 0, 0.101, accuracy: 1e-9)
        let headWindow = big.windowRange(targetSeconds: nil, timeline: .decode,
                                         continuationDirection: nil, anchorIndex: nil, maxSamples: 4096)
        XCTAssertEqual(headWindow, 0..<4096)
        let tailWindow = big.windowRange(targetSeconds: .infinity, timeline: .decode,
                                         continuationDirection: nil, anchorIndex: nil, maxSamples: 4096)
        XCTAssertEqual(tailWindow, (count - 4096)..<count)
        let centerWindow = big.windowRange(targetSeconds: 5.0, timeline: .presentation,
                                           continuationDirection: nil, anchorIndex: nil, maxSamples: 4096)
        XCTAssertEqual(centerWindow.count, 4096)
        XCTAssertTrue(centerWindow.contains(5000))
        let forwardWindow = big.windowRange(targetSeconds: 2.0, timeline: .decode,
                                            continuationDirection: .forward,
                                            anchorIndex: 2000, maxSamples: 4096)
        XCTAssertEqual(forwardWindow.count, 4096)
        XCTAssertTrue(forwardWindow.contains(2000))
        XCTAssertGreaterThan(forwardWindow.upperBound - 2000, 2000 - forwardWindow.lowerBound)
        let backwardWindow = big.windowRange(targetSeconds: 8.0, timeline: .decode,
                                             continuationDirection: .backward,
                                             anchorIndex: 8000, maxSamples: 4096)
        XCTAssertEqual(backwardWindow.count, 4096)
        XCTAssertTrue(backwardWindow.contains(8000))
        XCTAssertGreaterThan(8000 - backwardWindow.lowerBound, backwardWindow.upperBound - 8000)
    }

    func testPCMISOEntriesAndEncryptionRejection() async throws {
        let (ipcm, _) = try await index("pcm-ipcm", extension: "mp4")
        let ipcmTrack = try XCTUnwrap(ipcm.tracks.first)
        XCTAssertEqual(ipcmTrack.model.fourcc, "lpcm")
        XCTAssertEqual(ipcmTrack.model.codec, "A_PCM/INT/LIT")
        XCTAssertEqual(ipcmTrack.model.audioBitDepth, 16)
        XCTAssertGreaterThan(ipcmTrack.sampleCount, 0)
        XCTAssertEqual(try ipcmTrack.canonicalSamples().count, ipcmTrack.sampleCount)

        let (fpcm, _) = try await index("pcm-fpcm", extension: "mp4")
        let fpcmTrack = try XCTUnwrap(fpcm.tracks.first)
        XCTAssertEqual(fpcmTrack.model.fourcc, "lpcm")
        XCTAssertEqual(fpcmTrack.model.codec, "A_PCM/FLOAT/IEEE")
        XCTAssertEqual(fpcmTrack.model.audioBitDepth, 32)

        var encrypted = Data(count: 8 + 78)
        encrypted.replaceSubrange(0..<4, with: [0, 0, 0, UInt8(truncatingIfNeeded: encrypted.count)])
        encrypted.replaceSubrange(4..<8, with: Data("encv".utf8))
        let header = try ISOBoxParser.parseHeader(in: encrypted, start: 0, limit: encrypted.count)
        do {
            _ = try ISOSampleEntryParser.parse(data: encrypted, entry: header, handlerType: "vide")
            XCTFail("Expected encrypted sample entry rejection")
        } catch let error as ISOBoxError {
            if case .unsupported = error {} else { XCTFail("Unexpected error \(error)") }
        }
    }

    func testMultipleIdenticalSampleDescriptionsAreAcceptedWhenReferenced() throws {
        func u32(_ value: UInt32) -> Data { Data([UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]) }
        func box(_ type: String, _ payload: Data) -> Data {
            u32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
        }
        let stts = box("stts", u32(0) + u32(1) + u32(2) + u32(100))
        let stsc = box("stsc", u32(0) + u32(1) + u32(1) + u32(2) + u32(2))
        let stsz = box("stsz", u32(0) + u32(0) + u32(2) + u32(10) + u32(10))
        let stco = box("stco", u32(0) + u32(1) + u32(1000))
        let stbl = stts + stsc + stsz + stco
        let accepted = try ISOSampleTable.parse(data: stbl, stblRange: 0..<stbl.count,
                                               mediaTimescale: 1000,
                                               maxSampleDescriptionIndex: 2)
        XCTAssertEqual(accepted.sampleCount, 2)
        XCTAssertThrowsError(try ISOSampleTable.parse(data: stbl, stblRange: 0..<stbl.count,
                                                      mediaTimescale: 1000))
    }


    func testPresentationDurationsDependencyFlagsAndFragmentMetadata() async throws {
        let (h264, _) = try await index("h264-aac", extension: "mp4")
        let video = try XCTUnwrap(h264.tracks.first(where: { $0.model.type == .video }))
        XCTAssertEqual(video.model.nominalFPS ?? 0, 25.0, accuracy: 0.001)
        let samples = try video.canonicalSamples()
        let ordered = samples.sorted { $0.pts < $1.pts }
        for i in 0..<(ordered.count - 1) {
            let expected = ordered[i + 1].pts - ordered[i].pts
            XCTAssertEqual(ordered[i].presentationDurationSeconds ?? 0, expected, accuracy: 1e-9)
        }
        let chunk = try XCTUnwrap(video.sampleTable.chunkInfo(forSampleIndex: 0))
        XCTAssertEqual(chunk.sampleIndexInChunk, 0)
        XCTAssertGreaterThanOrEqual(chunk.sampleCount, 1)
        XCTAssertEqual(chunk.range.upperBound - chunk.range.lowerBound,
                       video.sampleTable.chunks[0].length)

        let (hevc, _) = try await index("hevc", extension: "mp4")
        let hevcTrack = try XCTUnwrap(hevc.tracks.first)
        let hevcSamples = try hevcTrack.canonicalSamples()
        XCTAssertTrue(hevcSamples[0].indicatesDependsOnOthers)
        XCTAssertFalse(hevcSamples[0].dependsOnOthersOverride ?? true)
        XCTAssertTrue(hevcSamples[1].dependsOnOthersOverride ?? false)
        XCTAssertTrue(hevcSamples[3].isDroppable)
        XCTAssertFalse(hevcSamples[1].isDroppable)

        let (fragmented, _) = try await index("fragmented", extension: "mp4")
        let fragmentedVideo = try XCTUnwrap(fragmented.tracks.first(where: { $0.model.type == .video }))
        let fragmentedAudio = try XCTUnwrap(fragmented.tracks.first(where: { $0.model.type == .audio }))
        XCTAssertEqual(fragmentedVideo.durationSeconds ?? 0, 1.08, accuracy: 0.001)
        XCTAssertEqual(fragmentedVideo.model.nominalFPS ?? 0, 25.0, accuracy: 0.001)
        XCTAssertEqual(fragmentedAudio.model.nominalFPS ?? 0, 48.0 * 48_000.0 / 51_840.0, accuracy: 0.001)
        let fragmentedSamples = try fragmentedVideo.canonicalSamples()
        XCTAssertTrue(fragmentedSamples[1].indicatesDependsOnOthers)
        XCTAssertTrue(fragmentedSamples[1].dependsOnOthersOverride ?? false)
        XCTAssertFalse(fragmentedSamples[1].isDroppable)
    }

    func testSeekableFixtureHasMultipleKeyframesAndReordering() async throws {
        let (index, _) = try await index("seekable", extension: "mp4")
        let video = try XCTUnwrap(index.tracks.first(where: { $0.model.type == .video }))
        XCTAssertEqual(video.sampleCount, 75)
        XCTAssertEqual(video.durationSeconds ?? 0, 3.0, accuracy: 0.05)
        let samples = try video.canonicalSamples()
        XCTAssertEqual(samples.count, 75)
        XCTAssertGreaterThanOrEqual(samples.filter(\.keyframe).count, 15)
        XCTAssertTrue(samples.contains { sample in
            guard let idx = samples.firstIndex(where: { $0.offset == sample.offset }), idx > 0 else { return false }
            return sample.pts < samples[idx - 1].pts
        })
        for i in 1..<samples.count {
            XCTAssertGreaterThan(samples[i].dts ?? 0, samples[i - 1].dts ?? 0)
            XCTAssertEqual(samples[i - 1].nextDecodeTimestamp ?? .nan, samples[i].dts ?? .nan, accuracy: 1e-9)
        }
    }
}
