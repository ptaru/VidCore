@testable import VidCore
import XCTest

final class SoftwareUpdateTests: XCTestCase {
    private func release(_ tag: String, asset: String? = nil, preview: Bool = false) throws -> SoftwareUpdate {
        let data = try JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "draft": false, "prerelease": preview, "body": "Notes",
            "assets": [["name": asset ?? "VidCore-\(tag).dmg", "state": "uploaded"]]
        ])
        return try SoftwareUpdate(data: data)
    }

    func testRelease() throws {
        let update = try release("1.0-21")
        XCTAssertEqual(update.build, 21)
        XCTAssertEqual(update.version, "1.0")
        XCTAssertEqual(update.notes, "Notes")
        XCTAssertEqual(update.download.absoluteString, "https://github.com/ptaru/VidCore/releases/download/1.0-21/VidCore-1.0-21.dmg")
    }

    func testRejectsInvalidReleases() {
        for tag in ["1.0", "v1.0-21", "1.0-0", "../1-4", "1.2-2-beta", "1.0-999999999999999999999"] {
            XCTAssertThrowsError(try release(tag))
        }
        XCTAssertThrowsError(try release("1.0-21", asset: "VidCore-1.0-20.dmg"))
        XCTAssertThrowsError(try release("1.0-21", preview: true))
        XCTAssertThrowsError(try SoftwareUpdate(data: Data()))
    }

    func testScheduling() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let schedule = UpdateSchedule(defaults: defaults)
        let now = Date()
        let tomorrow = now.addingTimeInterval(86400)
        XCTAssertTrue(schedule.due(at: now))
        defaults.set(now, forKey: "updates.attempt")
        XCTAssertFalse(schedule.due(at: tomorrow.addingTimeInterval(-1)))
        XCTAssertTrue(schedule.due(at: tomorrow))
        XCTAssertFalse(schedule.shouldShow(20, installed: 21, manual: true, now: now))
        XCTAssertFalse(schedule.shouldShow(21, installed: 21, manual: true, now: now))
        defaults.set(22, forKey: "updates.skipped")
        XCTAssertFalse(schedule.shouldShow(22, installed: 21, manual: false, now: now))
        XCTAssertTrue(schedule.shouldShow(22, installed: 21, manual: true, now: now))
        XCTAssertTrue(schedule.shouldShow(23, installed: 21, manual: false, now: now))
        defaults.set(tomorrow, forKey: "updates.reminder")
        XCTAssertFalse(schedule.shouldShow(23, installed: 21, manual: false, now: now))
        XCTAssertTrue(schedule.shouldShow(23, installed: 21, manual: true, now: now))
        XCTAssertTrue(schedule.shouldShow(23, installed: 21, manual: false, now: tomorrow))
    }
}

private final class OfflineUpdateProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

extension SoftwareUpdateTests {
    func testOfflineDoesNotReportCachedReleaseAsCurrent() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineUpdateProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = SoftwareUpdate.Cache(data: Data(), etag: "previous")
        do {
            _ = try await SoftwareUpdate.latest(cache: cache, session: session)
            XCTFail("Expected an offline error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
    }
}
