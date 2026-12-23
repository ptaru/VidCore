import Foundation
import XCTest
@testable import VidCoreEngine

/// Separation and video models share the Models folder; the manifest beside a model decides which library lists it.
final class StemModelLibraryTests: XCTestCase {
    func testManifestSplitsSharedModelsFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StemLibrary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Pack")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Separator.mlpackage"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Upscaler.mlpackage"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("Separator.stems.json"))

        let video = NeuralModelLibrary.availableModels(in: root).filter { !$0.isBundled }.map(\.name)
        XCTAssertEqual(video, ["Pack/Upscaler.mlpackage"])

        let stems = StemModelLibrary.availableModels(in: root)
        XCTAssertEqual(stems.map(\.name), ["Pack/Separator.mlpackage"])
        // An unreadable manifest is listed with its problem, not dropped.
        XCTAssertFalse(stems[0].isUsable)
        XCTAssertNotNil(stems[0].problem)
    }
}
