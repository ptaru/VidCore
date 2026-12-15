import CoreMedia
import MediaCore
import XCTest
@testable import VidCoreEngine

/// HDR10+ carried in Matroska BlockAdditions (ITU-T T.35) rather than in the bitstream.
final class HDR10PlusBlockAdditionTests: XCTestCase {
    /// The ST 2094-40 SEI payload of 1917's first UHD picture, from the T.35 country code on.
    private static let t35: [UInt8] = [
        0xb5, 0x00, 0x3c, 0x00, 0x01, 0x04, 0x01, 0x40, 0x00, 0x0c, 0x80, 0x37, 0x0a, 0x1a, 0x74, 0x0a,
        0x1b, 0x00, 0x39, 0xe4, 0x08, 0x00, 0x0c, 0x28, 0x66, 0x64, 0x50, 0x01, 0x70, 0xc8, 0x00, 0xa1,
        0x90, 0x01, 0xc6, 0x58, 0x05, 0x6a, 0xd0, 0x0a, 0x16, 0xf8, 0x0c, 0xb7, 0x18, 0x65, 0x50, 0x00,
        0x42, 0x4c, 0x3b, 0xe4, 0x9d, 0x52, 0x5e, 0x9a, 0x13, 0x16, 0xd2, 0x76, 0x6e, 0x27, 0xa7, 0x00,
    ]

    func testT35AdditionBecomesPacketHDR10PlusMatchingTheInBandParse() throws {
        let packet = try XCTUnwrap(FFmpegDemuxerPacket(streamIndex: 0, payloadSize: 4))
        XCTAssertTrue(packet.attachHDR10Plus(fromITUT35: Data(Self.t35)))
        var peak = 0.0, average = 0.0
        XCTAssertTrue(packet.getHDR10PlusPeakNits(&peak, averageNits: &average))

        // The same payload as an in-band SEI NAL, parsed by MediaCore for the hardware path.
        let nal = Data([0x4e, 0x01, 0x04, UInt8(Self.t35.count)] + Self.t35 + [0x80])
        let accessUnit = Data([0, 0, 0, UInt8(nal.count)]) + nal
        let inBand = try XCTUnwrap(HEVCInBandMetadata.extract(from: accessUnit, lengthSize: 4).hdr10Plus)
        XCTAssertEqual(peak, inBand.peakNits, accuracy: 0.5)
        XCTAssertEqual(average, inBand.averageNits, accuracy: 0.5)
        XCTAssertGreaterThan(peak, 100)
    }

    func testNativeVideoSharesPayloadWithCoreMediaAndKeepsHDR() throws {
        let block = try autoreleasepool {
            let data = Data(repeating: 0x57, count: 65_536)
            let packet = FFmpegDemuxerPacket(streamIndex: 2, videoPayload: data)
            XCTAssertNil(packet.mutablePayload)
            XCTAssertTrue(packet.attachHDR10Plus(fromITUT35: Data(Self.t35)))
            var peak = 0.0, average = 0.0
            XCTAssertTrue(packet.getHDR10PlusPeakNits(&peak, averageNits: &average))
            XCTAssertGreaterThan(peak, 100)
            let block = try XCTUnwrap(packet.createCMBlockBuffer())
            var pointer: UnsafeMutablePointer<Int8>?
            XCTAssertEqual(CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                                      totalLengthOut: nil, dataPointerOut: &pointer), noErr)
            data.withUnsafeBytes { bytes in
                XCTAssertEqual(UnsafeRawPointer(pointer), bytes.baseAddress)
            }
            return block
        }
        var byte: UInt8 = 0
        XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 65_535, dataLength: 1, destination: &byte), noErr)
        XCTAssertEqual(byte, 0x57)
    }

    func testOtherT35PayloadsAreIgnored() throws {
        let packet = try XCTUnwrap(FFmpegDemuxerPacket(streamIndex: 0, payloadSize: 4))
        var other = Self.t35
        other[5] = 0x05 // not ST 2094-40
        XCTAssertFalse(packet.attachHDR10Plus(fromITUT35: Data(other)))
        XCTAssertFalse(packet.attachHDR10Plus(fromITUT35: Data([0xb5])))
        var peak = 0.0, average = 0.0
        XCTAssertFalse(packet.getHDR10PlusPeakNits(&peak, averageNits: &average))
    }
}
