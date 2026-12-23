import XCTest
@testable import VidCore
@testable import VidCoreEngine

final class SaveExportSemanticsTests: XCTestCase {
    // MARK: - PlayerEdits.matches(exported:baseline:duration:)

    func testStreamCopyMatchesTrimAndOrientationWhenPictureMatchesBaseline() {
        var baseline = PlayerEdits()
        baseline.picture.brightness = 0.1

        var edits = baseline
        edits.editRange = 1.0...5.0
        edits.geometry.rotationQuarterTurns = 1
        edits.geometry.flipHorizontal = true

        var exported = ExportSettings()
        exported.container = .mp4
        exported.videoCodec = .copy
        exported.range = 1.0...5.0
        exported.geometry.rotationQuarterTurns = 1
        exported.geometry.flipHorizontal = true

        XCTAssertTrue(edits.matches(exported: exported, baseline: baseline, duration: 10.0))
    }

    func testStreamCopyDoesNotMatchWhenPictureDiffersFromBaseline() {
        let baseline = PlayerEdits()

        var edits = baseline
        edits.picture.processing.neuralModel = "ArtCNN/ArtCNN_C4F16.mlmodelc"

        var exported = ExportSettings()
        exported.container = .mp4
        exported.videoCodec = .copy

        XCTAssertFalse(edits.matches(exported: exported, baseline: baseline, duration: 10.0))
    }

    func testStreamCopyDoesNotMatchWhenGeometryHasCropOrAspect() {
        let baseline = PlayerEdits()

        var edits = baseline
        edits.geometry.aspectRatio = .ratio16x9

        var exported = ExportSettings()
        exported.container = .mp4
        exported.videoCodec = .copy
        exported.geometry.aspectRatio = .ratio16x9

        XCTAssertFalse(edits.matches(exported: exported, baseline: baseline, duration: 10.0))
    }

    func testReencodeMatchesWhenPictureGeometryAndTrimMatch() {
        let baseline = PlayerEdits()

        var edits = baseline
        edits.editRange = 2.0...8.0
        edits.geometry.aspectRatio = .ratio16x9
        edits.picture.processing.neuralModel = "ArtCNN/ArtCNN_C4F16.mlmodelc"
        edits.picture.contrast = 1.15

        var exported = ExportSettings()
        exported.container = .mkv
        exported.videoCodec = .hevc
        exported.range = 2.0...8.0
        exported.geometry.aspectRatio = .ratio16x9
        exported.picture.processing.neuralModel = "ArtCNN/ArtCNN_C4F16.mlmodelc"
        exported.picture.contrast = 1.15
        // Playback-only / display-calibration fields should not prevent matching.
        exported.picture.comparison = .split(0.5)

        XCTAssertTrue(edits.matches(exported: exported, baseline: baseline, duration: 10.0))
    }

    func testReencodeDoesNotMatchWhenTrimDroppedOrProcessingAlteredOrGIF() {
        let baseline = PlayerEdits()

        var edits = baseline
        edits.editRange = 2.0...8.0
        edits.picture.processing.sharpen = .medium

        var droppedTrim = ExportSettings()
        droppedTrim.videoCodec = .hevc
        droppedTrim.range = nil
        droppedTrim.picture.processing.sharpen = .medium
        XCTAssertFalse(edits.matches(exported: droppedTrim, baseline: baseline, duration: 10.0))

        var alteredProcessing = ExportSettings()
        alteredProcessing.videoCodec = .hevc
        alteredProcessing.range = 2.0...8.0
        alteredProcessing.picture.processing.sharpen = .low
        XCTAssertFalse(edits.matches(exported: alteredProcessing, baseline: baseline, duration: 10.0))

        var gifExport = ExportSettings()
        gifExport.container = .gif
        gifExport.range = 2.0...8.0
        gifExport.picture.processing.sharpen = .medium
        XCTAssertFalse(edits.matches(exported: gifExport, baseline: baseline, duration: 10.0))
    }

    // MARK: - ExportController Save Mode

    @MainActor
    func testExportControllerSaveModeContainersAndCodecs() {
        let url = URL(fileURLWithPath: "/tmp/sample.mp4")
        let viewModel = PlayerViewModel(url: url)
        viewModel.player.volume = 0

        let exportController = ExportController(viewModel: viewModel)
        XCTAssertFalse(exportController.isSaving)
        XCTAssertTrue(exportController.containers.contains(.gif))
        XCTAssertTrue(exportController.codecs.contains(.copy))

        let reencodeSave = ExportController(viewModel: viewModel)
        reencodeSave.configureForSaving(copies: false, onStarted: {}, onFinished: { _, _, _ in }, onDismissed: {})
        XCTAssertTrue(reencodeSave.isSaving)
        XCTAssertTrue(reencodeSave.saveRequiresReencoding)
        XCTAssertFalse(reencodeSave.containers.contains(.gif))
        XCTAssertFalse(reencodeSave.codecs.contains(.copy))

        let copySave = ExportController(viewModel: viewModel)
        copySave.configureForSaving(copies: true, onStarted: {}, onFinished: { _, _, _ in }, onDismissed: {})
        XCTAssertTrue(copySave.isSaving)
        XCTAssertFalse(copySave.saveRequiresReencoding)
        XCTAssertFalse(copySave.containers.contains(.gif))
        XCTAssertTrue(copySave.codecs.contains(.copy))
    }

    // MARK: - PlayerViewModel Re-entrancy Guard

    @MainActor
    func testCanSaveAndCanExportAreFalseWhileSavingControllerIsActive() async throws {
        let clipURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreSaveGuard-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: clipURL) }
        try await FixtureClip.write(to: clipURL, seconds: 1, textured: false)

        let viewModel = PlayerViewModel(url: clipURL)
        viewModel.player.volume = 0
        try await viewModel.player.load(url: clipURL)
        viewModel.rebaselineEdits()

        viewModel.player.pictureAdjustments.brightness = 0.2
        XCTAssertTrue(viewModel.isEdited)
        XCTAssertTrue(viewModel.canExport)
        XCTAssertTrue(viewModel.canSave)

        viewModel.savingController = ExportController(viewModel: viewModel)
        XCTAssertFalse(viewModel.canExport)
        XCTAssertFalse(viewModel.canSave)

        viewModel.savingController = nil
        XCTAssertTrue(viewModel.canExport)
        XCTAssertTrue(viewModel.canSave)
    }
}
