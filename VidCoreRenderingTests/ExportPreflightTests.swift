import CoreVideo
import Metal
import os
import XCTest
@testable import VidCoreEngine

final class ExportPreflightTests: XCTestCase {
    private static var clipURL: URL?
    private var outputs: [URL] = []

    private func clip() async throws -> URL {
        if let url = Self.clipURL { return url }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCorePreflightFixture-\(UUID().uuidString).mov")
        try await FixtureClip.write(to: url, seconds: 1, textured: true)
        Self.clipURL = url
        return url
    }

    override class func tearDown() {
        if let url = clipURL { try? FileManager.default.removeItem(at: url) }
        super.tearDown()
    }

    override func tearDown() {
        outputs.forEach { try? FileManager.default.removeItem(at: $0) }
        super.tearDown()
    }

    private func output(_ fileExtension: String = "mkv") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCorePreflight-\(UUID().uuidString).\(fileExtension)")
        outputs.append(url)
        return url
    }

    func testDeclaredFrameRatesOutsideTheMuxersRangeAreClamped() {
        XCTAssertEqual(FFmpegMuxerVideoFormat.frameRateNumerator(23.976), 23_976)
        XCTAssertEqual(FFmpegMuxerVideoFormat.frameRateNumerator(1e9), .max)
        XCTAssertEqual(FFmpegMuxerVideoFormat.frameRateNumerator(1e300), .max)
        XCTAssertEqual(FFmpegMuxerVideoFormat.frameRateNumerator(1e-9), 1)
    }

    private func settings() -> ExportSettings {
        var settings = ExportSettings()
        settings.container = .mkv
        settings.audio = .none
        settings.range = 0...1
        return settings
    }

    private func failure(_ settings: ExportSettings) async throws -> (Error, wroteOutput: Bool) {
        let output = output()
        do {
            try await MediaExporter(source: try await clip(), output: output, settings: settings).run { _ in }
            XCTFail("The export should have failed")
            return (CancellationError(), true)
        } catch {
            return (error, FileManager.default.fileExists(atPath: output.path))
        }
    }

    // MARK: - Preflight

    func testMissingShaderFailsBeforeWriting() async throws {
        var settings = settings()
        let name = "VidCoreMissing-\(UUID().uuidString).metal"
        settings.picture.processing.userShaders = [name]
        let (error, wrote) = try await failure(settings)
        guard case .shaderUnavailable(let failed, _)? = error as? ExportError else {
            return XCTFail("Expected shaderUnavailable, got \(error)")
        }
        XCTAssertEqual(failed, name)
        XCTAssertFalse(wrote)
    }

    func testMissingLUTFailsBeforeWriting() async throws {
        var settings = settings()
        settings.picture.processing.sdrLUT = "VidCoreMissing-\(UUID().uuidString).cube"
        let (error, wrote) = try await failure(settings)
        guard case .lutUnavailable? = error as? ExportError else {
            return XCTFail("Expected lutUnavailable, got \(error)")
        }
        XCTAssertFalse(wrote)
    }

    // MARK: - Stages and progress

    /// Every requested stage is applied to every picture, counted by the renderer rather than inferred from pixels.
    func testEveryRequestedStageReachesEveryPicture() async throws {
        UserShaderLibrary.prepareDirectory()
        var settings = settings()
        settings.size = .scale(2)
        settings.picture.processing.neuralModel = "ArtCNN/ArtCNN_C4F16.mlmodelc"
        settings.picture.processing.userShaders = ["FineSharp.metal"]
        settings.picture.processing.sharpen = .medium
        let progress = OSAllocatedUnfairLock(initialState: [ExportProgress]())
        let outcome = try await MediaExporter(source: try await clip(), output: output(), settings: settings).run { update in
            progress.withLock { $0.append(update) }
        }

        XCTAssertGreaterThan(outcome.pictures, 20)
        let stages = outcome.stagePictures
        for expected in ["ArtCNN_C4F16", "FineSharp", "Sharpen"] {
            let counts = stages.filter { $0.key.contains(expected) }
            XCTAssertFalse(counts.isEmpty, "\(expected) never ran; stages: \(stages)")
            for (stage, count) in counts {
                XCTAssertEqual(count, outcome.pictures, "\(stage) ran on \(count) of \(outcome.pictures) pictures")
            }
        }

        let updates = progress.withLock { $0 }
        guard case .preparing? = updates.first?.phase else { return XCTFail("Starts by preparing") }
        XCTAssertTrue(updates.contains { if case .preparing(let step) = $0.phase { step.contains("ArtCNN") } else { false } },
                      "Says it is loading the model")
        XCTAssertTrue(updates.contains { $0.phase == .encoding && $0.stages.contains { $0.contains("ArtCNN") } },
                      "Reports the stages while encoding")
        XCTAssertEqual(updates.last?.phase, .finishing)
        XCTAssertEqual(updates.last?.pictures, outcome.pictures)
    }

    func testCopyReportsCopyingWithoutStages() async throws {
        var settings = settings()
        settings.videoCodec = .copy
        let progress = OSAllocatedUnfairLock(initialState: [ExportProgress]())
        let outcome = try await MediaExporter(source: try await clip(), output: output(), settings: settings).run { update in
            progress.withLock { $0.append(update) }
        }
        let updates = progress.withLock { $0 }
        XCTAssertTrue(updates.contains { $0.phase == .copying })
        XCTAssertTrue(updates.allSatisfy { $0.stages.isEmpty })
        XCTAssertEqual(outcome.pictures, 0)
        XCTAssertTrue(outcome.stagePictures.isEmpty)
    }

    func testRemainingTimeWaitsForARate() {
        var progress = ExportProgress(fraction: 0.01, pictures: 1, phase: .encoding, elapsed: 1)
        XCTAssertNil(progress.remaining)
        progress.fraction = 0.25
        progress.elapsed = 10
        XCTAssertEqual(try XCTUnwrap(progress.remaining), 30, accuracy: 0.001)
        progress.phase = .finishing
        XCTAssertNil(progress.remaining)
    }

    // MARK: - Errors

    func testErrorsAreMappedInOnePlace() {
        func mapped(_ domain: String, _ code: Int = 1) -> ExportError? {
            ExportError.mapped(NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: "x"])) as? ExportError
        }
        XCTAssertEqual(mapped("FFmpegDemuxer"), .cannotReadSource("x"))
        XCTAssertEqual(mapped("FFmpegMuxer"), .cannotWriteOutput("x"))
        XCTAssertEqual(mapped(NSOSStatusErrorDomain, -12902), .encoderFailed("x"))
        XCTAssertEqual(ExportError.mapped(ExportFrameRenderer.Failure.metalUnavailable) as? ExportError,
                       .renderingUnavailable("Metal is not available."))
        XCTAssertEqual(ExportError.mapped(ExportError.noVideo) as? ExportError, .noVideo)
        XCTAssertTrue(ExportError.mapped(CancellationError()) is CancellationError)
        XCTAssertTrue(ExportError.mapped(CocoaError(.fileWriteNoPermission)) is CocoaError)
    }

    // MARK: - Playback parity

    func testExportDrawsLikePlayback() async throws {
        UserShaderLibrary.prepareDirectory()
        var sharpened = VideoProcessingSettings()
        sharpened.sharpen = .medium
        sharpened.deband = .low
        var shaded = VideoProcessingSettings()
        shaded.userShaders = ["FineSharp.metal", "KrigBilateral.metal"]
        let cases: [(String, VideoProcessingSettings)] = [
            ("plain", VideoProcessingSettings()), ("sharpen and deband", sharpened), ("shaders", shaded),
        ]
        let frame = try Self.texturedFrame(width: 128, height: 96)
        for (name, processing) in cases {
            var picture = VideoPictureAdjustments()
            picture.processing = processing
            picture.processing.dither = .off
            try await assertParity(name, picture: picture, frame: frame)
        }
    }

    private func assertParity(_ name: String, picture: VideoPictureAdjustments, frame: VideoFrame) async throws {
        let source = ExportSource(
            width: 128, height: 96, frameRate: 24, duration: 1, colorPrimaries: 1, colorTransfer: 1, colorSpace: 1,
            videoStreamIndex: 0, videoCodecName: "h264")
        var settings = ExportSettings()
        settings.picture = picture
        let plan = ExportVideoPlan(settings: settings, source: source, geometry: VideoDisplayGeometry())
        let export = try ExportFrameRenderer(
            plan: plan, picture: picture, geometry: VideoDisplayGeometry(), hints: VideoColorHints())
        let playback = try XCTUnwrap(RenderingEngine())
        for engine in [export.engine, playback] {
            let failures = await engine.processor.userShaders.prepare(named: picture.processing.userShaders)
            XCTAssertTrue(failures.isEmpty, "\(name): \(failures)")
        }

        let exportBuffer = try XCTUnwrap(try export.draw(frame, upcoming: []))
        let exportPixels = try Self.readBack(export.canvas, after: exportBuffer, device: export.engine.device)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: plan.width, height: plan.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let canvas = try XCTUnwrap(playback.device.makeTexture(descriptor: descriptor))
        let target = RenderTarget(
            texture: canvas, displayPeakNits: ToneMapping.sdrPeakNits,
            colorSpace: plan.renderColorSpace, outputMode: plan.outputMode, gamut: plan.gamut)
        let playbackBuffer = try XCTUnwrap(playback.render(
            frame, to: target, geometry: VideoDisplayGeometry(), hints: VideoColorHints(),
            picture: ExportFrameRenderer.exportPicture(picture, plan: plan)))
        let playbackPixels = try Self.readBack(canvas, after: playbackBuffer, device: playback.device)

        XCTAssertEqual(export.lastStages.joined(separator: " · "), playback.processor.statistics.chain, name)
        XCTAssertEqual(exportPixels.count, playbackPixels.count)
        let worst = zip(exportPixels, playbackPixels).map { abs(Float($0) - Float($1)) }.max() ?? .infinity
        XCTAssertLessThan(worst, 1.0 / 255, "\(name): export and playback differ by \(worst)")
    }

    private static func texturedFrame(width: Int, height: Int) throws -> VideoFrame {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
        ]
        XCTAssertEqual(CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attributes as CFDictionary, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, plane)).assumingMemoryBound(to: UInt8.self)
            let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(pixels, plane) {
                for x in 0..<rowBytes {
                    base[y * rowBytes + x] = plane == 0
                        ? ((x / 5 + y / 7) % 2 == 0 ? 50 : 190)
                        : UInt8(96 + (x * 7 + y * 3) % 64)
                }
            }
        }
        return VideoFrame(pixelBuffer: pixels, presentationTime: 0, sourceDuration: 1.0 / 24)
    }

    private static func readBack(
        _ texture: MTLTexture, after commandBuffer: MTLCommandBuffer, device: MTLDevice
    ) throws -> [Float16] {
        let rowBytes = texture.width * 8
        let staging = try XCTUnwrap(device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared))
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        blit.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
            sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
            to: staging, destinationOffset: 0, destinationBytesPerRow: rowBytes,
            destinationBytesPerImage: rowBytes * texture.height)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed)
        let count = texture.width * texture.height * 4
        return Array(UnsafeBufferPointer(start: staging.contents().assumingMemoryBound(to: Float16.self), count: count))
    }
}
