import MediaCore
import XCTest

final class SequenceParameterSetTests: XCTestCase {
    private func hex(_ string: String) -> Data {
        var data = Data()
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    /// x264, 1918x1080 High, SAR 4:3, three B-frames, full range.
    func testAVCFromX264() throws {
        let sps = try XCTUnwrap(AVCSequenceParameterSet(
            nal: hex("67640028acd940780227a970e6e04040280000030008000003018078c18cb0")))
        XCTAssertEqual(sps.profileIDC, 100)
        XCTAssertEqual(sps.levelIDC, 40)
        XCTAssertEqual(sps.width, 1920)
        XCTAssertEqual(sps.height, 1088)
        XCTAssertEqual(sps.crop, CropWindow(right: 2, bottom: 8))
        let aperture = try XCTUnwrap(sps.crop.cleanAperture(width: sps.width, height: sps.height))
        XCTAssertEqual(aperture.width, 1918)
        XCTAssertEqual(aperture.height, 1080)
        XCTAssertEqual(aperture.horizontalOffset, -1)
        XCTAssertEqual(aperture.verticalOffset, -4)
        let vui = try XCTUnwrap(sps.vui)
        XCTAssertEqual(vui.sampleAspectRatio, SampleAspectRatio(horizontal: 4, vertical: 3))
        XCTAssertEqual(vui.fullRange, true)
        XCTAssertEqual(vui.color, ColorDescription(primaries: 2, transfer: 2, matrix: 1))
        XCTAssertEqual(vui.bitstreamRestriction, .present(maxNumReorderFrames: 2))
        XCTAssertNil(vui.chromaSampleLocation)
        XCTAssertEqual(sps.maxNumReorderFrames, 2)
    }

    /// x265, 1918x1080 Main 10, SAR 4:3, BT.2020 matrix.
    func testHEVCFromX265() throws {
        let sps = try XCTUnwrap(HEVCSequenceParameterSet(
            nal: hex("420101022000000300900000030000030078a003c08010e75b65959a4932bc39a81010482000000300200000030301")))
        XCTAssertEqual(sps.profileIDC, 2)
        XCTAssertEqual(sps.levelIDC, 120)
        XCTAssertEqual(sps.bitDepthLuma, 10)
        XCTAssertEqual(sps.width, 1920)
        XCTAssertEqual(sps.height, 1080)
        XCTAssertEqual(sps.crop, CropWindow(right: 2))
        XCTAssertEqual(sps.maxNumReorderPics, 2)
        let vui = try XCTUnwrap(sps.vui)
        XCTAssertEqual(vui.sampleAspectRatio, SampleAspectRatio(horizontal: 4, vertical: 3))
        XCTAssertEqual(vui.fullRange, false)
        XCTAssertEqual(vui.color?.matrix, 9)
    }

    /// Sub-layer profile without level, inter-predicted short-term sets and long-term
    /// pictures with 6-bit POC LSBs, then an explicit SAR and PQ colour.
    func testHEVCSkipsReferenceSetsToReachVUI() throws {
        var w = BitWriter()
        func ue(_ value: Int) {
            let code = value + 1
            let bits = Int.bitWidth - code.leadingZeroBitCount
            w.write(0, bits: bits - 1)
            w.write(code, bits: bits)
        }
        w.write(0x4201, bits: 16)  // NAL header: SPS
        w.write(0, bits: 4)  // vps id
        w.write(1, bits: 3)  // max_sub_layers_minus1
        w.write(1, bits: 1)
        w.write(0, bits: 2); w.write(0, bits: 1); w.write(1, bits: 5)  // general profile 1
        w.write(0, bits: 32); w.write(0, bits: 32); w.write(0, bits: 16)
        w.write(93, bits: 8)  // general_level_idc
        w.write(1, bits: 1); w.write(0, bits: 1)  // sub-layer profile present, level absent
        w.write(0, bits: 14)  // reserved for sub-layers 1...7
        w.write(0, bits: 32); w.write(0, bits: 32); w.write(0, bits: 24)  // sub-layer profile, 88 bits
        ue(0)  // sps id
        ue(1)  // chroma 4:2:0
        ue(1280); ue(720)
        w.write(0, bits: 1)  // no conformance window
        ue(0); ue(0)  // bit depths
        ue(2)  // log2_max_pic_order_cnt_lsb_minus4: six bits
        w.write(1, bits: 1)  // ordering info for all sub-layers
        for reorder in [1, 3] { ue(4); ue(reorder); ue(0) }
        for _ in 0..<6 { ue(0) }
        w.write(0, bits: 1)  // scaling_list_enabled_flag
        w.write(0, bits: 2)
        w.write(0, bits: 1)  // pcm
        ue(2)  // num_short_term_ref_pic_sets
        ue(1); ue(1); ue(0); w.write(1, bits: 1); ue(0); w.write(1, bits: 1)  // set 0: one negative, one positive
        w.write(1, bits: 1); w.write(0, bits: 1); ue(0)  // set 1: predicted from set 0
        w.write(1, bits: 1); w.write(0, bits: 1); w.write(1, bits: 1); w.write(0, bits: 1); w.write(0, bits: 1)
        w.write(1, bits: 1)  // long_term_ref_pics_present_flag
        ue(2)
        for lsb in [5, 41] { w.write(lsb, bits: 6); w.write(1, bits: 1) }
        w.write(0, bits: 2)
        w.write(1, bits: 1)  // vui_parameters_present_flag
        w.write(1, bits: 1); w.write(255, bits: 8); w.write(64, bits: 16); w.write(45, bits: 16)
        w.write(0, bits: 1)  // overscan
        w.write(1, bits: 1); w.write(5, bits: 3); w.write(1, bits: 1)
        w.write(1, bits: 1); w.write(9, bits: 8); w.write(16, bits: 8); w.write(9, bits: 8)
        w.write(1, bits: 1); ue(2); ue(2)  // chroma sample location
        w.write(1, bits: 8)  // trailing bits

        let sps = try XCTUnwrap(HEVCSequenceParameterSet(nal: w.data))
        XCTAssertEqual(sps.levelIDC, 93)
        XCTAssertEqual(sps.width, 1280)
        XCTAssertEqual(sps.maxNumReorderPics, 3)
        let vui = try XCTUnwrap(sps.vui)
        XCTAssertEqual(vui.sampleAspectRatio, SampleAspectRatio(horizontal: 64, vertical: 45))
        XCTAssertEqual(vui.fullRange, true)
        XCTAssertEqual(vui.color, ColorDescription(primaries: 9, transfer: 16, matrix: 9))
        XCTAssertEqual(vui.chromaSampleLocation?.top, 2)
        XCTAssertEqual(vui.chromaSampleLocation?.bottom, 2)
    }

    func testTruncatedSPSFails() {
        XCTAssertNil(AVCSequenceParameterSet(nal: hex("67640028acd9")))
        XCTAssertNil(HEVCSequenceParameterSet(nal: hex("4201010220000003009000")))
    }

    func testAspectRatioTable() {
        XCTAssertEqual(SampleAspectRatio(aspectRatioIDC: 2), SampleAspectRatio(horizontal: 12, vertical: 11))
        XCTAssertEqual(SampleAspectRatio(aspectRatioIDC: 13), SampleAspectRatio(horizontal: 160, vertical: 99))
        XCTAssertEqual(SampleAspectRatio(aspectRatioIDC: 16), SampleAspectRatio(horizontal: 2, vertical: 1))
        XCTAssertNil(SampleAspectRatio(aspectRatioIDC: 0))
        XCTAssertNil(SampleAspectRatio(aspectRatioIDC: 17))
    }

    func testNALSplitting() {
        let a = Data([0x67, 1, 2]), b = Data([0x68, 3]), c = Data([0x65, 4, 5, 6])
        let annexB = Data([0, 0, 0, 1]) + a + Data([0, 0, 1]) + b + Data([0, 0, 0, 1]) + c
        XCTAssertEqual(NALUnits.annexB(annexB), [a, b, c])
        XCTAssertEqual(NALUnits.split(annexB, lengthSize: 4) { NALCodec.avc.type(of: $0) != 5 }, [a, b])

        var prefixed = Data()
        for unit in [a, b, c] { prefixed += Data([0, UInt8(unit.count)]) + unit }
        XCTAssertEqual(NALUnits.lengthPrefixed(prefixed, lengthSize: 2), [a, b, c])
        // A length past the end stops the walk.
        XCTAssertEqual(NALUnits.lengthPrefixed(prefixed + Data([0, 9, 1]), lengthSize: 2), [a, b, c])
        XCTAssertEqual(NALUnits.lengthPrefixed(prefixed.dropFirst(0), lengthSize: 2).count, 3)
        XCTAssertEqual(NALCodec.hevc.type(of: 0x42), 33)
    }
}
