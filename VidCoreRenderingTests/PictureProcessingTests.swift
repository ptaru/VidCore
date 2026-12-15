import CoreVideo
import MediaCore
import Metal
import XCTest
@testable import VidCoreEngine

final class PictureProcessingTests: XCTestCase {
    func testBypassAndSplitCompare() throws {
        try runMetal(ProcessingChecks.testBypassAndSplitCompare)
    }

    func testAllDitherModes() throws {
        try runMetal(ProcessingChecks.testAllDitherModes)
    }

    func testChromaUpscalersAndSiting() throws {
        try runMetal(ProcessingChecks.testChromaUpscalersAndSiting)
    }

    func testSMPTE240MMatrixRendersFromAttachmentAndStreamHint() throws {
        try runMetal { device, engine in
            let buffer = try ProcessingChecks.makeNV12Buffer(width: 64, height: 64) { _, _ in (126, 168, 172) }
            let frame = ProcessingChecks.makeFrame(buffer)
            let target = try ProcessingChecks.makeTargetTexture(device: device, width: 64, height: 64, format: .bgra8Unorm)
            var picture = VideoPictureAdjustments()
            picture.processing.dither = .off

            // ITU-T H.273 Table 4, limited-range 8-bit samples. The SDR pass returns R'G'B'.
            let y = (126.0 - 16) / 219
            let cb = (168.0 - 128) / 224
            let cr = (172.0 - 128) / 224
            let kr = 0.212
            let kb = 0.087
            let r = y + 2 * (1 - kr) * cr
            let b = y + 2 * (1 - kb) * cb
            let g = (y - kr * r - kb * b) / (1 - kr - kb)
            let expected = [b, g, r].map { ($0 * 255).rounded() }

            var hints = VideoColorHints()
            hints.matrix = 7
            let fromHint = try ProcessingChecks.renderAndReadBGRA8(
                engine: engine, frame: frame, target: target, picture: picture, hints: hints)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_SMPTE_240M_1995, .shouldPropagate)
            hints.matrix = 6 // The per-frame tag takes precedence over this BT.601 hint.
            let fromAttachment = try ProcessingChecks.renderAndReadBGRA8(
                engine: engine, frame: frame, target: target, picture: picture, hints: hints)

            let centre = (32 * 64 + 32) * 4
            for pixels in [fromHint, fromAttachment] {
                for (channel, value) in expected.enumerated() {
                    XCTAssertEqual(Double(pixels[centre + channel]), value, accuracy: 1)
                }
            }
        }
    }

    func testBT2020ConstantLuminanceRendersDirectlyAndThroughProcessing() throws {
        try runMetal { device, engine in
            let target = try ProcessingChecks.makeTargetTexture(device: device, width: 64, height: 64, format: .bgra8Unorm)
            let cases: [(transfer: Int, output: OutputMode, encode: (Double) -> Double)] = [
                (14, .sdr, { linear in
                    let alpha = 1.099296826809442
                    return linear < 0.018053968510807 ? 4.5 * linear : alpha * pow(linear, 0.45) - (alpha - 1)
                }),
                (16, .pq, { linear in
                    let p = pow(linear, 2610.0 / 16384)
                    return pow((3424.0 / 4096 + (2413.0 / 128) * p) / (1 + (2392.0 / 128) * p), 2523.0 / 32)
                }),
                (18, .hlg, { linear in
                    linear <= 1.0 / 12 ? sqrt(3 * linear) : 0.17883277 * log(12 * linear - 0.28466892) + 0.55991073
                }),
            ]

            for sample in cases {
                for reverseChroma in [false, true] {
                    // Generate encoded codes from known linear RGB using H.273 equations 66–75.
                    // Crossing the red and blue channels exercises both signs of each chroma gain.
                    let r = reverseChroma ? 0.08 : 0.45
                    let g = 0.22
                    let b = reverseChroma ? 0.45 : 0.08
                    let encode = sample.encode
                    let y = encode(0.2627 * r + 0.6780 * g + 0.0593 * b)
                    let blueDelta = encode(b) - y
                    let redDelta = encode(r) - y
                    let cb = blueDelta / (2 * (blueDelta < 0 ? encode(1 - 0.0593) : 1 - encode(0.0593)))
                    let cr = redDelta / (2 * (redDelta < 0 ? encode(1 - 0.2627) : 1 - encode(0.2627)))
                    let fullRange = reverseChroma
                    let yCode = fullRange ? 1023 * y : 64 + 876 * y
                    let chromaRange = fullRange ? 1023.0 : 896.0
                    let buffer = try ProcessingChecks.makeP010Buffer(
                        width: 64, height: 64, y: UInt16(yCode.rounded()) << 6,
                        cb: UInt16((512 + chromaRange * cb).rounded()) << 6,
                        cr: UInt16((512 + chromaRange * cr).rounded()) << 6, fullRange: fullRange)
                    var hints = VideoColorHints()
                    if reverseChroma {
                        hints.matrix = 10
                    } else {
                        MCVideoColorTags.apply(to: buffer, primaries: 9, transfer: sample.transfer, matrix: 10)
                        hints.matrix = 9
                    }
                    let frame = VideoFrame(pixelBuffer: buffer, presentationTime: 0,
                                           isHDR: sample.output != .sdr, colorTransfer: sample.transfer)
                    let expected = [b, g, r].map { (encode($0) * 255).rounded() }

                    for upscaler: VideoChromaUpscaler in [.bilinear, .bicubic] {
                        var picture = VideoPictureAdjustments()
                        picture.processing.dither = .off
                        picture.processing.chromaUpscaler = upscaler
                        let pixels = try ProcessingChecks.renderAndReadBGRA8(
                            engine: engine, frame: frame, target: target, picture: picture,
                            hints: hints, outputMode: sample.output)
                        XCTAssertEqual(engine.processingStatistics.chain.contains("Chroma Bicubic"), upscaler == .bicubic)
                        let centre = (32 * 64 + 32) * 4
                        for (channel, value) in expected.enumerated() {
                            XCTAssertEqual(Double(pixels[centre + channel]), value, accuracy: 2,
                                           "Transfer \(sample.transfer), reversed chroma \(reverseChroma), \(upscaler)")
                        }
                    }
                }
            }
        }
    }

    func testFFmpegEmitsColourTags() async throws {
        try await checkDecodedColourTags(hardwareEnabled: false)
    }

    func testVideoToolboxEmitsColourTags() async throws {
        try await checkDecodedColourTags(hardwareEnabled: true)
    }

    private func checkDecodedColourTags(hardwareEnabled: Bool) async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "h264-colour-tags", withExtension: "mp4"))
        var hardware = HardwareCodecs()
        hardware.decodeH264 = hardwareEnabled
        let decoder = try MediaDecoder(url: fixture, hardware: hardware)
        defer { decoder.close() }
        if hardwareEnabled, !decoder.videoInfo.isHardwareAccelerated {
            throw XCTSkip("H.264 VideoToolbox decoding is unavailable")
        }
        XCTAssertEqual(decoder.videoInfo.isHardwareAccelerated, hardwareEnabled)
        let reader = await ExportFrameReader(decoder: decoder, range: 0...1)
        let decoded = try await reader.next(lookahead: 0)
        let buffer = try XCTUnwrap(decoded?.frame.pixelBuffer)
        func tag(_ key: CFString) -> String? { CVBufferCopyAttachment(buffer, key, nil) as? String }
        XCTAssertEqual(tag(kCVImageBufferColorPrimariesKey), kCVImageBufferColorPrimaries_EBU_3213 as String)
        XCTAssertEqual(tag(kCVImageBufferTransferFunctionKey), kCVImageBufferTransferFunction_UseGamma as String)
        XCTAssertEqual(tag(kCVImageBufferYCbCrMatrixKey), kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String)
        let gamma = try XCTUnwrap(CVBufferCopyAttachment(buffer, kCVImageBufferGammaLevelKey, nil) as? Double)
        XCTAssertEqual(gamma, 2.8, accuracy: 0.000_001)
    }

    func testImageScalersAndLinearDownscale() throws {
        try runMetal(ProcessingChecks.testImageScalersAndLinearDownscale)
    }

    func testDeblocking() throws {
        try runMetal(ProcessingChecks.testDeblocking)
    }

    func testFadeAwareDebanding() throws {
        try runMetal(ProcessingChecks.testFadeAwareDebanding)
    }

    func testSharpeningModes() throws {
        try runMetal(ProcessingChecks.testSharpeningModes)
    }

    func testHDRToneMappingAndPeakDetection() throws {
        try runMetal(ProcessingChecks.testHDRToneMappingAndPeakDetection)
    }

    func testSmoothMotionBlending() throws {
        try runMetal(ProcessingChecks.testSmoothMotionBlending)
    }

    func testBlackBarDetection() throws {
        try runMetal(ProcessingChecks.testBlackBarDetection)
    }

    func testHDR10PlusToDolbyVisionRPU() throws {
        try ProcessingChecks.testHDR10PlusToDolbyVisionRPU()
    }

    func testHoverThumbnailPreservesHDRHighlights() throws {
        try runMetal { _, engine in
            let frame = try ProcessingChecks.makePQFrame(level: 723)
            let size = CGSize(width: 32, height: 32)
            let hdr = try XCTUnwrap(engine.captureThumbnail(
                frame, geometry: .init(), hints: .init(), isHDR: true, maximumSize: size))
            XCTAssertEqual(hdr.width, 32)
            XCTAssertEqual(hdr.bitsPerComponent, 16)
            XCTAssertEqual(hdr.colorSpace?.name, CGColorSpace.extendedLinearDisplayP3)
            let data = try XCTUnwrap(hdr.dataProvider?.data)
            let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
            let red = Float16(bitPattern: UInt16(bytes[0]) | UInt16(bytes[1]) << 8)
            XCTAssertGreaterThan(red, 1)
            let sdr = try XCTUnwrap(engine.captureThumbnail(
                frame, geometry: .init(), hints: .init(), isHDR: false, maximumSize: size))
            XCTAssertEqual(sdr.bitsPerComponent, 8)
            XCTAssertEqual(sdr.colorSpace?.name, CGColorSpace.sRGB)
        }
    }

    func testSplitPreservesProcessingHistory() throws {
        try runMetal(ProcessingChecks.testSplitPreservesProcessingHistory)
    }

    func testPeakResetDropsPendingMeasurement() throws {
        try runMetal(ProcessingChecks.testPeakResetDropsPendingMeasurement)
    }

    func testPeakIncludesPartialThreadgroups() throws {
        try runMetal(ProcessingChecks.testPeakIncludesPartialThreadgroups)
    }

    func testProcessingConfiguration() throws {
        try ProcessingChecks.testProcessingConfiguration()
    }

    func testDisplayRefreshRateMatching() throws {
        try ProcessingChecks.testDisplayRefreshRateMatching()
    }

    func testCubeParsing() throws {
        try ProcessingChecks.testCubeParsing()
    }

    func testLUTRendering() throws {
        try ProcessingChecks.testLUTRendering(device: try metalDevice())
    }

    func testShaderDirectives() throws {
        try ProcessingChecks.testShaderDirectives()
    }

    func testUserShaderHooks() throws {
        try ProcessingChecks.testUserShaderHooks(device: try metalDevice())
    }

    func testMultiPassNeuralShaders() throws {
        try ProcessingChecks.testMultiPassNeuralShaders(device: try metalDevice())
    }

    func testVideoToolboxEligibility() async throws {
        try await runIfSupported(ProcessingChecks.testVideoToolboxEligibility)
    }

    func testVideoToolboxDenoise() async throws {
        try await runIfSupported(ProcessingChecks.testVideoToolboxDenoise)
    }

    func testVideoToolboxSuperResolution() async throws {
        try await runIfSupported(ProcessingChecks.testVideoToolboxSuperResolution)
    }

    func testVideoToolboxInterpolation() async throws {
        try await runIfSupported(ProcessingChecks.testVideoToolboxInterpolation)
    }

    private func metalDevice() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("This runner has no Metal device")
        }
        return device
    }

    private func runMetal(_ check: (MTLDevice, RenderingEngine) throws -> Void) throws {
        let device = try metalDevice()
        let engine = try XCTUnwrap(
            RenderingEngine(device: device), "Could not initialize the host app’s Metal renderer")
        try check(device, engine)
    }

    private func runIfSupported(_ check: () async throws -> Void) async throws {
        do {
            try await check()
        } catch let skip as ProcessingChecks.UnsupportedCheck {
            throw XCTSkip(skip.reason)
        }
    }
}
