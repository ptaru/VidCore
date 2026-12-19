import CoreVideo
import Metal
import XCTest
@testable import VidCoreEngine

@MainActor
final class SoftwareFrameTests: XCTestCase {
    override func setUp() async throws {
        // Playback uses CPU grain until the shared kernel is ready; make it deterministic here.
        FFmpegDecoder.prepareSoftwareDecoding(waiting: true)
    }

    func testSoftwarePictureSurvivesSeekAndDecoderClose() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await FixtureClip.write(to: url, seconds: 2, textured: true)
        var hardware = HardwareCodecs()
        hardware.decodeH264 = false
        let decoder = try MediaDecoder(url: url, videoStreamIndex: -1, hardware: hardware)
        let picture = try await decoder.seek(to: 0.25)
        let buffer = try XCTUnwrap(picture?.pixelBuffer)
        XCTAssertTrue(CVBufferHasAttachment(buffer, "VidCoreSoftwareLease" as CFString))
        XCTAssertNotNil(CVPixelBufferGetIOSurface(buffer))
        XCTAssertEqual(CVPixelBufferGetPlaneCount(buffer), 3)
        let original = try samples(buffer)
        for position in [1.5, 0.1, 1.0] {
            let next = try await decoder.seek(to: position)
            let pixels = try XCTUnwrap(next?.pixelBuffer)
            XCTAssertTrue(CVBufferHasAttachment(pixels, "VidCoreSoftwareLease" as CFString))
            XCTAssertNotEqual(try samples(pixels), original)
        }
        decoder.close()
        XCTAssertEqual(try samples(buffer), original)
    }

    // Two seconds of synthetic 96x64 red at 4 fps, libx264 High 10, keyint=4; no hardware codec needed.
    func testHigh10NativePlanesMatchStandardP010() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "h264-high10", withExtension: "mp4"))
        var hardware = HardwareCodecs()
        hardware.decodeH264 = false
        let decoder = try MediaDecoder(
            url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true)
        defer { decoder.close() }
        let reference = try MediaDecoder(url: url, videoStreamIndex: -1, hardware: hardware)
        defer { reference.close() }
        let decoded = try await decoder.seek(to: 0.5)
        let conventional = try await reference.seek(to: 0.5)
        let frame = try XCTUnwrap(decoded)
        let expected = try XCTUnwrap(conventional)
        let pixels = frame.pixelBuffer
        XCTAssertTrue(VideoDisplaySample.requiresMetal(pixels))
        XCTAssertNil(VideoDisplaySample.make(from: frame, duration: .invalid, immediately: true))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(pixels), FFmpegVideoFrame.planar10Format)
        XCTAssertEqual(CVPixelBufferGetPlaneCount(pixels), 3)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(pixels))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(expected.pixelBuffer),
                       kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        let converted = try XCTUnwrap(FFmpegVideoFrame.copyP010(from: pixels))
        XCTAssertTrue(converted === frame.withStandardPlanes.pixelBuffer)
        XCTAssertEqual(try samples(converted), try samples(expected.pixelBuffer))

        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let engine = try XCTUnwrap(RenderingEngine(device: device))
        let format = try XCTUnwrap(PlaneFormat(CVPixelBufferGetPixelFormatType(pixels)))
        let textures = try XCTUnwrap(engine.makeTextures(pixels, format: format))
        XCTAssertEqual(textures.compactMap { CVMetalTextureGetTexture($0)?.pixelFormat },
                       [.r16Unorm, .r16Unorm, .r16Unorm])
        let target = try ProcessingChecks.makeTargetTexture(
            device: device, width: 96, height: 64, format: .bgra8Unorm)
        var picture = VideoPictureAdjustments()
        picture.processing.dither = .off
        let direct = try ProcessingChecks.renderAndReadBGRA8(
            engine: engine, frame: frame, target: target, picture: picture)
        XCTAssertTrue(engine.renderMode.contains("VC10"), engine.renderMode)
        let standard = try ProcessingChecks.renderAndReadBGRA8(
            engine: engine, frame: expected, target: target, picture: picture)
        XCTAssertGreaterThan(direct[2], 200)
        XCTAssertTrue(zip(direct, standard).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
    }

    // Each grain fixture joins the first picture of libaom --film-grain-test=1...16 at 8 fps;
    // odd sizes exercise dav1d's CPU grain fallback. Compare all visible bytes with FFmpeg/libdav1d.
    func testAV1DirectPlayback() async throws {
        for name in ["av1-10-grain0", "av1-odd-8-grain2", "av1-grain-8", "av1-grain-10"] {
            let directStorage = !name.contains("odd")
            let metal = name.hasPrefix("av1-grain-")
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "mkv"))
            var hardware = HardwareCodecs()
            hardware.decodeAV1 = false
            let decoder = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true)
            let reference = try MediaDecoder(url: url, videoStreamIndex: -1, hardware: hardware)
            defer {
                decoder.close()
                reference.close()
            }
            let times = metal ? (0..<16).map { Double($0) / 8 } : [0.0, 0.875, 0.375]
            for time in times {
                let direct = try await decoder.seek(to: time)
                let cpu = try await reference.seek(to: time)
                let frame = try XCTUnwrap(direct, name)
                let expected = try XCTUnwrap(cpu, name)
                XCTAssertEqual(frame.presentationTime, expected.presentationTime, accuracy: 0.001)
                XCTAssertEqual(frame.presentationTime, time, accuracy: 0.001, name)
                XCTAssertEqual(CVBufferHasAttachment(frame.pixelBuffer, "VidCoreSoftwareLease" as CFString),
                               directStorage, name)
                XCTAssertEqual(CVPixelBufferGetPlaneCount(frame.pixelBuffer), 3)
                XCTAssertEqual(CVBufferHasAttachment(frame.pixelBuffer, "VidCoreMetalAV1Grain" as CFString),
                               metal, "\(name) at \(time)")
                XCTAssertEqual(try samples(frame.withStandardPlanes.pixelBuffer),
                               try samples(expected.pixelBuffer), "\(name) at \(time)")
            }
        }
    }

    func testDecodeStatisticsReportDirectAndFallbackPictures() async throws {
        var hardware = HardwareCodecs()
        hardware.decodeAV1 = false
        func decode(_ name: String, direct: Bool = true) async throws -> SoftwareDecodeSummary {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "mkv"))
            let decoder = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true,
                directSoftwarePictures: direct)
            defer { decoder.close() }
            for time in [0.0, 0.375, 0.875] { _ = try await decoder.seek(to: time) }
            let frame = try await decoder.seek(to: 0.5)
            let pixels = try XCTUnwrap(frame?.pixelBuffer)
            if direct, CVBufferHasAttachment(pixels, "VidCoreSoftwareLease" as CFString) {
                _ = frame?.withStandardPlanes
            }
            return decoder.softwareDecode
        }

        let direct = try await decode("av1-10-grain0")
        XCTAssertEqual(direct.totalFallbackFrames, 0)
        XCTAssertEqual(direct.convertedBytes, 0)
        XCTAssertGreaterThan(direct.packedBytes, 0, "withStandardPlanes packs once")
        XCTAssertGreaterThan(direct.poolAllocations, 0)
        XCTAssertGreaterThan(direct.poolReuses, 0, "repeated seeks reuse pool surfaces")
        XCTAssertLessThanOrEqual(direct.poolSurfacesCreated, direct.poolPeakLive + 1)
        XCTAssertGreaterThanOrEqual(direct.poolsCreated, 1)

        let odd = try await decode("av1-odd-8-grain2")
        XCTAssertGreaterThan(odd.fallbackFrames["oddDimensions"] ?? 0, 0, "\(odd.fallbackFrames)")
        XCTAssertGreaterThan(odd.convertedBytes, 0)
        XCTAssertGreaterThan(odd.cpuGrainBytes, 0, "odd sizes use dav1d's CPU grain")

        let disabled = try await decode("av1-10-grain0", direct: false)
        XCTAssertEqual(disabled.fallbackFrames.keys.sorted(), ["disabled"])
        XCTAssertEqual(disabled.poolAllocations, 0)
        XCTAssertGreaterThan(disabled.convertedBytes, 0)

        var later = direct
        later.fallbackFrames["oddDimensions"] = 2
        later.convertedBytes += 10
        XCTAssertEqual(later.since(direct).fallbackFrames, ["oddDimensions": 2])
        XCTAssertEqual(later.since(direct).convertedBytes, 10)
    }

    // Direct pictures must match conventional conversion in samples and colour tags across
    // decoders whose FFmpeg paths write into the pool through get_buffer2.
    func testDirectPicturesMatchConventionalAcrossCodecs() async throws {
        let cases: [(name: String, ext: String, transfer: CFString, format: OSType)] = [
            ("hevc-main10-hdr10", "mkv", kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
             FFmpegVideoFrame.planar10Format),
            ("vp9-profile2-hlg", "webm", kCVImageBufferTransferFunction_ITU_R_2100_HLG,
             FFmpegVideoFrame.planar10Format),
            ("mpeg2-422", "mkv", kCVImageBufferTransferFunction_ITU_R_709_2, 0),
        ]
        var hardware = HardwareCodecs()
        hardware.decodeHEVC = false
        hardware.decodeVP9 = false
        // MPEG-2's direct VideoToolbox path has its own coverage below.
        hardware.decodeMPEG2 = false
        for item in cases {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: item.name, withExtension: item.ext))
            let decoder = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true)
            let reference = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true,
                directSoftwarePictures: false)
            defer {
                decoder.close()
                reference.close()
            }
            for time in [0.0, 1.375, 0.5, 1.875, 0.25] {
                let frameSeek = try await decoder.seek(to: time)
                let frame = try XCTUnwrap(frameSeek, item.name)
                let expectedSeek = try await reference.seek(to: time)
                let expected = try XCTUnwrap(expectedSeek, item.name)
                let pixels = frame.pixelBuffer
                let context = "\(item.name) at \(time)"
                XCTAssertEqual(frame.presentationTime, expected.presentationTime, accuracy: 0.001, context)
                XCTAssertTrue(CVBufferHasAttachment(pixels, "VidCoreSoftwareLease" as CFString), context)
                XCTAssertEqual(CVPixelBufferGetPlaneCount(pixels), 3, context)
                if item.format != 0 { XCTAssertEqual(CVPixelBufferGetPixelFormatType(pixels), item.format, context) }
                for key in [kCVImageBufferTransferFunctionKey, kCVImageBufferColorPrimariesKey,
                            kCVImageBufferYCbCrMatrixKey] {
                    let direct = CVBufferCopyAttachment(pixels, key, nil) as? String
                    XCTAssertNotNil(direct, "\(context) \(key)")
                    XCTAssertEqual(direct, CVBufferCopyAttachment(expected.pixelBuffer, key, nil) as? String,
                                   "\(context) \(key)")
                }
                XCTAssertEqual(CVBufferCopyAttachment(pixels, kCVImageBufferTransferFunctionKey, nil) as? String,
                               item.transfer as String, context)
                let standard = frame.withStandardPlanes.pixelBuffer
                if item.name == "mpeg2-422" {
                    // Conventional conversion reduces 4:2:2 to 4:2:0; direct pictures keep it.
                    XCTAssertEqual(CVPixelBufferGetPixelFormatType(standard),
                                   kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, context)
                    XCTAssertEqual(try planeBytes(standard, planes: 1),
                                   try planeBytes(expected.pixelBuffer, planes: 1), context)
                } else {
                    XCTAssertEqual(try planeBytes(standard), try planeBytes(expected.pixelBuffer), context)
                }
            }
            let statistics = decoder.softwareDecode
            XCTAssertEqual(statistics.totalFallbackFrames, 0, "\(item.name) \(statistics.fallbackFrames)")
            XCTAssertGreaterThan(statistics.poolReuses, 0, item.name)
        }
    }

    // VideoToolbox's slower software MPEG-2 decoder is opt-in in Settings.
    func testMPEG2VideoToolboxIsOptIn() throws {
        XCTAssertFalse(HardwareCodecs().decodeMPEG2)
        XCTAssertFalse(HardwareCodecs.export.decodeMPEG2)
        let suite = "MPEG2HardwareCodecsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(HardwareCodecs.preferences(forExport: false, in: defaults).decodeMPEG2)
        XCTAssertFalse(HardwareCodecs.preferences(forExport: true, in: defaults).decodeMPEG2)
        defaults.set(true, forKey: "hardwareDecodeMPEG2")
        defaults.set(true, forKey: "hardwareDecodeExportMPEG2")
        XCTAssertTrue(HardwareCodecs.preferences(forExport: false, in: defaults).decodeMPEG2)
        XCTAssertTrue(HardwareCodecs.preferences(forExport: true, in: defaults).decodeMPEG2)

        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mpeg2-422", withExtension: "mkv"))
        let decoder = try MediaDecoder(url: url, videoStreamIndex: -1, hardware: HardwareCodecs())
        defer { decoder.close() }
        XCTAssertEqual(decoder.videoInfo.decoderName, "mpeg2video")
        XCTAssertFalse(decoder.videoInfo.isHardwareAccelerated)
    }

    // MPEG-2 through direct VideoToolbox: software decompression on Apple silicon must
    // preserve 4:2:2, colour tags, seeking/reordering and interlaced field order.
    func testMPEG2VideoToolboxPictures() async throws {
        for item in [("mpeg2-422", true, VideoFieldOrder.progressive),
                     ("mpeg2-interlaced", false, .topFirst)] {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: item.0, withExtension: "mkv"))
            var vtHardware = HardwareCodecs()
            vtHardware.decodeMPEG2 = true
            let decoder = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: vtHardware, nativePlanarPlayback: true)
            var softwareHardware = HardwareCodecs()
            softwareHardware.decodeMPEG2 = false
            let reference = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: softwareHardware)
            defer {
                decoder.close()
                reference.close()
            }
            let path = await decoder.activeDecodePath()
            guard path == "vt-software" || path == "vt-hardware" else {
                throw XCTSkip("VideoToolbox MPEG-2 decoding is unavailable: \(path)")
            }
            XCTAssertEqual(path == "vt-hardware", decoder.videoInfo.isHardwareAccelerated)
            XCTAssertEqual(decoder.videoInfo.decoderName, "mpeg2video_videotoolbox")
            var times: [Double] = [0.0, 1.375, 0.5, 1.875, 0.25]
            if item.0 == "mpeg2-interlaced" { times.append(contentsOf: [1.0, 2.0]) }
            for time in times {
                let directSeek = try await decoder.seek(to: time)
                let direct = try XCTUnwrap(directSeek, "\(item.0) at \(time)")
                let expectedSeek = try await reference.seek(to: time)
                let expected = try XCTUnwrap(expectedSeek, "\(item.0) at \(time)")
                let pixels = direct.pixelBuffer
                let context = "\(item.0) at \(time)"
                XCTAssertEqual(direct.presentationTime, expected.presentationTime, accuracy: 0.001, context)
                XCTAssertNotNil(CVPixelBufferGetIOSurface(pixels), context)
                XCTAssertFalse(CVBufferHasAttachment(pixels, "VidCoreSoftwareLease" as CFString), context)
                XCTAssertEqual(CVPixelBufferGetPlaneCount(pixels), 2, context)
                XCTAssertEqual(
                    CVPixelBufferGetPixelFormatType(pixels),
                    item.1 ? kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
                           : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    context)
                XCTAssertEqual(direct.fieldOrder, item.2, context)
                XCTAssertFalse(direct.repeatsFirstField, context)
                for key in [kCVImageBufferTransferFunctionKey, kCVImageBufferColorPrimariesKey,
                            kCVImageBufferYCbCrMatrixKey] {
                    let tag = CVBufferCopyAttachment(pixels, key, nil) as? String
                    if let expectedTag = CVBufferCopyAttachment(expected.pixelBuffer, key, nil) as? String {
                        XCTAssertEqual(tag, expectedTag, "\(context) \(key)")
                    } else {
                        // Unspecified MPEG-2 gets VideoToolbox's guessed tags, like QuickTime.
                        XCTAssertNotNil(tag, "\(context) \(key)")
                    }
                }
                if item.0 == "mpeg2-422" {
                    XCTAssertEqual(CVBufferCopyAttachment(
                        pixels, kCVImageBufferTransferFunctionKey, nil) as? String,
                        kCVImageBufferTransferFunction_ITU_R_709_2 as String, context)
                }
                // VT's software decoder uses a different IDCT from FFmpeg. Differences stay
                // small around keyframes but grow along a long interlaced GOP.
                let isInterlacedMidGOP =
                    item.0 == "mpeg2-interlaced" && abs(time - time.rounded()) > 0.001
                if !isInterlacedMidGOP {
                    let directLuma = try planeBytes(pixels, planes: 1)
                    let expectedLuma = try planeBytes(expected.pixelBuffer, planes: 1)
                    XCTAssertEqual(directLuma.count, expectedLuma.count, context)
                    let differences = zip(directLuma, expectedLuma).map { abs(Int($0) - Int($1)) }
                    XCTAssertLessThanOrEqual(differences.max() ?? 0, 4, context)
                }
            }
            XCTAssertEqual(decoder.softwareDecode.totalFallbackFrames, 0, item.0)
        }
    }

    // MPEG-2 VideoToolbox emits pictures in decode order; B pictures must return in
    // presentation order with matching timestamps.
    func testMPEG2VideoToolboxReordersBFrames() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mpeg2-bframes", withExtension: "mkv"))
        var vtHardware = HardwareCodecs()
        vtHardware.decodeMPEG2 = true
        let decoder = try MediaDecoder(
            url: url, videoStreamIndex: -1, hardware: vtHardware, nativePlanarPlayback: true)
        var softwareHardware = HardwareCodecs()
        softwareHardware.decodeMPEG2 = false
        let reference = try MediaDecoder(
            url: url, videoStreamIndex: -1, hardware: softwareHardware)
        defer {
            decoder.close()
            reference.close()
        }
        let path = await decoder.activeDecodePath()
        guard path == "vt-software" || path == "vt-hardware" else {
            throw XCTSkip("VideoToolbox MPEG-2 decoding is unavailable: \(path)")
        }
        for time in [0.0, 0.04, 0.08, 0.2, 0.48, 0.68, 0.92] {
            let directSeek = try await decoder.seek(to: time)
            let direct = try XCTUnwrap(directSeek, "\(time)")
            let expectedSeek = try await reference.seek(to: time)
            let expected = try XCTUnwrap(expectedSeek, "\(time)")
            XCTAssertEqual(direct.presentationTime, expected.presentationTime, accuracy: 0.001, "\(time)")
            let directLuma = try planeBytes(direct.pixelBuffer, planes: 1)
            let expectedLuma = try planeBytes(expected.pixelBuffer, planes: 1)
            XCTAssertEqual(directLuma.count, expectedLuma.count, "\(time)")
            let differences = zip(directLuma, expectedLuma).map { abs(Int($0) - Int($1)) }
            XCTAssertLessThanOrEqual(differences.max() ?? 0, 20, "\(time)")
        }
    }

    // 160x96 VP9 for 1 s, then 128x72: the pool must be recreated at the change and stay
    // bounded over many seeks across it.
    func testResolutionChangeAndRepeatedSeeksReusePool() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "vp9-resolution-change", withExtension: "mkv"))
        var hardware = HardwareCodecs()
        hardware.decodeVP9 = false
        let decoder = try MediaDecoder(
            url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true)
        let reference = try MediaDecoder(
            url: url, videoStreamIndex: -1, hardware: hardware, directSoftwarePictures: false)
        defer {
            decoder.close()
            reference.close()
        }
        var held: [VideoFrame] = []
        for index in 0..<50 {
            let time = Double((index * 7) % 16) / 8
            let frameSeek = try await decoder.seek(to: time)
            let frame = try XCTUnwrap(frameSeek, "\(time)")
            let pixels = frame.pixelBuffer
            let large = time < 1
            XCTAssertEqual(CVPixelBufferGetWidth(pixels), large ? 160 : 128, "\(time)")
            XCTAssertEqual(CVPixelBufferGetHeight(pixels), large ? 96 : 72, "\(time)")
            XCTAssertTrue(CVBufferHasAttachment(pixels, "VidCoreSoftwareLease" as CFString), "\(time)")
            if index % 10 == 0 {
                let expectedSeek = try await reference.seek(to: time)
                let expected = try XCTUnwrap(expectedSeek)
                XCTAssertEqual(try planeBytes(frame.withStandardPlanes.pixelBuffer),
                               try planeBytes(expected.pixelBuffer), "\(time)")
                held.append(frame)
            }
        }
        let statistics = decoder.softwareDecode
        XCTAssertEqual(statistics.totalFallbackFrames, 0)
        XCTAssertEqual(statistics.poolsCreated, 2, "alternating sizes reuse the previous pool")
        XCTAssertGreaterThan(statistics.poolReuses, statistics.poolSurfacesCreated, "\(statistics)")
        XCTAssertLessThan(statistics.poolPeakLive, 32)
        // Pictures held across pool recreation keep their contents.
        for frame in held { XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixelBuffer)) }
        held.removeAll()
        decoder.close()
        XCTAssertEqual(decoder.softwareDecode.poolLive, 0, "closing releases every pooled picture")
    }

    // LUMA and CHROMA hooks on direct 10/12-bit pictures scale planes on the GPU without CPU
    // packing, matching the standard pictures they replace.
    func testPlaneHooksUseDirectPicturesWithoutPacking() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let directory = try ProcessingChecks.makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try """
            //!HOOK LUMA
            float4 hook(texture2d<float> y, texture2d<float> luma, sampler smp,
                        float2 pos, constant VideoHookContext &ctx) {
                return y.sample(smp, pos) * 0.8 + 0.1;
            }
            """.write(to: directory.appendingPathComponent("luma.metal"), atomically: true, encoding: .utf8)
        try """
            //!HOOK CHROMA
            float4 hook(texture2d<float> c, texture2d<float> luma, sampler smp,
                        float2 pos, constant VideoHookContext &ctx) {
                return float4(c.sample(smp, pos).g, c.sample(smp, pos).r, 0.0, 1.0);
            }
            """.write(to: directory.appendingPathComponent("chroma.metal"), atomically: true, encoding: .utf8)
        let engine = try XCTUnwrap(RenderingEngine(device: device, shaderDirectory: directory))
        let compiled = DispatchSemaphore(value: 0)
        engine.setShaderCompilationHandler { _ in compiled.signal() }
        var picture = VideoPictureAdjustments()
        picture.processing.dither = .off
        picture.processing.userShaders = ["luma.metal", "chroma.metal"]

        var hardware = HardwareCodecs()
        hardware.decodeH264 = false
        hardware.decodeAV1 = false
        for (name, ext) in [("h264-high10", "mp4"), ("av1-grain-420-12", "mkv")] {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext))
            let decoder = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true)
            defer { decoder.close() }
            let decoded = try await decoder.seek(to: 0.25)
            let frame = try XCTUnwrap(decoded, name)
            XCTAssertTrue(VideoDisplaySample.requiresMetal(frame.pixelBuffer), name)
            let target = try ProcessingChecks.makeTargetTexture(
                device: device, width: CVPixelBufferGetWidth(frame.pixelBuffer),
                height: CVPixelBufferGetHeight(frame.pixelBuffer), format: .bgra8Unorm)
            let render = { (frame: VideoFrame) in
                try ProcessingChecks.renderAndReadBGRA8(engine: engine, frame: frame, target: target, picture: picture)
            }
            if name == "h264-high10" {
                _ = try render(frame)
                for _ in picture.processing.userShaders {
                    XCTAssertEqual(compiled.wait(timeout: .now() + .seconds(10)), .success)
                }
            }
            let direct = try render(frame)
            XCTAssertTrue(engine.processingStatistics.chain.contains("luma.metal · chroma.metal"),
                          engine.processingStatistics.chain)
            XCTAssertEqual(decoder.softwareDecode.packedBytes, 0, "\(name): hooks must not pack on the CPU")
            let standard = try render(frame.withStandardPlanes)
            let worst = zip(direct, standard).map { abs(Int($0) - Int($1)) }.max() ?? 0
            XCTAssertLessThanOrEqual(worst, 1, name)
        }
    }

    func testAV1InterFramesAndDrain() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "av1-10-grain4", withExtension: "mkv"))
        func decode(native: Bool) async throws -> [VideoFrame] {
            var hardware = HardwareCodecs()
            hardware.decodeAV1 = false
            let decoder = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: native)
            defer { decoder.close() }
            var frames: [VideoFrame] = []
            while let packet = try await decoder.demuxNextPacket() {
                for case .video(let frame) in await decoder.decodePacket(packet) {
                    frames.append(frame)
                }
            }
            await decoder.flushMediaDecoder()
            while let frame = await decoder.drainVideoFrame() { frames.append(frame) }
            XCTAssertEqual(decoder.decodeCounts.directSoftware, native ? frames.count : 0)
            XCTAssertEqual(decoder.decodeCounts.metalAV1Grain, native ? frames.count : 0)
            return frames
        }
        let direct = try await decode(native: true)
        let reference = try await decode(native: false)
        XCTAssertEqual(direct.count, 8)
        XCTAssertEqual(direct.map(\.presentationTime), reference.map(\.presentationTime))
        for (frame, expected) in zip(direct, reference) {
            XCTAssertTrue(CVBufferHasAttachment(frame.pixelBuffer, "VidCoreMetalAV1Grain" as CFString))
            XCTAssertEqual(try samples(frame.withStandardPlanes.pixelBuffer), try samples(expected.pixelBuffer))
        }
    }

    // 96x64 testsrc2 at 8 fps, SVT-AV1 keyint 4. av1_metadata marks the sequence full range
    // while the container says video range. av1-config-obus.mp4 removes in-band sequence
    // headers and patches av1C to carry it; FFmpeg's libdav1d cannot decode it, so compare with the in-band source.
    func testAV1ConfigOBUsAndSequenceHeaderRange() async throws {
        let bundle = Bundle(for: Self.self)
        let url = try XCTUnwrap(bundle.url(forResource: "av1-config-obus", withExtension: "mp4"))
        let source = try XCTUnwrap(bundle.url(forResource: "av1-full-range", withExtension: "mkv"))
        var hardware = HardwareCodecs()
        hardware.decodeAV1 = false
        let decoder = try MediaDecoder(
            url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true)
        let reference = try MediaDecoder(url: source, videoStreamIndex: -1, hardware: hardware)
        defer {
            decoder.close()
            reference.close()
        }
        // Each seek flushes dav1d, which forgets the sequence header.
        for time in [0.0, 1.125, 0.5, 1.875, 0.25] {
            let direct = try await decoder.seek(to: time)
            let cpu = try await reference.seek(to: time)
            let frame = try XCTUnwrap(direct, "\(time)")
            let expected = try XCTUnwrap(cpu, "\(time)")
            XCTAssertEqual(frame.presentationTime, time, accuracy: 0.001)
            let pixels = frame.pixelBuffer
            XCTAssertTrue(CVBufferHasAttachment(pixels, "VidCoreSoftwareLease" as CFString))
            let format = try XCTUnwrap(PlaneFormat(CVPixelBufferGetPixelFormatType(pixels)))
            XCTAssertEqual(format.isFullRange, true, "\(time)")
            XCTAssertEqual(try samples(frame.withStandardPlanes.pixelBuffer),
                           try samples(expected.pixelBuffer), "\(time)")
        }
    }

    /// Visible bytes of every plane, sized from the format's bits per block.
    private func planeBytes(_ buffer: CVPixelBuffer, planes count: Int? = nil) throws -> Data {
        let description = CVPixelFormatDescriptionCreateWithPixelFormatType(
            nil, CVPixelBufferGetPixelFormatType(buffer)) as? [String: Any]
        let planes = try XCTUnwrap(description?[kCVPixelFormatPlanes as String] as? [[String: Any]])
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var bytes = Data()
        for plane in 0..<(count ?? CVPixelBufferGetPlaneCount(buffer)) {
            let bits = try XCTUnwrap(planes[plane][kCVPixelFormatBitsPerBlock as String] as? Int)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                let start = base.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
                bytes.append(start.assumingMemoryBound(to: UInt8.self),
                             count: CVPixelBufferGetWidthOfPlane(buffer, plane) * bits / 8)
            }
        }
        return bytes
    }

    private func samples(_ buffer: CVPixelBuffer) throws -> Data {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var bytes = Data()
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            let bytesPerPixel = CVPixelBufferGetPlaneCount(buffer) == 2 ? (plane == 0 ? 2 : 4) : 1
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                let start = base.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
                bytes.append(start.assumingMemoryBound(to: UInt8.self),
                             count: CVPixelBufferGetWidthOfPlane(buffer, plane) * bytesPerPixel)
            }
        }
        return bytes
    }
}
