import Foundation
import XCTest
@testable import ISOBMFF

final class ISOBMFFDemuxMetadataTests: XCTestCase {
    private func be32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private func be64(_ value: UInt64) -> Data {
        be32(UInt32(value >> 32)) + be32(UInt32(truncatingIfNeeded: value))
    }

    private func box(_ type: String, _ payload: Data) -> Data {
        let fourCC = Data(type.unicodeScalars.map { UInt8($0.value) })
        return be32(UInt32(8 + payload.count)) + fourCC + payload
    }

    func testTagsCoverArtAndChapters() {
        func dataBox(_ bytes: Data, type: UInt32 = 1) -> Data {
            box("data", be32(type) + be32(0) + bytes)
        }
        let ilst = box("ilst",
                       box("\u{00A9}nam", dataBox(Data("Hello".utf8)))
                       + box("\u{00A9}ART", dataBox(Data("Artist".utf8)))
                       + box("\u{00A9}too", dataBox(Data("Encoder".utf8)))
                       + box("covr", dataBox(Data([0xFF, 0xD8, 0xFF]))))
        let meta = box("meta", be32(0) + ilst)
        let chapter1 = be64(0) + Data([3]) + Data("One".utf8)
        let chapter2 = be64(5_000_000) + Data([3]) + Data("Two".utf8)
        let chpl = box("chpl", Data([1, 0, 0, 0]) + be32(0) + Data([2]) + chapter1 + chapter2)
        let moovPayload = box("udta", meta + chpl)
        let metadata = ISOBMFFDemuxMetadata.parse(
            moovPayload: moovPayload, majorBrand: "isom", minorVersion: 512, compatibleBrands: "isomiso2")
        XCTAssertEqual(metadata.tags["major_brand"], "isom")
        XCTAssertEqual(metadata.tags["minor_version"], "512")
        XCTAssertEqual(metadata.tags["compatible_brands"], "isomiso2")
        XCTAssertEqual(metadata.tags["title"], "Hello")
        XCTAssertEqual(metadata.tags["artist"], "Artist")
        XCTAssertEqual(metadata.tags["encoder"], "Encoder")
        XCTAssertEqual(metadata.coverArt, Data([0xFF, 0xD8, 0xFF]))
        XCTAssertEqual(metadata.chapters.count, 2)
        XCTAssertEqual(metadata.chapters[0].startSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(metadata.chapters[0].title, "One")
        XCTAssertEqual(metadata.chapters[1].startSeconds, 0.5, accuracy: 1e-9)
        XCTAssertEqual(metadata.chapters[1].title, "Two")
    }
}
