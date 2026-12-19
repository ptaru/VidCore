import AVFoundation
import ImageIO
import os
import Metal
import XCTest
@testable import VidCore
@testable import VidCoreEngine

final class ExportPlanningTests: XCTestCase {
    private let hdr10 = ExportSource(
        width: 3840, height: 2160, frameRate: 24, duration: 60, colorPrimaries: 9, colorTransfer: 16,
        colorSpace: 9, doviProfile: nil, videoStreamIndex: 0, videoCodecName: "hevc",
        audio: [.init(streamIndex: 1, codecName: "truehd")])
    private let anime = ExportSource(
        width: 1280, height: 720, frameRate: 24000.0 / 1001, duration: 1400, colorPrimaries: 1,
        colorTransfer: 1, colorSpace: 1, doviProfile: nil, videoStreamIndex: 0, videoCodecName: "h264")
    private let holdsAll: (ExportContainer, String) -> Bool = { _, _ in true }

    func testAutomaticColorFollowsSourceCodecAndContainer() {
        var settings = ExportSettings()
        var profile5 = hdr10
        profile5.doviProfile = 5
        XCTAssertEqual(settings.color(for: profile5), .dolbyVision)
        XCTAssertEqual(settings.color(for: hdr10), .pq)
        settings.container = .mov
        XCTAssertEqual(settings.color(for: profile5), .pq, "MOV can't carry dvcC")
        settings.videoCodec = .h264
        XCTAssertEqual(settings.color(for: hdr10), .sdr, "H.264 exports are 8-bit SDR")
        settings.container = .gif
        XCTAssertEqual(settings.color(for: hdr10), .sdr)
    }

    func testChromaSitingFollowsTheSource() {
        var topLeft = hdr10
        topLeft.chromaLocation = 3
        let settings = ExportSettings()
        let plan = ExportVideoPlan(settings: settings, source: topLeft, geometry: VideoDisplayGeometry())
        XCTAssertTrue(plan.chromaTopLeft)
        XCTAssertEqual(plan.chromaLocation, 3)
        XCTAssertEqual(plan.cvChromaLocation, kCVImageBufferChromaLocation_TopLeft)
        XCTAssertFalse(ExportVideoPlan(settings: settings, source: hdr10, geometry: VideoDisplayGeometry()).chromaTopLeft,
                       "Unspecified siting is written left")
        var proRes = settings
        proRes.videoCodec = .proRes422HQ
        XCTAssertFalse(ExportVideoPlan(settings: proRes, source: topLeft, geometry: VideoDisplayGeometry()).chromaTopLeft,
                       "4:2:2 has no vertical siting")
    }

    func testEditsIgnoreComparisonAndDisplayCalibration() {
        var picture = VideoPictureAdjustments()
        let original = PlayerEdits(picture: PlayerEdits.editable(picture))
        picture.comparison = .split(0.5)
        picture.processing.hdrTargetPeakNits = 1000
        XCTAssertEqual(PlayerEdits(picture: PlayerEdits.editable(picture)), original)

        picture.brightness = 0.2
        let edited = PlayerEdits(picture: PlayerEdits.editable(picture))
        XCTAssertNotEqual(edited, original)
        XCTAssertEqual(PlayerEdits.actionName(from: original, to: edited), "Picture Adjustment")

        // Restoring keeps the window's comparison and calibration.
        let restored = original.applying(to: picture)
        XCTAssertEqual(restored.brightness, 0)
        XCTAssertEqual(restored.comparison, .split(0.5))
        XCTAssertEqual(restored.processing.hdrTargetPeakNits, 1000)
    }

    func testDelaysUndoButOnlyOutputChangesEdit() {
        let original = PlayerEdits(videoTrackID: 1)
        var delayed = original
        delayed.delays.audio = 0.25
        XCTAssertNotEqual(delayed, original, "delays are undo steps")
        XCTAssertTrue(delayed.changesSameOutput(as: original), "but saves don't apply them")
        XCTAssertEqual(PlayerEdits.actionName(from: original, to: delayed), "Audio Delay")
        delayed.delays.subtitle = -1
        XCTAssertEqual(PlayerEdits.actionName(from: PlayerEdits(videoTrackID: 1, delays: .init(audio: 0.25)), to: delayed), "Subtitle Delay")

        let otherTrack = PlayerEdits(videoTrackID: 2)
        XCTAssertFalse(otherTrack.changesSameOutput(as: original), "the video track is what a save writes")
        XCTAssertEqual(PlayerEdits.actionName(from: original, to: otherTrack), "Video Track")
    }

    func testPlaybackOnlyProcessingIsNotAnEdit() {
        var picture = VideoPictureAdjustments()
        let original = PlayerEdits.editable(picture)
        picture.processing.smoothMotion = true
        picture.processing.frameInterpolation = true
        picture.processing.superResolution = true
        picture.processing.adaptiveQuality.toggle()
        picture.processing.matchDisplayRefreshRate = true
        XCTAssertEqual(PlayerEdits.editable(picture), original)
        picture.processing.deband = .high
        XCTAssertNotEqual(PlayerEdits.editable(picture), original)
    }

    /// Exports render the first picture straight away, so shaders must be ready before it, not compiled in the background.
    func testPreparedShadersAreServedImmediately() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreShaderPrepare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = """
            //!HOOK LUMA
            float4 hook(texture2d<float> y, texture2d<float> luma, sampler smp,
                        float2 pos, constant VideoHookContext &ctx) {
                return y.sample(smp, pos);
            }
            """
        try source.write(to: directory.appendingPathComponent("named.metal"), atomically: true, encoding: .utf8)
        let companion = directory.appendingPathComponent("Model.metal")
        try source.write(to: companion, atomically: true, encoding: .utf8)

        let cache = UserShaderCache(device: device, directory: directory)
        await cache.prepare(named: ["named.metal"])
        XCTAssertEqual(cache.shaders(named: ["named.metal"]).count, 1)
        XCTAssertNil(UserShaderCache(device: device, directory: directory).shader(at: companion),
                     "an unprepared cache only starts compiling")
        await cache.prepare(at: companion)
        XCTAssertNotNil(cache.shader(at: companion))
    }

    @MainActor func testSaveKeepsTheSourceContainer() {
        let container = { (ext: String) in ExportContainer.forSaving(URL(fileURLWithPath: "/clip.\(ext)")) }
        XCTAssertEqual(container("mp4"), .mp4)
        XCTAssertEqual(container("M4V"), .mp4)
        XCTAssertEqual(container("mov"), .mov)
        XCTAssertEqual(container("mkv"), .mkv)
        XCTAssertEqual(container("webm"), .mkv, "formats exports can't write go to Matroska")
        XCTAssertEqual(container("ts"), .mkv)
    }

    @MainActor func testEffectiveTrimSelectionIgnoresFullVideoRange() {
        XCTAssertNil(ExportSettings.effectiveTrimSelection(nil, duration: 60))
        XCTAssertNil(ExportSettings.effectiveTrimSelection(0...60, duration: 60))
        XCTAssertNil(ExportSettings.effectiveTrimSelection(0...65, duration: 60))
        XCTAssertEqual(ExportSettings.effectiveTrimSelection(0...59.5, duration: 60), 0...59.5)
        XCTAssertEqual(ExportSettings.effectiveTrimSelection(0.5...60, duration: 60), 0.5...60)
        XCTAssertEqual(ExportSettings.effectiveTrimSelection(5...20, duration: 60), 5...20)
    }

    func testLevel5ActiveAreaIsMaskedOnlyWhenAsked() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &buffer)
        let frame = VideoFrame(
            pixelBuffer: try XCTUnwrap(buffer), presentationTime: 0,
            activeArea: DolbyVisionActiveArea(left: 0, right: 0, top: 4, bottom: 4))
        XCTAssertEqual(VideoProcessingSettings().blackBars, .off)
        XCTAssertEqual(VideoProcessingSettings().blackBarSource, .metadata)
        XCTAssertEqual(frame.activeArea?.rect(width: 64, height: 36), SIMD4(0, 4 / 36, 1, 28 / 36))
        XCTAssertEqual(RenderingEngine.activeAreaBounds(for: frame, width: 64, height: 36), SIMD4(0, 0, 64, 36))
        XCTAssertEqual(
            RenderingEngine.activeAreaBounds(for: frame.maskingActiveArea(true), width: 64, height: 36),
            SIMD4(0, 4, 64, 32))
        // Cropping still reads the metadata.
        XCTAssertNotNil(frame.activeArea)
    }

    func testProblemsExplainImpossibleSettings() {
        var settings = ExportSettings()
        settings.dynamicRange = .dolbyVision
        settings.videoCodec = .proRes422HQ
        settings.container = .mov
        XCTAssertEqual(settings.problems(for: anime, containerHolds: holdsAll), [
            .dolbyVisionNeedsHEVC, .dolbyVisionNeedsMP4OrMatroska, .dolbyVisionNeedsDolbyVisionOrHDR10PlusSource,
        ])

        settings = ExportSettings()
        settings.videoCodec = .copy
        settings.size = .scale(2)
        XCTAssertEqual(settings.problems(for: anime, containerHolds: holdsAll), [.copyCannotProcess])

        settings = ExportSettings()
        settings.dynamicRange = .hdr10
        XCTAssertEqual(settings.problems(for: anime, containerHolds: holdsAll), [.hdrNeedsHDRSource])

        settings = ExportSettings()
        let mp4HoldsNoTrueHD: (ExportContainer, String) -> Bool = { $1 != "truehd" }
        XCTAssertEqual(settings.problems(for: hdr10, containerHolds: mp4HoldsNoTrueHD),
                       [.trackNotInContainer(codecName: "truehd", .mp4)])
        settings.audio = .none
        XCTAssertEqual(settings.problems(for: hdr10, containerHolds: mp4HoldsNoTrueHD), [])
    }

    func testMatroskaSupportsSRTAndDecoderCodecNames() {
        // Demuxers report decoder names such as "srt" (AV_CODEC_ID_SUBRIP) and "dca" (AV_CODEC_ID_DTS);
        // Matroska supports them even when the legacy muxer descriptor name (AV_CODEC_ID_SRT) is not.
        XCTAssertTrue(ExportContainer.mkv.holds(codecNamed: "srt"))
        XCTAssertTrue(ExportContainer.mkv.holds(codecNamed: "subrip"))
        XCTAssertTrue(ExportContainer.mkv.holds(codecNamed: "ass"))
        XCTAssertTrue(ExportContainer.mkv.holds(codecNamed: "ssa"))
        XCTAssertTrue(ExportContainer.mkv.holds(codecNamed: "dca"))
        XCTAssertFalse(ExportContainer.mp4.holds(codecNamed: "srt"))
        XCTAssertFalse(ExportContainer.mp4.holds(codecNamed: "subrip"))

        var source = anime
        source.subtitles = [.init(streamIndex: 2, codecName: "srt")]
        var settings = ExportSettings()
        settings.container = .mkv
        settings.videoCodec = .copy
        settings.subtitles = .all
        XCTAssertEqual(settings.problemMessages(for: source), [])

        settings.container = .mp4
        XCTAssertEqual(settings.problemMessages(for: source), [
            "MPEG-4 files can't hold SRT tracks. Leave the track out or choose Matroska.",
        ])
    }

    func testDolbyVisionNeedsConvertibleDynamicMetadata() {
        func source(transfer: Int, profile: Int? = nil, compatibility: Int? = nil, hdr10Plus: Bool? = nil) -> ExportSource {
            var source = hdr10
            source.colorTransfer = transfer
            source.doviProfile = profile
            source.doviCompatibilityID = compatibility
            source.hasHDR10Plus = hdr10Plus
            return source
        }
        XCTAssertFalse(anime.canExportDolbyVision, "SDR")
        XCTAssertFalse(source(transfer: 18).canExportDolbyVision, "HLG")
        XCTAssertFalse(source(transfer: 16, hdr10Plus: false).canExportDolbyVision, "ordinary HDR10")
        XCTAssertTrue(source(transfer: 16, hdr10Plus: true).canExportDolbyVision, "HDR10+")
        XCTAssertTrue(source(transfer: 16).canExportDolbyVision, "unknown HDR10+, checked per picture")
        XCTAssertTrue(source(transfer: 2, profile: 5, compatibility: 0).canExportDolbyVision, "Profile 5")
        XCTAssertTrue(source(transfer: 16, profile: 7, compatibility: 6).canExportDolbyVision, "Profile 7")
        XCTAssertTrue(source(transfer: 16, profile: 8, compatibility: 1).canExportDolbyVision, "Profile 8.1")
        XCTAssertFalse(source(transfer: 18, profile: 8, compatibility: 4).canExportDolbyVision, "Profile 8.4")

        var settings = ExportSettings()
        settings.dynamicRange = .dolbyVision
        XCTAssertEqual(settings.problems(for: source(transfer: 16, hdr10Plus: false), containerHolds: holdsAll),
                       [.dolbyVisionNeedsDolbyVisionOrHDR10PlusSource])
        settings.picture.processing.hdrLUT = "grade.cube"
        XCTAssertEqual(settings.problems(for: source(transfer: 16, profile: 8, compatibility: 1), containerHolds: holdsAll),
                       [.dolbyVisionCannotApplyLUT])
        // Automatic doesn't pick Dolby Vision for a profile it can't convert.
        XCTAssertEqual(ExportSettings().color(for: source(transfer: 18, profile: 8, compatibility: 4)), .pq)
    }

    func testNativeDolbyVisionPathOnlyWhenItAppliesEverything() {
        var source = hdr10
        source.doviProfile = 8
        source.doviCompatibilityID = 1
        var settings = ExportSettings()
        let geometry = VideoDisplayGeometry(sourceAspect: 16.0 / 9)
        let plan = ExportVideoPlan(settings: settings, source: source, geometry: geometry)
        let native = SIMD2(3840, 2160)
        XCTAssertTrue(settings.rendersDolbyVisionNatively(plan: plan, orientedSize: native))
        settings.picture.processing.deband = .medium
        XCTAssertTrue(settings.rendersDolbyVisionNatively(plan: plan, orientedSize: native), "PQ-domain filters run natively")
        settings.picture.processing.neuralModel = "ArtCNN/ArtCNN_C4F16.mlmodelc"
        XCTAssertFalse(settings.rendersDolbyVisionNatively(plan: plan, orientedSize: native))
        settings.picture.processing.neuralModel = nil
        settings.picture.watermarkMatte = WatermarkMatte(
            normalizedROI: CGRect(x: 0, y: 0, width: 0.1, height: 0.1), origin: .zero, size: SIMD2(1, 1),
            alpha: [0.5], color: SIMD3(1, 1, 1), gamma: 1)
        XCTAssertFalse(settings.rendersDolbyVisionNatively(plan: plan, orientedSize: native))
        XCTAssertFalse(ExportSettings().rendersDolbyVisionNatively(plan: plan, orientedSize: SIMD2(1920, 1080)))
    }

    func testFrameIntervalsFollowTimestampsAndTrim() {
        let range = 10.0...11.0
        func interval(_ start: Double, _ next: Double?) -> (Int64, Int64) {
            let result = MediaExporter.interval(of: start, next: next, range: range, frameRate: 24)
            return (result.presentation.value, result.duration.value)
        }
        // A frame showing at the trim start is clipped to it.
        XCTAssertTrue(interval(9.99, 10.02) == (0, 1800))
        // VFR frames shorter than the nominal 1/24 s keep their length.
        XCTAssertTrue(interval(10.5, 10.51) == (45_000, 900))
        // The last frame ends at the trim end, not a nominal duration later.
        XCTAssertTrue(interval(10.99, nil) == (89_100, 900))
        XCTAssertTrue(interval(10.99, 11.5) == (89_100, 900))
        // Missing or invalid intervals fall back to the nominal duration.
        XCTAssertTrue(interval(10.5, 10.5) == (45_000, 3750))
        // Durations tile without gaps or rounding drift.
        var end: Int64 = 0
        var time = 10.0
        while time < 11 - 1e-9 {
            let next = time + 1001.0 / 30000
            let (start, duration) = interval(time, next)
            XCTAssertEqual(start, end)
            end = start + duration
            time = next
        }
        XCTAssertEqual(end, 90_000)
    }

    func testPlanSizesKeepAspectInEvenPixels() {
        let geometry = VideoDisplayGeometry(sourceAspect: 1280.0 / 720)
        func size(_ size: ExportSize) -> (Int, Int) {
            ExportVideoPlan.size(size, source: anime, geometry: geometry)
        }
        XCTAssertTrue(size(.source) == (1280, 720))
        XCTAssertTrue(size(.scale(2)) == (2560, 1440))
        XCTAssertTrue(size(.width(481)) == (482, 270))
        XCTAssertTrue(size(.scale(10)) == (7680, 4320), "clamped to the encoder's largest picture")
    }

    func testPlanColorTags() {
        var settings = ExportSettings()
        let geometry = VideoDisplayGeometry(sourceAspect: 16.0 / 9)
        let pq = ExportVideoPlan(settings: settings, source: hdr10, geometry: geometry)
        XCTAssertEqual([pq.colorPrimaries, pq.colorTransfer, pq.colorSpace, pq.bitDepth], [9, 16, 9, 10])
        XCTAssertEqual(pq.transferExponent, 1)

        settings.dynamicRange = .sdr
        let toneMapped = ExportVideoPlan(settings: settings, source: hdr10, geometry: geometry)
        XCTAssertEqual([toneMapped.colorPrimaries, toneMapped.colorTransfer, toneMapped.colorSpace], [1, 1, 1])
        XCTAssertEqual(toneMapped.gamut, .bt709)
        XCTAssertEqual(toneMapped.transferExponent, Float(2.2 / 2.4), accuracy: 1e-6)

        var constantLuminance = anime
        constantLuminance.colorPrimaries = 9
        constantLuminance.colorTransfer = 14
        constantLuminance.colorSpace = 10
        let wideSDR = ExportVideoPlan(settings: settings, source: constantLuminance, geometry: geometry)
        XCTAssertEqual([wideSDR.colorPrimaries, wideSDR.colorTransfer, wideSDR.colorSpace], [9, 1, 9])

        settings.videoCodec = .proRes422HQ
        settings.container = .mov
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: anime, geometry: geometry).pixelFormat,
                       kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
    }

    func testPlanBitDepthMatchesSourceAndDynamicRange() {
        let geometry = VideoDisplayGeometry(sourceAspect: 16.0 / 9)
        let sdr8 = ExportSource(
            width: 1920, height: 1080, frameRate: 24, duration: 10,
            colorPrimaries: 1, colorTransfer: 1, colorSpace: 1, bitDepth: 8,
            videoStreamIndex: 0, videoCodecName: "h264"
        )
        var sdr10 = sdr8
        sdr10.bitDepth = 10

        var settings = ExportSettings()
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: sdr8, geometry: geometry).bitDepth, 8)
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: sdr8, geometry: geometry).pixelFormat,
                       kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        XCTAssertEqual(ExportVideoPlan(settings: settings, source: sdr10, geometry: geometry).bitDepth, 10)
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: sdr10, geometry: geometry).pixelFormat,
                       kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)

        XCTAssertEqual(ExportVideoPlan(settings: settings, source: hdr10, geometry: geometry).bitDepth, 10)

        var hlg = hdr10
        hlg.colorTransfer = 18
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: hlg, geometry: geometry).bitDepth, 10)

        var dv = hdr10
        dv.doviProfile = 8
        dv.doviCompatibilityID = 1
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: dv, geometry: geometry).bitDepth, 10)

        settings.dynamicRange = .sdr
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: hdr10, geometry: geometry).bitDepth, 8)

        settings = ExportSettings()
        settings.videoCodec = .h264
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: sdr10, geometry: geometry).bitDepth, 8)

        settings.videoCodec = .proRes422HQ
        settings.container = .mov
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: sdr8, geometry: geometry).bitDepth, 10)

        settings = ExportSettings()
        settings.container = .gif
        XCTAssertEqual(ExportVideoPlan(settings: settings, source: hdr10, geometry: geometry).bitDepth, 8)
    }

    func testRPUIsAppendedAsLastNALUnit() {
        let accessUnit = Data([0, 0, 0, 2, 0x26, 0x01])
        let rpu = Data([0x19, 0x08, 0x80])
        let output = DolbyVisionExport.appendingRPU(rpu, to: accessUnit)
        XCTAssertEqual(output, accessUnit + Data([0, 0, 0, 5, 0x7C, 0x01, 0x19, 0x08, 0x80]))
    }

    func testSamplerMergesAndSkipsFrames() {
        // 24 fps source at 10 fps: each output tick lands on the frame showing then.
        var sampler = ExportFrameSampler(frameRate: 10)
        var shown: [Int] = []
        var delays = 0
        for frame in 0..<48 {
            if let ticks = sampler.ticks(until: Double(frame + 1) / 24) {
                shown.append(frame)
                delays += sampler.delay(ticks)
            }
        }
        XCTAssertEqual(shown.count, 20)
        XCTAssertEqual(delays, 200, "delays add up to the duration without drift")

        // 5 fps source at 10 fps: each frame covers two ticks as one picture.
        var slow = ExportFrameSampler(frameRate: 10)
        XCTAssertEqual(slow.ticks(until: 0.2), 0..<2)
        XCTAssertEqual(slow.delay(0..<2), 20)
    }
}

final class GIFEncodingTests: XCTestCase {
    func testPaletteFindsDistinctColors() {
        var histogram = [UInt32](repeating: 0, count: GIFPalette.binCount)
        let levels = GIFPalette.levels
        histogram[(levels - 1) << 10] = 500 // red
        histogram[(levels - 1)] = 300 // blue
        histogram[0] = 200 // black
        let colors = histogram.withUnsafeBufferPointer { GIFPalette.colors(histogram: $0, maximumColors: 8) }
        XCTAssertEqual(Set(GIFPalette.tableEntries(colors)), [SIMD3(255, 0, 0), SIMD3(0, 0, 255), SIMD3(0, 0, 0)])
    }

    func testWrittenGIFDecodesToTheSamePixels() throws {
        let width = 61, height = 37
        var generator = SystemRandomNumberGenerator()
        let palette: [SIMD3<UInt8>] = (0..<256).map { (i: Int) -> SIMD3<UInt8> in
            SIMD3(UInt8(i), UInt8(255 - i), UInt8((i * 7) & 0xFF))
        }
        // Noise exercises every LZW code width and table resets; flat areas long strings.
        let frames: [[UInt8]] = [
            (0..<(width * height)).map { _ in UInt8.random(in: 0...255, using: &generator) },
            [UInt8](repeating: 3, count: width * height),
        ]
        var data = Data()
        let writer = try GIFWriter(width: width, height: height, loops: true) { data.append($0) }
        for frame in frames { try writer.addFrame(indices: frame, palette: palette, delay: 7) }
        try writer.finish()

        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        for (index, frame) in frames.enumerated() {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil))
            let pixels = try rgba(image)
            for i in stride(from: 0, to: frame.count, by: 13) {
                let expected = palette[Int(frame[i])]
                XCTAssertEqual(SIMD3(pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2]), expected, "pixel \(i)")
            }
        }
    }

    private func rgba(_ image: CGImage) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: try XCTUnwrap(image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels
    }
}

final class ExportIntegrationTests: XCTestCase {
    private static var clipURL: URL?
    private var outputs: [URL] = []

    private func clip() async throws -> URL {
        if let url = Self.clipURL { return url }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreExportFixture-\(UUID().uuidString).mov")
        try await FixtureClip.write(to: url, seconds: 4)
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

    private func export(_ settings: ExportSettings, as fileExtension: String) async throws -> URL {
        try await exportWithOutcome(settings, as: fileExtension).url
    }

    private func exportWithOutcome(
        _ settings: ExportSettings, as fileExtension: String
    ) async throws -> (url: URL, outcome: ExportOutcome) {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreExport-\(UUID().uuidString).\(fileExtension)")
        outputs.append(output)
        let outcome = try await MediaExporter(source: try await clip(), output: output, settings: settings).run { _ in }
        return (output, outcome)
    }

    func testExportRefusesToReplaceItsSource() async throws {
        let source = try await clip()
        let size = try XCTUnwrap(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        do {
            try await MediaExporter(source: source, output: source, settings: ExportSettings()).run { _ in }
            XCTFail("Exported over the source")
        } catch {
            XCTAssertEqual(error as? ExportError, .outputIsSource)
        }
        XCTAssertEqual(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize, size)
    }

    func testTrimmedHEVCKeepsAudioTracksAndDuration() async throws {
        var settings = ExportSettings()
        settings.range = 1...3
        let output = try await export(settings, as: "mp4")
        let asset = AVURLAsset(url: output)
        let video = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(video.count, 1)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 2)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 2, accuracy: 0.15)
        let formats = try await video[0].load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_HEVC)
    }

    func testUpscaledH264InMatroska() async throws {
        var settings = ExportSettings()
        settings.container = .mkv
        settings.videoCodec = .h264
        settings.size = .scale(2)
        settings.audio = .none
        settings.picture.processing.upscaler = .lanczos3
        let output = try await export(settings, as: "mkv")
        let decoder = try MediaDecoder(url: output)
        defer { decoder.close() }
        XCTAssertEqual(decoder.videoInfo.width, 640)
        XCTAssertEqual(decoder.videoInfo.height, 480)
        XCTAssertEqual(decoder.videoInfo.codecName, "h264")
        XCTAssertTrue(decoder.videoInfo.audioTracks.isEmpty)
    }

    func testStreamCopyStartsAtKeyframe() async throws {
        var settings = ExportSettings()
        settings.container = .mkv
        settings.videoCodec = .copy
        settings.range = 1.5...3.5
        let (output, outcome) = try await exportWithOutcome(settings, as: "mkv")
        let decoder = try MediaDecoder(url: output)
        defer { decoder.close() }
        XCTAssertEqual(decoder.videoInfo.audioTracks.count, 2)
        XCTAssertGreaterThanOrEqual(outcome.startMovedEarlier, 0)
        // Clip keyframes don't land on 1.5 s, so the copy reports an earlier start included in its duration.
        XCTAssertGreaterThan(outcome.startMovedEarlier, 0)
        XCTAssertGreaterThanOrEqual(decoder.videoInfo.duration, 2 + outcome.startMovedEarlier - 0.05)
        XCTAssertGreaterThanOrEqual(decoder.videoInfo.duration, 1.9)
        XCTAssertLessThanOrEqual(decoder.videoInfo.duration, 3.6)
    }

    /// A copy writes rotation and flips as the display matrix so the saved file matches the window in every container.
    func testStreamCopyWritesRotationAndFlipsAsDisplayMatrix() async throws {
        let cases: [VideoGeometryOverrides] = [
            VideoGeometryOverrides(rotationQuarterTurns: 1),
            VideoGeometryOverrides(rotationQuarterTurns: 2, flipHorizontal: true),
            VideoGeometryOverrides(rotationQuarterTurns: 3, flipVertical: true),
        ]
        for container in [ExportContainer.mp4, .mov, .mkv] {
            for overrides in cases {
                var settings = ExportSettings()
                settings.container = container
                settings.videoCodec = .copy
                settings.geometry = overrides
                XCTAssertFalse(settings.processesPicturesIgnoringOrientation)
                let ext = container == .mkv ? "mkv" : container == .mov ? "mov" : "mp4"
                let output = try await export(settings, as: ext)
                let saved = try MediaDecoder(url: output)
                defer { saved.close() }
                let expected = CGAffineTransform.identity.concatenating(overrides.userTransform)
                let actual = saved.videoInfo.displayTransform
                let label = "\(container) \(overrides)"
                XCTAssertEqual(actual.a, expected.a, accuracy: 1e-4, label)
                XCTAssertEqual(actual.b, expected.b, accuracy: 1e-4, label)
                XCTAssertEqual(actual.c, expected.c, accuracy: 1e-4, label)
                XCTAssertEqual(actual.d, expected.d, accuracy: 1e-4, label)
            }
        }
    }

    func testStreamCopyRefusesFramingBeyondOrientation() {
        var settings = ExportSettings()
        settings.videoCodec = .copy
        settings.geometry = VideoGeometryOverrides(rotationQuarterTurns: 1, crop: .ratio235x100)
        XCTAssertTrue(settings.processesPicturesIgnoringOrientation)
    }

    func testExporterReuseAndOverlap() async throws {
        var settings = ExportSettings()
        settings.container = .gif
        settings.size = .width(160)
        settings.range = 0...1
        settings.gif.frameRate = 10
        let (output, _) = try existingFile("gif")
        let exporter = MediaExporter(source: try await clip(), output: output, settings: settings)
        let first = try await withThrowingTaskGroup(of: ExportOutcome?.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do { return try await exporter.run { _ in } }
                    catch ExportError.alreadyRunning { return nil }
                }
            }
            var completed: [ExportOutcome] = []
            for try await outcome in group {
                if let outcome { completed.append(outcome) }
            }
            XCTAssertEqual(completed.count, 1)
            return try XCTUnwrap(completed.first)
        }
        XCTAssertEqual(first.pictures, 10)
        let second = try await exporter.run { progress in
            if case .preparing = progress.phase {
                XCTAssertEqual(progress.pictures, 0)
                XCTAssertTrue(progress.stages.isEmpty)
            }
        }
        XCTAssertEqual(second, first)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), second.pictures)
    }

    func testGIFHasOneFramePerTick() async throws {
        var settings = ExportSettings()
        settings.container = .gif
        settings.size = .width(160)
        settings.range = 0...2
        settings.gif.frameRate = 10
        let output = try await export(settings, as: "gif")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 20)
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 160)
    }

    private func existingFile(_ fileExtension: String) throws -> (URL, Data) {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreExport-\(UUID().uuidString).\(fileExtension)")
        let contents = Data("the user's own file".utf8)
        try contents.write(to: output)
        outputs.append(output)
        return (output, contents)
    }

    func testFailureBeforeWritingKeepsExistingFile() async throws {
        let (output, contents) = try existingFile("mp4")
        var settings = ExportSettings()
        settings.range = 2...2
        do {
            try await MediaExporter(source: try await clip(), output: output, settings: settings).run { _ in }
            XCTFail("Exported an empty range")
        } catch {
            XCTAssertEqual(error as? ExportError, .invalidSettings([ExportProblem.emptyRange.message]))
        }
        XCTAssertEqual(try Data(contentsOf: output), contents)
    }

    func testMissingNeuralModelFailsInsteadOfExportingWithoutIt() async throws {
        let (output, contents) = try existingFile("mp4")
        var settings = ExportSettings()
        settings.size = .scale(2)
        settings.picture.processing.neuralModel = "Missing/NoSuchModel-\(UUID().uuidString).mlmodelc"
        do {
            try await MediaExporter(source: try await clip(), output: output, settings: settings).run { _ in }
            XCTFail("Exported without the requested model")
        } catch let error as ExportError {
            guard case .neuralModelUnavailable = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: output), contents)
    }

    func testNeuralUpscaleAppliesToEveryPicture() async throws {
        // Flat pictures scale identically with any method; the model needs edges to show.
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreExportTextured-\(UUID().uuidString).mov")
        outputs.append(source)
        try await FixtureClip.write(to: source, seconds: 1, textured: true)
        var neuralSettings = ExportSettings()
        neuralSettings.container = .mkv
        neuralSettings.size = .scale(2)
        neuralSettings.range = 0...1
        neuralSettings.audio = .none
        neuralSettings.picture.processing.neuralModel = "ArtCNN/ArtCNN_C4F16.mlmodelc"
        let pictures = OSAllocatedUnfairLock(initialState: 0)
        let neuralOutput = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreExport-neural-\(UUID().uuidString).mkv")
        outputs.append(neuralOutput)
        try await MediaExporter(source: source, output: neuralOutput, settings: neuralSettings).run { progress in
            pictures.withLock { $0 = progress.pictures }
        }
        XCTAssertGreaterThan(pictures.withLock { $0 }, 20)

        var baselineSettings = neuralSettings
        baselineSettings.picture.processing.neuralModel = nil
        let baselineOutput = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreExport-baseline-\(UUID().uuidString).mkv")
        outputs.append(baselineOutput)
        try await MediaExporter(source: source, output: baselineOutput, settings: baselineSettings).run { _ in }

        let neuralDecoder = try MediaDecoder(url: neuralOutput)
        defer { neuralDecoder.close() }
        let baselineDecoder = try MediaDecoder(url: baselineOutput)
        defer { baselineDecoder.close() }
        XCTAssertEqual(neuralDecoder.videoInfo.width, 640)
        XCTAssertEqual(baselineDecoder.videoInfo.width, 640)

        let neuralReader = await ExportFrameReader(decoder: neuralDecoder, range: 0...1)
        let baselineReader = await ExportFrameReader(decoder: baselineDecoder, range: 0...1)
        var comparedFrames = 0
        while let (neuralFrame, _) = try await neuralReader.next(lookahead: 0),
              let (baselineFrame, _) = try await baselineReader.next(lookahead: 0) {
            let diff = Self.meanAbsoluteLumaDifference(neuralFrame.pixelBuffer, baselineFrame.pixelBuffer)
            XCTAssertGreaterThan(
                diff, 0.15,
                "Expected neural upscaling to produce measurably different luma pixels on frame \(comparedFrames)"
            )
            comparedFrames += 1
        }
        XCTAssertGreaterThan(comparedFrames, 20, "Expected to compare every exported frame")
    }

    private static func meanAbsoluteLumaDifference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        let width = min(CVPixelBufferGetWidthOfPlane(a, 0), CVPixelBufferGetWidthOfPlane(b, 0))
        let height = min(CVPixelBufferGetHeightOfPlane(a, 0), CVPixelBufferGetHeightOfPlane(b, 0))
        guard width > 0, height > 0,
              let baseA = CVPixelBufferGetBaseAddressOfPlane(a, 0)?.assumingMemoryBound(to: UInt8.self),
              let baseB = CVPixelBufferGetBaseAddressOfPlane(b, 0)?.assumingMemoryBound(to: UInt8.self)
        else { return 0 }
        let strideA = CVPixelBufferGetBytesPerRowOfPlane(a, 0)
        let strideB = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var sum = 0.0
        for y in 0..<height {
            let rowA = baseA + y * strideA
            let rowB = baseB + y * strideB
            for x in 0..<width {
                sum += abs(Double(rowA[x]) - Double(rowB[x]))
            }
        }
        return sum / Double(width * height)
    }

    func testTrimBoundaryClampsInvalidFrameDurationToRemainingInterval() {
        let range = 1.0...2.0
        // An invalid next timestamp near the range end clamps to the remaining span, not a full 1/24 s frame.
        let (_, duration, end) = MediaExporter.interval(of: 1.99, next: 1.98, range: range, frameRate: 24)
        XCTAssertEqual(end, 1.0, accuracy: 1e-6)
        XCTAssertLessThanOrEqual(duration.seconds, 0.011)

        // VFR timestamps preserve variable intervals in whole 90 kHz ticks.
        let (pts1, dur1, _) = MediaExporter.interval(of: 1.0, next: 1.05, range: range, frameRate: 24)
        let (pts2, dur2, _) = MediaExporter.interval(of: 1.05, next: 1.07, range: range, frameRate: 24)
        XCTAssertEqual(pts1.value, 0)
        XCTAssertEqual(dur1.value, 4500)
        XCTAssertEqual(pts2.value, 4500)
        XCTAssertEqual(dur2.value, 1800)
    }

    func testNativeDolbyVisionOfflineFailureNeverReturnsUnprocessedPicture() async throws {
        let reconstructor = DolbyVisionReconstructor(offline: true)
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(
            CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs as CFDictionary, &buffer),
            kCVReturnSuccess
        )
        let pixelBuffer = try XCTUnwrap(buffer)
        let frame = VideoFrame(pixelBuffer: pixelBuffer, presentationTime: 0, sourceDuration: 1.0 / 24.0)
        var processing = VideoProcessingSettings()
        processing.userShaders = ["NonExistentOfflineTestShader.glsl"]
        let prepared = await reconstructor.prepareNativePixels(
            frame,
            orientation: VideoPixelOrientation(inverse: SIMD4(1, 0, 0, 1)),
            pictureValues: VideoPictureAdjustments.neutralShaderValues,
            processing: processing,
            request: VideoPictureRequest()
        )
        XCTAssertNil(prepared, "Offline native Dolby Vision processing must not return an unprocessed picture on failure")
        let failure = await reconstructor.takeOfflineFailure()
        XCTAssertNotNil(failure, "Expected offlineFailure to be recorded")
    }

    func testExportInvalidVideoStreamIndexThrowsUnavailable() async throws {
        var settings = ExportSettings()
        settings.videoStreamIndex = 99
        settings.range = 0...0.5
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreExport-stream-\(UUID().uuidString).mp4")
        outputs.append(output)
        do {
            try await MediaExporter(source: try await clip(), output: output, settings: settings).run { _ in }
            XCTFail("Expected videoStreamUnavailable for invalid stream index")
        } catch let error as ExportError {
            XCTAssertEqual(error, .videoStreamUnavailable(99))
        }
    }

    func testOfflineNeuralFailureThrowsProcessingFailed() throws {
        var picture = VideoPictureAdjustments()
        picture.processing.neuralModel = "NonExistentMidExportModel.mlmodelc"
        let source = ExportSource(
            width: 64, height: 64, frameRate: 24, duration: 1,
            colorPrimaries: 1, colorTransfer: 1, colorSpace: 1,
            videoStreamIndex: 0, videoCodecName: "h264"
        )
        var settings = ExportSettings()
        settings.size = .scale(2)
        settings.picture = picture
        let plan = ExportVideoPlan(settings: settings, source: source, geometry: VideoDisplayGeometry())
        let renderer = try ExportFrameRenderer(
            plan: plan, picture: picture, geometry: VideoDisplayGeometry(), hints: VideoColorHints()
        )
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(
            CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &buffer),
            kCVReturnSuccess
        )
        let frame = VideoFrame(pixelBuffer: try XCTUnwrap(buffer), presentationTime: 0.5, sourceDuration: 1.0 / 24.0)
        XCTAssertThrowsError(try renderer.draw(frame, upcoming: [])) { error in
            guard case ExportError.processingFailed(let time, _) = error else {
                return XCTFail("Expected processingFailed, got \(error)")
            }
            XCTAssertEqual(time, 0.5, accuracy: 1e-6)
        }
    }

    func testFusedFELReconstructionSharesRendererCommandBuffer() throws {
        let source = ExportSource(
            width: 64, height: 64, frameRate: 24, duration: 1,
            colorPrimaries: 9, colorTransfer: 16, colorSpace: 9, bitDepth: 10,
            doviProfile: 7, doviCompatibilityID: 1,
            videoStreamIndex: 0, videoCodecName: "hevc"
        )
        var settings = ExportSettings()
        settings.dynamicRange = .dolbyVision
        settings.size = .scale(0.5)
        let geometry = VideoDisplayGeometry(sourceAspect: 1)
        let plan = ExportVideoPlan(settings: settings, source: source, geometry: geometry)
        let renderer = try ExportFrameRenderer(
            plan: plan, picture: settings.picture, geometry: geometry, hints: VideoColorHints()
        )

        func makeP010(width: Int, height: Int) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:],
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            XCTAssertEqual(
                CVPixelBufferCreate(
                    kCFAllocatorDefault, width, height,
                    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                    attrs as CFDictionary, &buffer),
                kCVReturnSuccess)
            return try XCTUnwrap(buffer)
        }

        let base = try makeP010(width: 64, height: 64)
        let el = try makeP010(width: 32, height: 32)
        let reshape = Data(count: 3 * MemoryLayout<DoViReshapeComponent>.stride)
        let parameters = Data(count: MemoryLayout<DoViFELParameters>.stride)
        let enhancement = DolbyVisionEnhancement(
            pixels: el, reshapeComponents: reshape, parameters: parameters, rpu: Data([0x19]))
        let frame = VideoFrame(
            pixelBuffer: base, presentationTime: 0, isHDR: true, colorTransfer: 16,
            doviProfile: 7, dolbyVisionFEL: true, enhancement: enhancement)

        let (reconstructed, preCommandBuffer) = try renderer.reconstruct(frame)
        let felCommandBuffer = try XCTUnwrap(preCommandBuffer)
        XCTAssertTrue(reconstructed.reconstructedSignal)

        let encoded = try XCTUnwrap(renderer.encode(reconstructed, upcoming: [], into: felCommandBuffer))
        XCTAssertTrue(encoded.commandBuffer === felCommandBuffer)
        encoded.commandBuffer.commit()
        encoded.commandBuffer.waitUntilCompleted()
        XCTAssertEqual(encoded.commandBuffer.status, .completed)
        XCTAssertEqual(CVPixelBufferGetWidth(encoded.pixelBuffer), 32)
        XCTAssertEqual(CVPixelBufferGetHeight(encoded.pixelBuffer), 32)
        XCTAssertEqual(
            CVPixelBufferGetPixelFormatType(encoded.pixelBuffer),
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
    }

    func testNeuralUpscalerAtSourceSizeIsRejected() async throws {
        let (output, contents) = try existingFile("mp4")
        var settings = ExportSettings()
        settings.picture.processing.neuralModel = "ArtCNN/ArtCNN_C4F16.mlmodelc"
        do {
            try await MediaExporter(source: try await clip(), output: output, settings: settings).run { _ in }
            XCTFail("Exported an upscaler at the source size")
        } catch let error as ExportError {
            guard case .neuralModelUnavailable = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: output), contents)
    }

    func testSuccessfulExportReplacesExistingFile() async throws {
        let (output, _) = try existingFile("mp4")
        var settings = ExportSettings()
        settings.range = 0...1
        try await MediaExporter(source: try await clip(), output: output, settings: settings).run { _ in }
        let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        // Nothing staged is left beside the output.
        let siblings = try FileManager.default.contentsOfDirectory(
            at: output.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        XCTAssertFalse(siblings.contains { $0.lastPathComponent.hasPrefix(".") && $0.pathExtension == "mp4" })
    }

    func testCancellationKeepsExistingFile() async throws {
        let source = try await clip()
        let (output, contents) = try existingFile("mov")
        let task = Task {
            try await MediaExporter(source: source, output: output, settings: ExportSettings()).run { progress in
                if progress.pictures == 3 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }
        XCTAssertEqual(try Data(contentsOf: output), contents)
    }

    func testCancellationRemovesThePartialFile() async throws {
        let source = try await clip()
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreExport-\(UUID().uuidString).mov")
        let task = Task {
            try await MediaExporter(source: source, output: output, settings: ExportSettings()).run { progress in
                if progress.pictures == 3 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }
}
