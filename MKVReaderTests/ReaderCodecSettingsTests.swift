import XCTest
import MediaCore

final class ReaderCodecSettingsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("reader-codecs-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func exchange(_ request: Data) throws -> MCReaderCodecSettings {
        try JSONDecoder().decode(MCReaderCodecSettings.self, from: ReaderCodecStore.exchange(request, in: folder))
    }

    private func request(av1: Bool, vp9: Bool, revision: UUID) throws -> Data {
        var data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MCReaderCodecSettings())) as! [String: Any]
        data["standardAV1"] = av1
        data["standardVP9"] = vp9
        data["revision"] = revision.uuidString
        return try JSONSerialization.data(withJSONObject: data)
    }

    func testDefaultsArePrivateAndQueryIsStable() throws {
        let first = try exchange(MCReaderCodecSettings.query)
        XCTAssertFalse(first.standardAV1)
        XCTAssertFalse(first.standardVP9)
        XCTAssertEqual(try exchange(MCReaderCodecSettings.query), first)
        XCTAssertEqual(ReaderCodecStore.snapshot(in: folder), first)
    }

    func testBlindWriteBeforeAnyQueryIsRejected() throws {
        XCTAssertThrowsError(try exchange(request(av1: true, vp9: true, revision: UUID())))
        XCTAssertFalse(ReaderCodecStore.snapshot(in: folder).standardAV1)
    }

    func testChangeNeedsCurrentRevisionAndIssuesANewOne() throws {
        let current = try exchange(MCReaderCodecSettings.query)
        XCTAssertThrowsError(try exchange(request(av1: true, vp9: false, revision: UUID())))

        let changed = try exchange(request(av1: true, vp9: false, revision: current.revision))
        XCTAssertTrue(changed.standardAV1)
        XCTAssertFalse(changed.standardVP9)
        XCTAssertNotEqual(changed.revision, current.revision)
        XCTAssertEqual(ReaderCodecStore.snapshot(in: folder), changed)

        // A repeated metadata request for the same asset reads back the state.
        XCTAssertEqual(try exchange(request(av1: true, vp9: false, revision: current.revision)), changed)
        // A stale edit with different values is refused.
        XCTAssertThrowsError(try exchange(request(av1: false, vp9: true, revision: current.revision)))
    }

}
