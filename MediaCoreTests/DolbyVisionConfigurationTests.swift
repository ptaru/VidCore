import MediaCore
import XCTest

final class DolbyVisionConfigurationTests: XCTestCase {
    func testParsesProfile81Record() throws {
        // Profile 8, level 6, RPU and BL present, compatibility 1.
        let record = Data([0x01, 0x00, 0x10, 0x35, 0x10] + [UInt8](repeating: 0, count: 19))
        let configuration = try XCTUnwrap(DolbyVisionConfiguration(record: record))
        XCTAssertEqual(configuration.profile, 8)
        XCTAssertEqual(configuration.level, 6)
        XCTAssertTrue(configuration.rpuPresent)
        XCTAssertFalse(configuration.enhancementLayerPresent)
        XCTAssertTrue(configuration.baseLayerPresent)
        XCTAssertEqual(configuration.compatibilityID, 1)
        XCTAssertEqual(configuration.boxType, "dvvC")
        XCTAssertEqual(configuration.record, record)
        XCTAssertTrue(configuration.isSystemDecodable)
    }

    func testParsesCompleteBoxAndHighLevelBit() throws {
        let body = DolbyVisionConfiguration(profile: 5, level: 33, compatibilityID: 0).record
        let box = Data([0, 0, 0, 32]) + Data("dvcC".utf8) + body
        let configuration = try XCTUnwrap(DolbyVisionConfiguration(record: box))
        XCTAssertEqual(configuration.profile, 5)
        XCTAssertEqual(configuration.level, 33)
        XCTAssertEqual(configuration.boxType, "dvcC")
        XCTAssertNil(DolbyVisionConfiguration(record: Data([1, 0, 0, 0])))
    }

    func testBoxTypeFollowsProfile() {
        XCTAssertEqual(DolbyVisionConfiguration(profile: 7, level: 6, compatibilityID: 6).boxType, "dvcC")
        XCTAssertEqual(DolbyVisionConfiguration(profile: 10, level: 6, compatibilityID: 1).boxType, "dvvC")
        XCTAssertEqual(DolbyVisionConfiguration(profile: 20, level: 6, compatibilityID: 0).boxType, "dvwC")
    }

    func testSystemPresentation() {
        func id(_ profile: Int, _ compatibility: Int) -> Int? {
            DolbyVisionConfiguration.systemCompatibilityID(profile: profile, compatibilityID: compatibility)
        }
        XCTAssertEqual(id(5, 0), 1)
        XCTAssertEqual(id(7, 6), 1)
        XCTAssertEqual(id(8, 1), 1)
        XCTAssertEqual(id(8, 4), 4)
        XCTAssertNil(id(8, 2))
        XCTAssertNil(id(4, 2))

        XCTAssertTrue(DolbyVisionConfiguration(profile: 5, level: 6, compatibilityID: 0).isSystemDecodable)
        XCTAssertTrue(DolbyVisionConfiguration(profile: 8, level: 6, compatibilityID: 4).isSystemDecodable)
        XCTAssertFalse(DolbyVisionConfiguration(profile: 8, level: 6, compatibilityID: 2).isSystemDecodable)
        // Profile 7 needs its enhancement layer folded in first.
        XCTAssertFalse(
            DolbyVisionConfiguration(profile: 7, level: 6, enhancementLayerPresent: true, compatibilityID: 6)
                .isSystemDecodable)
        XCTAssertFalse(DolbyVisionConfiguration(profile: 7, level: 6, compatibilityID: 6).isSystemDecodable)
    }

    func testLevelCoversSizeAndFrameRate() {
        func level(_ width: Int, _ height: Int, _ rate: Double) -> Int? {
            DolbyVisionConfiguration.level(width: width, height: height, frameRate: rate)
        }
        XCTAssertEqual(level(1920, 1080, 24000.0 / 1001), 3)
        XCTAssertEqual(level(1920, 1080, 60), 5)
        XCTAssertEqual(level(3840, 2160, 24000.0 / 1001), 6)
        XCTAssertEqual(level(3840, 2160, 24), 6)
        XCTAssertEqual(level(3840, 2160, 60), 9)
        // Width alone can need a higher level than the pixel rate does.
        XCTAssertEqual(level(3840, 1600, 24), 6)
        XCTAssertEqual(level(7680, 4320, 60), 12)
        XCTAssertNil(level(15360, 8640, 60))
        XCTAssertNil(level(1920, 1080, 0))
    }
}
