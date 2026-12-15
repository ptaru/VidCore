@testable import MediaCore
import XCTest

final class BitstreamTests: XCTestCase {
    func testReadsFieldsAndExpGolombCodes() throws {
        // 101 | ue(v)=3 (00100) | se(v)=-2 (00101) | padding
        var writer = BitWriter()
        writer.write(0b101, bits: 3)
        writer.write(0b00100, bits: 5)
        writer.write(0b00101, bits: 5)
        var reader = BitReader(data: writer.data)
        XCTAssertEqual(reader.read(3), 0b101)
        XCTAssertEqual(reader.readUE(), 3)
        XCTAssertEqual(reader.readSE(), -2)
        XCTAssertEqual(reader.bitOffset, 13)
        XCTAssertEqual(reader.remainingBits, 3)
    }

    func testOptionalReadsReturnNilPastEndWithoutFlaggingOverrun() {
        var reader = BitReader(bytes: [0xFF])
        XCTAssertEqual(reader.readBits(8), 0xFF)
        XCTAssertNil(reader.readBit())
        XCTAssertNil(reader.readBits(33))
        XCTAssertFalse(reader.overrun)
    }

    func testConsumeAndSkipFlagOverrun() {
        var reader = BitReader(bytes: [0xA5], bitOffset: 4)
        XCTAssertEqual(reader.consume(4), 0x5)
        XCTAssertFalse(reader.overrun)
        XCTAssertEqual(reader.consume(1), 0)
        XCTAssertTrue(reader.overrun)

        var skipping = BitReader(bytes: [0x00, 0x00])
        skipping.skip(12)
        XCTAssertFalse(skipping.overrun)
        skipping.skip(5)
        XCTAssertTrue(skipping.overrun)
        XCTAssertEqual(skipping.remainingBits, 0)
    }

    func testWriterPadsFinalByteAndWritesMultipleBytes() {
        var writer = BitWriter()
        XCTAssertTrue(writer.data.isEmpty)
        writer.write(1, bits: 1)
        XCTAssertEqual(writer.data, Data([0x80]))
        writer.write(0x1FF, bits: 9)
        XCTAssertEqual(writer.data, Data([0xFF, 0xC0]))
    }

    func testRBSPRemovesOnlyEmulationPreventionBytes() {
        let escaped = Data([0x00, 0x00, 0x03, 0x01, 0x00, 0x00, 0x03, 0x00, 0x03, 0x03])
        XCTAssertEqual(RBSP.decode(escaped), Data([0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x03, 0x03]))
    }

    func testFourCharCode() {
        XCTAssertEqual("hvc1".fourCharCode, 0x6876_6331)
        XCTAssertNil("hvc".fourCharCode)
    }
}
