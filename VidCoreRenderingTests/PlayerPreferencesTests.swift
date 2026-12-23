@testable import VidCore
import XCTest

final class PlayerPreferencesTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "PlayerPreferencesTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    func testResumePlaybackDefaultsToVideos() throws {
        try withDefaults { defaults in
            ResumePlayback.migrate(in: defaults)
            XCTAssertEqual(ResumePlayback.current(in: defaults), .videos)
        }
    }

    func testResumePlaybackCarriesOverTheOldSwitchOnce() throws {
        for (old, expected) in [(true, ResumePlayback.videos), (false, .never)] {
            try withDefaults { defaults in
                defaults.set(old, forKey: "resumePlayback")
                ResumePlayback.migrate(in: defaults)
                XCTAssertEqual(ResumePlayback.current(in: defaults), expected)
                // Restore Defaults must not bring the old choice back.
                defaults.removeObject(forKey: ResumePlayback.key)
                ResumePlayback.migrate(in: defaults)
                XCTAssertEqual(ResumePlayback.current(in: defaults), .videos)
            }
        }
    }

    func testResumePlaybackChoicesCoverTheirKinds() {
        let kinds = ResumePlayback.allCases.map { choice in PlayerKind.allCases.filter(choice.includes) }
        XCTAssertEqual(kinds, [[], [.video, .music], [.video], [.music]])
    }

    func testStoredSkipLengthsOutsideTheChoicesUseTheDefault() {
        XCTAssertEqual(SkipInterval.back.valid(7), 5)
        XCTAssertEqual(SkipInterval.forward.valid(30), 30)
        XCTAssertEqual(SkipInterval.arrowKeys.valid(0), 5)
        XCTAssertEqual(SkipInterval.doubleTap.valid(0), 10)
    }
}
