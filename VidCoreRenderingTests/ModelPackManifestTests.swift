@testable import VidCore
import XCTest

final class ModelPackManifestTests: XCTestCase {
    private func pack(_ extra: String = "", id: String = "p", destination: String = "models") -> String {
        """
        {"id":"\(id)","title":"T","summary":"S","version":"1","license":"MIT",
         "licenseURL":"https://example.com/l","homepage":"https://example.com","destination":"\(destination)",
         "items":["F"],"archive":"F.aar","size":1,"sha256":"00"\(extra)}
        """
    }

    private func decode(_ packs: [String]) throws -> [ModelPack] {
        let json = #"{"schemaVersion":1,"packs":["# + packs.joined(separator: ",") + "]}"
        return try JSONDecoder().decode(ModelPackManifest.self, from: Data(json.utf8)).packs
    }

    func testStemSeparationFields() throws {
        let packs = try decode([pack(#","kind":"stemSeparation","stems":["vocals","instrumental"],"platforms":["macOS","iOS"]"#)])
        XCTAssertTrue(packs[0].isStemSeparation)
        XCTAssertEqual(packs[0].typeTitle, "Stem separation model")
        XCTAssertEqual(packs[0].stemsTitle, "Stems: Vocals, Instrumental")
        XCTAssertTrue(packs[0].isForThisPlatform)
    }

    func testOlderPackShapeAndUnknownKind() throws {
        let packs = try decode([pack(), pack(#","kind":"somethingNew""#, id: "q")])
        XCTAssertEqual(packs.map(\.typeTitle), ["Model", "Model"])
        XCTAssertNil(packs[0].stemsTitle)
        XCTAssertTrue(packs.allSatisfy(\.isForThisPlatform))
    }

    func testPlatformFilter() throws {
        let packs = try decode([pack(#","platforms":["iOS"]"#)])
        XCTAssertFalse(packs[0].isForThisPlatform)
    }

    /// A pack this build cannot read (a destination added later) is skipped, not fatal.
    func testUnreadablePackIsSkipped() throws {
        let packs = try decode([pack(id: "a"), pack(id: "b", destination: "future"), pack(id: "c")])
        XCTAssertEqual(packs.map(\.id), ["a", "c"])
    }

    /// A withdrawn pack stays listed, so it can be removed, without taking a shared item with it.
    func testWithdrawnPackIsListedAndRemovable() throws {
        let installed = [
            "old": InstalledModelPack(version: "1", destination: .models, items: ["Old", "F"]),
            "p": InstalledModelPack(version: "1", destination: .models, items: ["F"], title: "T"),
        ]
        let unlisted = ModelPackStore.unlisted(installed, manifest: try decode([pack()]))
        XCTAssertEqual(unlisted.map(\.id), ["old"])
        XCTAssertEqual(unlisted.first?.title, "Old, F")
        XCTAssertEqual(ModelPackStore.removableItems(of: "old", in: installed), ["Old"])
    }

    func testUpdatingAPackKeepsItemsAnotherPackUses() throws {
        let installed = [
            "p": InstalledModelPack(version: "0", destination: .models, items: ["F", "Shared", "Gone"]),
            "q": InstalledModelPack(version: "1", destination: .models, items: ["Shared"]),
        ]
        let update = try decode([pack()])[0]
        XCTAssertEqual(ModelPackStore.supersededItems(of: installed["p"], by: update, in: installed), ["Gone"])
        XCTAssertEqual(ModelPackStore.supersededItems(of: nil, by: update, in: [:]), [])
    }

    func testMinimumVersionTitle() throws {
        let packs = try decode([pack(#","minimumAppVersion":"1.0-22""#)])
        XCTAssertEqual(packs[0].minimumAppVersionTitle, "1.0 (22)")
    }
}
