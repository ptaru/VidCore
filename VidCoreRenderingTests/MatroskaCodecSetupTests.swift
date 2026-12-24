import XCTest
@testable import VidCoreEngine

/// `MKVDemuxer` codec setup for tracks storing none, matching libavformat's output.
final class MatroskaCodecSetupTests: XCTestCase {
    func testAACConfigFromLegacyCodecIDs() {
        XCTAssertEqual(MatroskaCodecSetup.aacAudioSpecificConfig(
            codecID: "A_AAC/MPEG4/LC", samplingFrequency: 48000, outputSamplingFrequency: nil, channels: 2),
            Data([0x11, 0x90]))
        XCTAssertEqual(MatroskaCodecSetup.aacAudioSpecificConfig(
            codecID: "A_AAC/MPEG4/LC/SBR", samplingFrequency: 24000, outputSamplingFrequency: 48000, channels: 2),
            Data([0x13, 0x10, 0x56, 0xE5, 0x98]))
        XCTAssertEqual(MatroskaCodecSetup.aacAudioSpecificConfig(
            codecID: "A_AAC/MPEG2/MAIN", samplingFrequency: 44100, outputSamplingFrequency: nil, channels: 6),
            Data([0x0A, 0x30]))
        XCTAssertNil(MatroskaCodecSetup.aacAudioSpecificConfig(
            codecID: "A_AAC", samplingFrequency: nil, outputSamplingFrequency: nil, channels: 2))
    }

    /// Both subtitle tracks are flagged default; the first is the file's main one.
    func testFirstOfSeveralDefaultTracksIsSelected() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "hevc-srt", withExtension: "mkv"))
        let demuxers: [any MediaDemuxing] = [
            try MKVDemuxer(url: url, videoStreamIndex: -1),
            try FFmpegDemuxer(url: url, videoStreamIndex: -1, titleID: nil),
        ]
        for demuxer in demuxers {
            XCTAssertEqual(demuxer.getSubtitleTracks()?.map(\.isDefault), [true, false], "\(type(of: demuxer))")
        }
    }

    func testTTAHeaderNeedsADuration() {
        let header = MatroskaCodecSetup.ttaHeader(channels: 2, bitDepth: 16, sampleRate: 44100, durationNanoseconds: 1_000_000_000)
        XCTAssertEqual(header, Data("TTA1".utf8) + Data([1, 0, 2, 0, 16, 0, 0x44, 0xAC, 0, 0, 0x44, 0xAC, 0, 0, 0, 0, 0, 0]))
        XCTAssertNil(MatroskaCodecSetup.ttaHeader(channels: 2, bitDepth: 16, sampleRate: 44100, durationNanoseconds: nil))
    }

    func testProResFrameHeaderCountsItself() {
        XCTAssertEqual(MatroskaCodecSetup.proResFrameHeader(frameSize: 100), Data([0, 0, 0, 108]) + Data("icpf".utf8))
    }

    func testMatroskaIsRecognisedByDocTypeWhateverTheExtension() throws {
        func file(_ docType: String, named name: String) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            let type = Data(docType.utf8)
            let body = Data([0x42, 0x82, 0x80 | UInt8(type.count)]) + type
            try (Data([0x1A, 0x45, 0xDF, 0xA3, 0x80 | UInt8(body.count)]) + body).write(to: url)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            return url
        }
        XCTAssertTrue(NativeMatroskaDemuxing.handles(try file("matroska", named: "doctype-test.mks")))
        XCTAssertTrue(NativeMatroskaDemuxing.handles(try file("webm", named: "doctype-test.bin")))
        XCTAssertFalse(NativeMatroskaDemuxing.handles(try file("other", named: "doctype-test.dat")))
        XCTAssertTrue(NativeMatroskaDemuxing.handles(URL(fileURLWithPath: "/nonexistent/name.mkv")))
    }

    func testMPEG2SequenceExtradataFromPacketWithoutCodecPrivate() {
        let headers = Data([
            0, 0, 1, 0xB3, 0x78, 0x04, 0x38, 0x32, 0x49, 0x3E, 0x27, 0xA8,
            0, 0, 1, 0xB5, 0x18, 0x2C, 0x00, 0x01, 0x00, 0x00,
        ])
        let packet = headers + Data([0, 0, 1, 0xB8, 0, 8, 0, 0, 0, 0, 1, 0x00])
        XCTAssertEqual(MatroskaCodecSetup.mpeg2SequenceExtradata(fromPacket: packet), headers)
        XCTAssertEqual(MatroskaCodecSetup.mpeg2SequenceExtradata(fromPacket: headers), headers)
        XCTAssertNil(MatroskaCodecSetup.mpeg2SequenceExtradata(fromPacket: Data([0, 0, 1, 0x00, 0x57])))
    }

    func testHEVCParameterSetsMissingFromHvcCAreTakenFromTheFirstPacket() {        var header = Data(repeating: 0, count: 23)
        header[0] = 1
        header[21] = 0x03 // 4-byte NAL lengths
        XCTAssertTrue(MatroskaCodecSetup.hevcConfigurationLacksParameterSets(codecID: "V_MPEGH/ISO/HEVC", extradata: header))
        XCTAssertFalse(MatroskaCodecSetup.hevcConfigurationLacksParameterSets(codecID: "V_MPEG4/ISO/AVC", extradata: header))

        func nal(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
            let unit = [type << 1, 1] + body
            return [0, 0, 0, UInt8(unit.count)] + unit
        }
        let vps = nal(32, [0xAA]), sps = nal(33, [0xBB, 0xBC]), pps = nal(34, [0xCC]), slice = nal(19, [0xDD, 0xDE])
        let packet = Data(vps + sps + pps + slice)
        guard let record = MatroskaCodecSetup.hevcConfiguration(header, addingParameterSetsFrom: packet) else {
            return XCTFail("Expected a completed hvcC")
        }
        XCTAssertEqual(record.prefix(22), header.prefix(22))
        XCTAssertEqual(record[22], 3)
        let arrays = [UInt8](record.dropFirst(23))
        var expected: [UInt8] = []
        for (type, unit) in [(UInt8(32), vps), (33, sps), (34, pps)] {
            let body = Array(unit.dropFirst(4))
            expected += [0x80 | type, 0, 1, 0, UInt8(body.count)]
            expected += body
        }
        XCTAssertEqual(arrays, expected)
        XCTAssertNil(MatroskaCodecSetup.hevcConfiguration(header, addingParameterSetsFrom: Data(vps + slice)))
    }
}
