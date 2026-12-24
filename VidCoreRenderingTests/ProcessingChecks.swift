import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox
@testable import VidCore
@testable import VidCoreEngine

enum ProcessingChecks {
    // MARK: - 1. Bypass & Split-Screen A/B Compare

    static func testBypassAndSplitCompare(device: MTLDevice, engine: RenderingEngine) throws {
        let buffer = try makeNV12Buffer(width: 256, height: 256) { _, _ in (128, 128, 128) }
        let frame = makeFrame(buffer)
        let targetTex = try makeTargetTexture(device: device, width: 256, height: 256, format: .bgra8Unorm)

        var rawPic = VideoPictureAdjustments()
        rawPic.processing.dither = .off
        let rawPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: rawPic)

        var brightPic = rawPic
        brightPic.brightness = 0.25
        let brightPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: brightPic)

        let rawMid = luma8(rawPixels, width: 256, x: 128, y: 128)
        let brightMid = luma8(brightPixels, width: 256, x: 128, y: 128)
        try expect(brightMid > rawMid + 30, "Expected brightness +0.25 to raise luma (\(rawMid) -> \(brightMid))")

        var bypassPic = brightPic
        bypassPic.comparison = .bypass
        let bypassPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: bypassPic)
        let bypassMid = luma8(bypassPixels, width: 256, x: 128, y: 128)
        try expect(abs(bypassMid - rawMid) <= 1, "Bypassed pixel (\(bypassMid)) should match raw (\(rawMid))")
        try expect(engine.renderMode.contains("Bypassed"), "Expected renderMode to include Bypassed, got \(engine.renderMode)")

        var splitPic = brightPic
        splitPic.comparison = .split(0.5)
        let splitPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: splitPic)
        let leftVal = luma8(splitPixels, width: 256, x: 64, y: 128)
        let rightVal = luma8(splitPixels, width: 256, x: 192, y: 128)
        try expect(abs(leftVal - rawMid) <= 1, "Split left (\(leftVal)) should match raw (\(rawMid))")
        try expect(abs(rightVal - brightMid) <= 1, "Split right (\(rightVal)) should match processed (\(brightMid))")
        try expect(engine.renderMode.contains("Split Compare"), "Expected renderMode to include Split Compare")
        print("  [PASS] Hold-to-Bypass & Split-Screen A/B Compare (raw=\(rawMid), processed=\(brightMid), splitL=\(leftVal), splitR=\(rightVal))")
    }

    // MARK: - 2. All Dither Modes (Off, Ordered, Noise, Blue Noise, Error Diffusion)

    static func testAllDitherModes(device: MTLDevice, engine: RenderingEngine) throws {
        // 10-bit P010 mid-gray between two 8-bit steps (~128.37 / 255).
        let y10: UInt16 = 505 << 6
        let buffer = try makeP010Buffer(width: 256, height: 256, y: y10, cb: 512 << 6, cr: 512 << 6)
        let frame = makeFrame(buffer)
        let targetTex = try makeTargetTexture(device: device, width: 256, height: 256, format: .bgra8Unorm)

        var offPic = VideoPictureAdjustments()
        offPic.processing.dither = .off
        let offPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: offPic)
        let offStats = channelStats(offPixels)
        try expect(offStats.stddev < 0.01, "Dither off should be uniform, got stddev=\(offStats.stddev)")

        var ordPic = offPic
        ordPic.processing.dither = .ordered
        let ord1 = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: ordPic)
        let ord2 = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: ordPic)
        let ordStats = channelStats(ord1)
        try expect(ordStats.stddev > 0.05, "Ordered dither should vary across adjacent levels")
        try expect(ord1 == ord2, "Ordered dither should be static across frames")

        var noisePic = offPic
        noisePic.processing.dither = .noise
        let n1 = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: noisePic)
        let n2 = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: noisePic)
        let nStats = channelStats(n1)
        try expect(nStats.stddev > 0.05, "Temporal noise should vary across adjacent levels")
        try expect(n1 != n2, "Temporal noise should vary across frames")

        var bnPic = offPic
        bnPic.processing.dither = .blueNoise
        let bn1 = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: bnPic)
        let bn2 = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: bnPic)
        let bnStats = channelStats(bn1)
        try expect(bnStats.stddev > 0.05, "Blue noise should dither across adjacent levels, got stddev=\(bnStats.stddev)")
        try expect(bn1 != bn2, "Blue noise should vary temporally across frames")

        var edPic = offPic
        edPic.processing.dither = .errorDiffusion
        let edPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: edPic)
        let edStats = channelStats(edPixels)
        try expect(edStats.stddev > 0.05, "Error diffusion should dither across adjacent levels, got stddev=\(edStats.stddev)")
        try expect(abs(edStats.mean - bnStats.mean) < 1.0, "Error diffusion mean (\(edStats.mean)) should match unbiased mean (\(bnStats.mean))")
        print(String(format: "  [PASS] Dithering (off=%.2f, ord=%.2f, noise=%.2f, blueNoise=%.2f, errorDiff=%.2f)",
                     offStats.mean, ordStats.mean, nStats.mean, bnStats.mean, edStats.mean))
    }

    // MARK: - 3. Chroma Upscalers & Chroma-Location Accuracy

    static func testChromaUpscalersAndSiting(device: MTLDevice, engine: RenderingEngine) throws {
        let makeChromaStep: (CFString) throws -> CVPixelBuffer = { location in
            let buf = try makeNV12Buffer(width: 64, height: 64) { x, _ in
                (x < 32 ? 64 : 192, 128, x < 32 ? 128 : 220)
            }
            CVBufferSetAttachment(buf, kCVImageBufferChromaLocationTopFieldKey, location, .shouldPropagate)
            return buf
        }

        let leftBuf = try makeChromaStep(kCVImageBufferChromaLocation_Left)
        let centerBuf = try makeChromaStep(kCVImageBufferChromaLocation_Center)
        let targetTex = try makeTargetTexture(device: device, width: 64, height: 64, format: .bgra8Unorm)

        var pic = VideoPictureAdjustments()
        pic.processing.dither = .off
        let leftPixels = try renderAndReadBGRA8(engine: engine, frame: makeFrame(leftBuf), target: targetTex, picture: pic)
        let centerPixels = try renderAndReadBGRA8(engine: engine, frame: makeFrame(centerBuf), target: targetTex, picture: pic)

        let leftR = red8(leftPixels, width: 64, x: 31, y: 32)
        let centerR = red8(centerPixels, width: 64, x: 31, y: 32)
        try expect(leftR != centerR, "Expected Left vs Center chroma siting to shift boundary sample (both=\(leftR))")

        for upscaler in [VideoChromaUpscaler.bicubic, .lanczos, .guided] {
            var cPic = pic
            cPic.processing.chromaUpscaler = upscaler
            _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(leftBuf), target: targetTex, picture: cPic)
            try expect(engine.processingStatistics.chain.contains(upscaler.label),
                       "Expected \(upscaler.label) in chain, got \(engine.processingStatistics.chain)")
        }
        print("  [PASS] Chroma Upscalers & Siting (Left R=\(leftR), Center R=\(centerR); Bicubic/Lanczos/Guided OK)")
    }

    // MARK: - 4. Image Scalers, Linear-Light Downscaling & Anti-Ringing

    static func testImageScalersAndLinearDownscale(device: MTLDevice, engine: RenderingEngine) throws {
        let smallBuf = try makeNV12Buffer(width: 64, height: 64) { x, _ in
            (x < 32 ? 64 : 200, 128, 128)
        }
        let upTarget = try makeTargetTexture(device: device, width: 256, height: 256, format: .bgra8Unorm)
        for scaler in [VideoScaler.catmullRom, .spline36, .lanczos3, .jinc, .metalFX] {
            var pic = VideoPictureAdjustments()
            pic.processing.dither = .off
            pic.processing.upscaler = scaler
            let px = try renderAndReadBGRA8(engine: engine, frame: makeFrame(smallBuf), target: upTarget, picture: pic)
            let left = luma8(px, width: 256, x: 32, y: 128)
            let right = luma8(px, width: 256, x: 224, y: 128)
            try expect(right > left + 100, "Upscaler \(scaler.label) failed to preserve contrast (\(left) vs \(right))")
            if scaler == .jinc {
                try expect(engine.processingStatistics.chain.contains("Jinc ↑"), "Expected the 2D Jinc pass")
                pic.processing.antiRinging = false
                let unclamped = try renderAndReadBGRA8(
                    engine: engine, frame: makeFrame(smallBuf), target: upTarget, picture: pic)
                let row = (0..<256).map { luma8(unclamped, width: 256, x: $0, y: 128) }
                let clamped = (0..<256).map { luma8(px, width: 256, x: $0, y: 128) }
                try expect(row.min()! < left - 1 && row.max()! > right + 1,
                           "The test edge should exhibit Jinc ringing")
                try expect(clamped.allSatisfy { (left - 1...right + 1).contains($0) },
                           "Jinc anti-ringing should keep samples between the two plateaus")
            }
        }

        let stripeBuf = try makeNV12Buffer(width: 256, height: 256) { x, _ in
            ((x & 1) == 0 ? 16 : 235, 128, 128)
        }
        let downTarget = try makeTargetTexture(device: device, width: 64, height: 64, format: .bgra8Unorm)
        var gammaDown = VideoPictureAdjustments()
        gammaDown.processing.dither = .off
        gammaDown.processing.downscaler = .spline36
        gammaDown.processing.linearLightDownscaling = false
        let gammaPx = try renderAndReadBGRA8(engine: engine, frame: makeFrame(stripeBuf), target: downTarget, picture: gammaDown)

        var linearDown = gammaDown
        linearDown.processing.linearLightDownscaling = true
        let linearPx = try renderAndReadBGRA8(engine: engine, frame: makeFrame(stripeBuf), target: downTarget, picture: linearDown)

        let gammaMean = channelStats(gammaPx).mean
        let linearMean = channelStats(linearPx).mean
        try expect(linearMean > gammaMean + 20,
                   "Linear-light downscaling (\(linearMean)) should be brighter than gamma-light (\(gammaMean))")
        print(String(format: "  [PASS] Image Scalers & Linear-Light Downscale (CatmullRom/Spline36/Lanczos3/Jinc/MetalFX OK; downscale gamma=%.1f vs linear=%.1f)",
                     gammaMean, linearMean))
    }

    // MARK: - 5. 8x8 Deblocking

    static func testDeblocking(device: MTLDevice, engine: RenderingEngine) throws {
        let buf = try makeNV12Buffer(width: 128, height: 128) { x, _ in
            (x < 64 ? 120 : 126, 128, 128)
        }
        let targetTex = try makeTargetTexture(device: device, width: 128, height: 128, format: .bgra8Unorm)

        var offPic = VideoPictureAdjustments()
        offPic.processing.dither = .off
        let offPx = try renderAndReadBGRA8(engine: engine, frame: makeFrame(buf), target: targetTex, picture: offPic)
        let offStep = abs(luma8(offPx, width: 128, x: 64, y: 64) - luma8(offPx, width: 128, x: 63, y: 64))

        var dbPic = offPic
        dbPic.processing.deblock = .high
        let dbPx = try renderAndReadBGRA8(engine: engine, frame: makeFrame(buf), target: targetTex, picture: dbPic)
        let dbStep = abs(luma8(dbPx, width: 128, x: 64, y: 64) - luma8(dbPx, width: 128, x: 63, y: 64))
        try expect(dbStep < offStep, "Deblocking should reduce 8x8 block step (\(offStep) -> \(dbStep))")
        print("  [PASS] 8x8 Deblocking (block step \(offStep) -> \(dbStep))")
    }

    // MARK: - 6. Fade-Aware Debanding

    static func testFadeAwareDebanding(device: MTLDevice, engine: RenderingEngine) throws {
        let targetTex = try makeTargetTexture(device: device, width: 128, height: 128, format: .bgra8Unorm)
        var pic = VideoPictureAdjustments()
        pic.processing.deband = .low
        pic.processing.debandFadeBoost = true
        pic.processing.dither = .off

        let levels: [UInt8] = [140, 136, 132, 128, 124]
        var detectedFade = false
        for yVal in levels {
            let buf = try makeNV12Buffer(width: 128, height: 128) { x, _ in
                (x < 64 ? yVal : yVal &+ 1, 128, 128)
            }
            _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(buf), target: targetTex, picture: pic)
            if engine.processingStatistics.chain.contains("(Fade)") {
                detectedFade = true
            }
        }
        try expect(detectedFade, "Expected fade-aware debanding to activate on smooth luma ramp; chain=\(engine.processingStatistics.chain)")
        engine.flush()
        for yVal: UInt8 in [120, 124, 120, 124, 120] {
            let buf = try makeNV12Buffer(width: 128, height: 128) { _, _ in (yVal, 128, 128) }
            _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(buf), target: targetTex, picture: pic)
            try expect(!engine.processingStatistics.chain.contains("(Fade)"),
                       "Alternating mean luma must not be classified as a fade")
        }
        print("  [PASS] Fade-Aware Debanding (chain=\(engine.processingStatistics.chain))")
    }

    // MARK: - 7. Sharpening Modes (CAS & AdaptiveSharpen)

    static func testSharpeningModes(device: MTLDevice, engine: RenderingEngine) throws {
        let buffer = try makeNV12Buffer(width: 128, height: 128) { x, _ in
            (x < 64 ? 96 : 160, 128, 128)
        }
        let frame = makeFrame(buffer)
        let targetTex = try makeTargetTexture(device: device, width: 128, height: 128, format: .bgra8Unorm)

        var offPic = VideoPictureAdjustments()
        offPic.processing.dither = .off
        let basePixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: offPic)
        let baseFlat = luma8(basePixels, width: 128, x: 16, y: 64)

        var casPic = offPic
        casPic.processing.sharpen = .high
        casPic.processing.sharpenMode = .cas
        let casPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: casPic)
        try expect(abs(luma8(casPixels, width: 128, x: 16, y: 64) - baseFlat) <= 1, "CAS should leave flat areas untouched")

        var sharpPic = offPic
        sharpPic.processing.sharpen = .high
        sharpPic.processing.sharpenMode = .adaptive
        let sharpPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: sharpPic)
        let sharpFlat = luma8(sharpPixels, width: 128, x: 16, y: 64)
        try expect(abs(sharpFlat - baseFlat) <= 1, "AdaptiveSharpen should leave flat areas untouched (\(baseFlat) vs \(sharpFlat))")
        try expect(engine.processingStatistics.chain.contains("AdaptiveSharpen"), "Expected AdaptiveSharpen in chain")
        let upscaled = try makeTargetTexture(device: device, width: 256, height: 256, format: .bgra8Unorm)
        _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: upscaled, picture: sharpPic)
        try expect(engine.processingStatistics.chain.contains("Bilinear ↑"),
                   "Sharpening should run after scaling to the drawn size")
        print("  [PASS] Sharpening Modes (CAS & AdaptiveSharpen OK, flat=\(baseFlat)->\(sharpFlat))")
    }

    // MARK: - 8. HDR BT.2390 Tone Mapping, Dynamic Peak Detection & Gamut Compression

    static func testHDRToneMappingAndPeakDetection(device: MTLDevice, engine: RenderingEngine) throws {
        // 10-bit PQ BT.2020 frame at ~1000 nits (PQ ~0.7518 -> video range Y = 64 + 0.7518*876 = 723)
        let y10: UInt16 = 723 << 6
        let buf = try makeP010Buffer(width: 128, height: 128, y: y10, cb: 512 << 6, cr: 512 << 6)
        CVBufferSetAttachment(buf, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buf, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(buf, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)

        let frame = VideoFrame(pixelBuffer: buf, presentationTime: 0, isHDR: true, colorTransfer: 16)
        let targetTex = try makeTargetTexture(device: device, width: 128, height: 128, format: .bgra8Unorm)

        var pic = VideoPictureAdjustments()
        pic.processing.dither = .off
        pic.processing.toneMapping = .vidcore
        pic.processing.dynamicPeakDetection = true
        pic.processing.gamutCompression = true

        // Render 2 frames so the 1-frame-latency PQ histogram publishes measuredPeakNits
        _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: pic)
        let px = try renderAndReadBGRA8(engine: engine, frame: frame, target: targetTex, picture: pic)
        let val = luma8(px, width: 128, x: 64, y: 64)
        try expect(val > 180 && val <= 255, "Expected 1000-nit PQ tone-mapped to bright SDR, got \(val)")
        let measured = engine.processingStatistics.measuredPeakNits ?? 0
        try expect(measured > 500 && measured < 2000, "Expected dynamic peak ~1000 nits, got \(measured)")

        let satBuf = try makeP010Buffer(width: 128, height: 128, y: 650 << 6, cb: 350 << 6, cr: 720 << 6)
        CVBufferSetAttachment(satBuf, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(satBuf, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(satBuf, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        let satFrame = VideoFrame(pixelBuffer: satBuf, presentationTime: 0, isHDR: true, colorTransfer: 16)

        var noDesat = pic
        noDesat.processing.dynamicPeakDetection = false
        noDesat.processing.hdrTargetPeakNits = 100
        noDesat.processing.hdrHighlightDesaturation = 0
        noDesat.processing.hdrContrastRecovery = 0
        let pxNoDesat = try renderAndReadBGRA8(engine: engine, frame: satFrame, target: targetTex, picture: noDesat)

        var withDesat = noDesat
        withDesat.processing.hdrHighlightDesaturation = 1.0
        withDesat.processing.hdrContrastRecovery = 0.8
        let pxWithDesat = try renderAndReadBGRA8(engine: engine, frame: satFrame, target: targetTex, picture: withDesat)
        try expect(pxNoDesat != pxWithDesat, "Expected contrast recovery / highlight desaturation to affect HDR tone mapping")
        var uncapped = noDesat
        uncapped.processing.hdrTargetPeakNits = 1000
        let pxWithManualPeak = try renderAndReadBGRA8(
            engine: engine, frame: satFrame, target: targetTex, picture: uncapped)
        try expect(pxWithManualPeak == pxNoDesat, "An HDR manual peak above 100 nits must not clip the SDR output")
        print(String(format: "  [PASS] HDR BT.2390 Tone Mapping, Dynamic Peak & Controls (SDR=%d, measuredPeak=%.0f nits, desat/contrast OK)",
                     val, measured))
    }

    // MARK: - 9. Smooth Motion Frame Blending

    static func testSmoothMotionBlending(device: MTLDevice, engine: RenderingEngine) throws {
        let darkBuf = try makeNV12Buffer(width: 128, height: 128) { _, _ in (60, 128, 128) }
        let brightBuf = try makeNV12Buffer(width: 128, height: 128) { _, _ in (200, 128, 128) }
        let targetTex = try makeTargetTexture(device: device, width: 128, height: 128, format: .bgra8Unorm)

        var pic = VideoPictureAdjustments()
        pic.processing.dither = .off
        let darkPx = try renderAndReadBGRA8(engine: engine, frame: makeFrame(darkBuf), target: targetTex, picture: pic)
        let brightPx = try renderAndReadBGRA8(engine: engine, frame: makeFrame(brightBuf), target: targetTex, picture: pic)
        let blendPx = try renderAndReadBGRA8(
            engine: engine, frame: makeFrame(darkBuf), target: targetTex, picture: pic,
            blending: (makeFrame(brightBuf), 0.5))

        let d = luma8(darkPx, width: 128, x: 64, y: 64)
        let b = luma8(brightPx, width: 128, x: 64, y: 64)
        let m = luma8(blendPx, width: 128, x: 64, y: 64)
        let expected = (d + b) / 2
        try expect(abs(m - expected) <= 3, "Expected 50% blend ~\(expected), got \(m)")
        try expect(engine.renderMode.contains("Blend 50%"), "Expected Blend 50% in renderMode, got \(engine.renderMode)")

        // Start each engine at the same temporal dither phase.
        guard let blueNoiseEngine = RenderingEngine(device: device),
              let diffusionEngine = RenderingEngine(device: device)
        else { throw ProbeError("Could not create dither comparison engines") }
        let first = try makeP010Buffer(width: 128, height: 128, y: 505 << 6, cb: 512 << 6, cr: 512 << 6)
        let second = try makeP010Buffer(width: 128, height: 128, y: 625 << 6, cb: 512 << 6, cr: 512 << 6)
        let next = (makeFrame(second), Float(0.5))
        pic.processing.dither = .blueNoise
        let blueNoise = try renderAndReadBGRA8(
            engine: blueNoiseEngine, frame: makeFrame(first), target: targetTex, picture: pic, blending: next)
        pic.processing.dither = .errorDiffusion
        let diffusion = try renderAndReadBGRA8(
            engine: diffusionEngine, frame: makeFrame(first), target: targetTex, picture: pic, blending: next)
        try expect(diffusion == blueNoise, "Smooth-motion fallback should use blue noise for both inputs")
        print("  [PASS] Smooth Motion Frame Blending (dark=\(d), bright=\(b), blend50%=\(m))")
    }

    // MARK: - 10. Black-Bar Detection & Auto-Cropping

    static func testBlackBarDetection(device: MTLDevice, engine: RenderingEngine) throws {
        engine.resetPictureAnalysis()
        let targetTex = try makeTargetTexture(device: device, width: 256, height: 256, format: .bgra8Unorm)
        var pic = VideoPictureAdjustments()
        pic.processing.dither = .off
        pic.processing.blackBars = .crop

        for _ in 0..<10 {
            let buf = try makeNV12Buffer(width: 256, height: 256) { _, y in
                (y < 40 || y >= 216 ? 16 : 180, 128, 128)
            }
            _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(buf), target: targetTex, picture: pic)
        }
        try expect(engine.renderMode.contains("Cropped to 256×176"), "Expected confirmed 40px letterbox bars")

        for _ in 0..<4 {
            let black = try makeNV12Buffer(width: 256, height: 256) { _, _ in (16, 128, 128) }
            _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(black), target: targetTex, picture: pic)
        }
        try expect(engine.renderMode.contains("Cropped to 256×176"), "A black frame should preserve the known crop")

        for _ in 0..<4 {
            let mixed = try makeNV12Buffer(width: 256, height: 256) { x, y in
                (x < 30 || x >= 226 || y < 20 || y >= 216 ? 16 : 180, 128, 128)
            }
            _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(mixed), target: targetTex, picture: pic)
        }
        try expect(engine.renderMode.contains("Cropped to 256×196"),
                   "Picture growth should relax the top crop without immediately tightening the sides")
        // A seek keeps the confirmed crop, so the window doesn't bounce while seeking.
        engine.resetPictureAnalysis()
        let full = try makeNV12Buffer(width: 256, height: 256) { _, _ in (180, 128, 128) }
        _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(full), target: targetTex, picture: pic)
        try expect(engine.renderMode.contains("Cropped to 256×196"), "A seek should keep the confirmed crop")
        // Picture filling the frame after it uncrops at once, without confirmation.
        for _ in 0..<4 {
            let frame = try makeNV12Buffer(width: 256, height: 256) { _, _ in (180, 128, 128) }
            _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(frame), target: targetTex, picture: pic)
        }
        try expect(!engine.renderMode.contains("Cropped to"), "A full picture should clear the crop")
        engine.flush()
        _ = try renderAndReadBGRA8(engine: engine, frame: makeFrame(full), target: targetTex, picture: pic)
        try expect(!engine.renderMode.contains("Cropped to"), "A flush should clear the crop")
        print("  [PASS] Black-Bar Confirmation, Dark Frames, Picture Growth, Seeks and Flush")
    }

    // MARK: - 11. HDR10+ to Dolby Vision Profile 8.1 RPU Synthesis

    static func testHDR10PlusToDolbyVisionRPU() throws {
        let maxPQ12: UInt16 = 3079 // ~1000 nits
        let avgPQ12: UInt16 = 2250 // ~150 nits
        guard let rpu = SynthesizeProfile81RPUFromHDR10Plus(0, maxPQ12, avgPQ12) else {
            throw ProbeError("SynthesizeProfile81RPUFromHDR10Plus returned nil")
        }
        try expect(rpu.first == 0x19, "Expected synthesized RPU to start with 0x19")
        try expect(rpu.count >= 40, "Expected non-trivial Profile 8.1 RPU, got \(rpu.count) bytes")
        let oriented = OrientDolbyVisionRPU(rpu, 0, 1, 2, 3)
        try expect(oriented != nil, "Synthesized Profile 8.1 RPU failed CRC/structure validation in OrientDolbyVisionRPU")

        let buf = try makeP010Buffer(width: 128, height: 128, y: 723 << 6, cb: 512 << 6, cr: 512 << 6)
        CVBufferSetAttachment(buf, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buf, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(buf, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        var frame = VideoFrame(
            pixelBuffer: buf, presentationTime: 0, isHDR: true, colorTransfer: 16,
            doviProfile: 8, dolbyVisionRPU: rpu)
        frame.inferredDolbyVisionCompatibilityID = 1
        frame.isHDR10Plus = true
        frame.hdr10PlusPeakNits = 1000
        let sample = DolbyVisionSample.make(
            from: frame, compatibilityID: 1,
            duration: CMTime(value: 1, timescale: 24), immediately: true)
        try expect(sample != nil, "DolbyVisionSample.make failed for synthesized HDR10+ Profile 8.1 frame")
        print("  [PASS] HDR10+ -> Dolby Vision Profile 8.1 RPU (\(rpu.count) bytes, CRC valid, CMSampleBuffer OK)")
    }

    // MARK: - Processing Interactions and Configuration

    static func testSplitPreservesProcessingHistory(device: MTLDevice, engine: RenderingEngine) throws {
        engine.flush()
        let target = try makeTargetTexture(device: device, width: 64, height: 64, format: .bgra8Unorm)
        var picture = VideoPictureAdjustments()
        picture.comparison = .split(0.5)
        picture.processing.dither = .off
        picture.processing.dynamicPeakDetection = true
        picture.processing.deband = .low
        for level in stride(from: UInt16(723), through: 675, by: -12) {
            let frame = try makePQFrame(level: level)
            _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: target, picture: picture)
        }
        let stats = engine.processingStatistics
        try expect(stats.chain.contains("Peak Detection") && stats.chain.contains("(Fade)"),
                   "Split comparison should retain the processed side's chain and fade history, got \(stats.chain)")
        let peak = stats.measuredPeakNits ?? 0
        try expect((600...1500).contains(peak), "Split comparison should retain the measured HDR peak, got \(peak)")
        let capture = engine.captureScreenshot(
            try makePQFrame(level: 650), geometry: .init(), hints: .init(), isHDR: true, colorSpace: nil,
            picture: picture)
        try expect(capture?.sdrImage != nil, "Expected an HDR capture with an SDR fallback")
        let afterCapture = engine.processingStatistics
        try expect(afterCapture.chain == stats.chain && afterCapture.measuredPeakNits == stats.measuredPeakNits,
                   "An offscreen capture should leave display analysis intact")
        print("  [PASS] Split Comparison and Capture Preserve HDR Peak and Fade Detection")
    }

    static func testPeakResetDropsPendingMeasurement(device: MTLDevice, engine: RenderingEngine) throws {
        engine.flush()
        let texture = try makeTargetTexture(device: device, width: 64, height: 64, format: .bgra8Unorm)
        let target = RenderTarget(
            texture: texture, displayPeakNits: 100, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            pointScale: 1, fillsViewport: true)
        var picture = VideoPictureAdjustments()
        picture.processing.dynamicPeakDetection = true
        let bright = try makePQFrame(level: 723)
        guard let pending = engine.render(bright, to: target, geometry: .init(), hints: .init(), picture: picture)
        else { throw ProbeError("Failed to encode the pre-flush peak sample") }
        engine.flush()
        pending.commit()
        pending.waitUntilCompleted()
        if let error = pending.error { throw error }

        let dim = try makePQFrame(level: 550)
        _ = try renderAndReadBGRA8(engine: engine, frame: dim, target: texture, picture: picture)
        try expect(engine.processingStatistics.measuredPeakNits == nil,
                   "A pre-flush histogram must not establish the post-flush peak")
        _ = try renderAndReadBGRA8(engine: engine, frame: dim, target: texture, picture: picture)
        let peak = engine.processingStatistics.measuredPeakNits ?? 0
        try expect((130...200).contains(peak), "Expected the new PQ scene's peak, got \(peak)")
        print("  [PASS] HDR Peak Reset Discards In-Flight Samples")
    }

    static func testPeakIncludesPartialThreadgroups(device: MTLDevice, engine: RenderingEngine) throws {
        engine.flush()
        let texture = try makeTargetTexture(device: device, width: 72, height: 68, format: .bgra8Unorm)
        // All bright pixels are in the last, partial threadgroup on both axes.
        let buffer = try makeP010Buffer(
            width: 72, height: 68, y: 550 << 6, cb: 512 << 6, cr: 512 << 6
        ) { x, y in (x >= 64 && y >= 64) ? 723 << 6 : 550 << 6 }
        let frame = VideoFrame(pixelBuffer: buffer, presentationTime: 0, isHDR: true, colorTransfer: 16)
        var picture = VideoPictureAdjustments()
        picture.processing.dynamicPeakDetection = true
        for _ in 0..<2 {
            _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: texture, picture: picture)
        }
        let peak = engine.processingStatistics.measuredPeakNits ?? 0
        try expect((850...1200).contains(peak), "HDR peak should include the bright edge tile, got \(peak)")
        print("  [PASS] HDR Histogram Includes Partial Edge Tiles")
    }

    static func testProcessingConfiguration() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(
            VideoProcessingSettings.self, from: Data(#"{"upscaler":"jinc","deband":"high","dither":"unknown"}"#.utf8))
        var expected = VideoProcessingSettings()
        expected.upscaler = .jinc
        expected.deband = .high
        try expect(legacy == expected, "Missing fields and unknown enum values should keep defaults")

        var base = legacy
        base.hdrLUT = "theatre.cube"
        base.hdrTargetPeakNits = 900
        base.blackBars = .crop
        base.userShaders = ["first.metal", "second.metal"]
        let display = DisplayCalibration(
            displayID: "test-display", displayName: "Test Display", sdrLUT: "monitor.cube",
            toneMapping: .vidcore, hdrTargetPeakNits: 0)
        let calibrated = display.applied(to: base)
        try expect(calibrated.sdrLUT == "monitor.cube" && calibrated.hdrLUT == base.hdrLUT
                   && calibrated.toneMapping == .vidcore && calibrated.hdrTargetPeakNits == 0,
                   "Display calibration should overlay explicit values, including automatic peak")
        let reduced = calibrated.reduced(by: 2)
        try expect(reduced.upscaler == .bilinear && !reduced.needsConversion
                   && reduced.sdrLUT == calibrated.sdrLUT && reduced.userShaders == base.userShaders,
                   "Adaptive quality should reduce built-in filters and preserve explicit extensions")

        var profile = VideoProcessingProfile(name: "HDR HFR", settings: calibrated)
        profile.dynamicRange = .hdr
        profile.minimumHeight = 1080
        profile.maximumHeight = 2160
        profile.minimumFrameRate = 59.94
        profile.maximumFrameRate = 60
        let restored = try decoder.decode(VideoProcessingProfile.self, from: JSONEncoder().encode(profile))
        try expect(restored == profile, "Processing profile and overrides should survive a round trip")
        try expect(profile.matches(height: 1080, frameRate: 60000 / 1001, isHDR: true)
                   && profile.matches(height: 2160, frameRate: 60, isHDR: true)
                   && !profile.matches(height: 2161, frameRate: 60, isHDR: true)
                   && !profile.matches(height: 1080, frameRate: 50, isHDR: true)
                   && !profile.matches(height: 1080, frameRate: 60, isHDR: false),
                   "Profile matching should enforce inclusive height, frame rate and dynamic range")
        profile.isEnabled = false
        try expect(!profile.matches(height: 1080, frameRate: 60, isHDR: true), "Disabled profile must be skipped")
        print("  [PASS] Settings Compatibility, Profiles and Display Calibration")
    }

    static func testDisplayRefreshRateMatching() throws {
        let film = 24000.0 / 1001
        try expect(DisplayRefreshRateMatcher.isIntegerMultiple(23.976, of: film)
                   && DisplayRefreshRateMatcher.isIntegerMultiple(119.88, of: film)
                   && DisplayRefreshRateMatcher.isIntegerMultiple(120, of: 24)
                   && !DisplayRefreshRateMatcher.isIntegerMultiple(120, of: film)
                   && !DisplayRefreshRateMatcher.isIntegerMultiple(60, of: film)
                   && !DisplayRefreshRateMatcher.isIntegerMultiple(0, of: film),
                   "Display cadence should distinguish fractional rates and reject unknown or uneven rates")
        print("  [PASS] Display Refresh-Rate Cadence")
    }

    private static let enhancementSize = (width: 640, height: 360)
    private static let enhancementFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    private static func makeEnhancementFrame() throws -> VideoFrame {
        let buffer = try makeNV12Buffer(width: enhancementSize.width, height: enhancementSize.height) { x, y in
            ((x + y) % 4 == 0 ? 128 : 120, 128, 128)
        }
        return makeFrame(buffer)
    }

    static func testVideoToolboxEligibility() async throws {
        guard #available(macOS 26.0, *) else {
            throw UnsupportedCheck("VideoToolbox enhancement requires macOS 26 or later")
        }
        let frame = try makeEnhancementFrame()
        let buffer = frame.pixelBuffer
        let enhancer = VideoEnhancer()
        let disabled = await enhancer.process(frame, request: .init(), generation: 0)
        try expect(disabled.count == 1 && disabled.first?.pixelBuffer === buffer,
                   "A disabled enhancer should return the original buffer")
        let interlaced = VideoFrame(pixelBuffer: buffer, presentationTime: 0, fieldOrder: .topFirst)
        let active = VideoEnhancementRequest(denoise: .medium, upscale: 2, interpolationRate: 60)
        let skipped = await enhancer.process(interlaced, request: active, generation: 1)
        try expect(skipped.count == 1 && skipped.first?.pixelBuffer === buffer,
                   "Interlaced frames should bypass the progressive enhancement stages")
        let stale = await enhancer.process(frame, request: active, generation: 0)
        try expect(stale.isEmpty, "A late frame must not reopen an old queue generation")
        print("  [PASS] VideoToolbox Enhancement Eligibility and Queue Generation")
    }

    static func testVideoToolboxDenoise() async throws {
        let (width, height) = enhancementSize
        guard #available(macOS 26.0, *) else {
            throw UnsupportedCheck("The VideoToolbox temporal denoising test requires macOS 26 or later")
        }
        guard VTTemporalNoiseFilterConfiguration.isSupported else {
            throw UnsupportedCheck("VideoToolbox reports that temporal denoising is unsupported on this Mac")
        }
        guard VTTemporalNoiseFilterConfiguration.supportedSourcePixelFormats.contains(enhancementFormat) else {
            throw UnsupportedCheck("VideoToolbox temporal denoising does not support video-range NV12 on this Mac")
        }
        guard VTTemporalNoiseFilterConfiguration(
            frameWidth: width, frameHeight: height, sourcePixelFormat: enhancementFormat
        ) != nil else {
            throw UnsupportedCheck("VideoToolbox rejected the \(width)×\(height) NV12 temporal denoising configuration")
        }
        let frame = try makeEnhancementFrame()
        let enhancer = VideoEnhancer()
        let output = await enhancer.process(frame, request: VideoEnhancementRequest(denoise: .medium), generation: 0)
        try expect(output.count == 1 && output[0].presentationTime == frame.presentationTime
                   && output[0].pixelBuffer !== frame.pixelBuffer && CVPixelBufferGetWidth(output[0].pixelBuffer) == width,
                   "Supported denoising should produce a new frame of the same size and PTS")
        print("  [PASS] VideoToolbox Temporal Denoising")
    }

    static func testVideoToolboxSuperResolution() async throws {
        let (width, height) = enhancementSize
        guard #available(macOS 26.0, *), VTLowLatencySuperResolutionScalerConfiguration.isSupported,
              let factor = VTLowLatencySuperResolutionScalerConfiguration
                  .supportedScaleFactors(frameWidth: width, frameHeight: height).filter({ $0 > 1 && $0 <= 2 }).max(),
              VTLowLatencySuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: factor)
                  .supportedPixelFormats.contains(enhancementFormat)
        else {
            throw UnsupportedCheck("VideoToolbox super resolution is unavailable for 640×360 NV12 on this Mac")
        }
        let frame = try makeEnhancementFrame()
        let enhancer = VideoEnhancer()
        let output = await enhancer.process(frame, request: VideoEnhancementRequest(upscale: 2), generation: 0)
        try expect(output.count == 1 && output[0].presentationTime == frame.presentationTime
                   && CVPixelBufferGetWidth(output[0].pixelBuffer) == Int((Float(width) * factor).rounded())
                   && CVPixelBufferGetHeight(output[0].pixelBuffer) == Int((Float(height) * factor).rounded()),
                   "Supported super resolution should produce the requested dimensions and preserve PTS")
        print("  [PASS] VideoToolbox Super Resolution")
    }

    static func testVideoToolboxInterpolation() async throws {
        let (width, height) = enhancementSize
        guard #available(macOS 26.0, *), VTLowLatencyFrameInterpolationConfiguration.isSupported,
              let config = VTLowLatencyFrameInterpolationConfiguration(
                  frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 2),
              config.supportedPixelFormats.contains(enhancementFormat)
        else {
            throw UnsupportedCheck("VideoToolbox frame interpolation is unavailable for 640×360 NV12 on this Mac")
        }
        let frame = try makeEnhancementFrame()
        let enhancer = VideoEnhancer()
        let request = VideoEnhancementRequest(interpolationRate: 48)
        _ = await enhancer.process(frame, request: request, generation: 0)
        let next = frame.retimed(by: 1 / 24)
        let output = await enhancer.process(next, request: request, generation: 0)
        try expect(output.map(\.presentationTime) == [1 / 48, 1 / 24],
                   "48 fps interpolation of 24 fps input should insert the midpoint and retain the source")
        let afterSeek = await enhancer.process(next.retimed(by: 1 / 24), request: request, generation: 1)
        try expect(afterSeek.count == 1, "Interpolation must not use a frame from the old queue generation")
        print("  [PASS] VideoToolbox Frame Interpolation")
    }

    // Red changes fastest. The cube swaps red and blue.
    private static let colorSwapCube = """
        TITLE "Swap red and blue"
        LUT_3D_SIZE 2
        DOMAIN_MIN 0 0 0 # inline comment
        DOMAIN_MAX 1 1 1
        0 0 0
        0 0 1
        0 1 0
        0 1 1
        1 0 0
        1 0 1
        1 1 0
        1 1 1
        """

    static func testCubeParsing() throws {
        let source = colorSwapCube
        let cube = try CalibrationLUTLibrary.parse(source)
        try expect(cube.size == 2 && cube.values.count == 24, "Expected all eight RGB triples")
        for invalid in [
            source.replacingOccurrences(of: "DOMAIN_MAX 1 1 1", with: "DOMAIN_MAX 1 garbage 1"),
            source.replacingOccurrences(of: "\n1 1 1", with: "\nNaN 1 1"),
            source.replacingOccurrences(of: "\n1 1 1", with: "\n600000 1 1"),
            source.replacingOccurrences(of: "\n1 1 1", with: "")
        ] {
            do {
                _ = try CalibrationLUTLibrary.parse(invalid)
                throw ProbeError("Invalid LUT fixture was accepted")
            } catch is CalibrationLUTLibrary.ParseError {}
        }
        print("  [PASS] Cube Parsing")
    }

    static func testLUTRendering(device: MTLDevice) throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let lutName = "swap.cube"
        try colorSwapCube.write(to: directory.appendingPathComponent(lutName), atomically: true, encoding: .utf8)
        guard let engine = RenderingEngine(device: device, lutDirectory: directory)
        else { throw ProbeError("Could not create LUT rendering engine") }
        let texture = try makeTargetTexture(device: device, width: 64, height: 64, format: .bgra8Unorm)
        let buffer = try makeNV12Buffer(width: 64, height: 64) { _, _ in (120, 84, 181) }
        let frame = makeFrame(buffer)
        var picture = VideoPictureAdjustments()
        picture.processing.dither = .off
        let baseline = try renderAndReadBGRA8(engine: engine, frame: frame, target: texture, picture: picture)
        picture.processing.hdrLUT = lutName
        let sdrWithHDRLUT = try renderAndReadBGRA8(engine: engine, frame: frame, target: texture, picture: picture)
        try expect(baseline == sdrWithHDRLUT, "The HDR LUT should not affect SDR")

        picture.processing.sdrLUT = lutName
        let pixels = try renderUntil(
            engine: engine, frame: frame, target: texture, picture: picture, description: "SDR LUT load"
        ) { engine.renderMode.contains("LUT \(lutName)") }
        let i = (32 * texture.width + 32) * 4
        try expect(Int(baseline[i + 2]) - Int(baseline[i]) > 100, "LUT fixture should have distinct red and blue")
        try expect(abs(Int(pixels[i]) - Int(baseline[i + 2])) <= 2
                   && abs(Int(pixels[i + 2]) - Int(baseline[i])) <= 2
                   && abs(Int(pixels[i + 1]) - Int(baseline[i + 1])) <= 2,
                   "Red-fastest LUT should swap red and blue while preserving green")
        let hdr = try makePQFrame(level: 723)
        _ = try renderAndReadBGRA8(engine: engine, frame: hdr, target: texture, picture: picture)
        try expect(engine.renderMode.contains("LUT \(lutName)"), "PQ path should select the HDR LUT")
        picture.processing.hdrLUT = nil
        _ = try renderAndReadBGRA8(engine: engine, frame: hdr, target: texture, picture: picture)
        try expect(!engine.renderMode.contains("LUT"), "SDR LUT should not be selected for PQ")
        print("  [PASS] GPU Channel Order and SDR/HDR LUT Selection")
    }

    static func testShaderDirectives() throws {
        let directives = UserShaderLibrary.parse(name: "crlf.metal", source: "//!HOOK\tLUMA\r\n//!SCALE nan\r\n")
        try expect(directives.hook == .luma && directives.scale == 1,
                   "Shader directives should accept CRLF and tabs and ignore non-finite scale")
        print("  [PASS] Shader Directives")
    }

    static func testUserShaderHooks(device: MTLDevice) throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        UserShaderLibrary.installStarterShaders(in: directory)
        let fixtures: [(String, String)] = [
            ("luma.metal", """
                //!HOOK LUMA
                float4 hook(texture2d<float> y, texture2d<float> luma, sampler smp,
                            float2 pos, constant VideoHookContext &ctx) {
                    return y.sample(smp, pos) + 0.1;
                }
                """),
            ("main.metal", """
                //!HOOK MAIN
                //!SCALE 2
                float4 hook(texture2d<float> rgb, sampler smp, float2 pos, constant VideoHookContext &ctx) {
                    return rgb.sample(smp, pos) + float4(0.0, ctx.outputSize.x == 64 ? 0.1 : 0.0, 0.0, 0.0);
                }
                """),
            ("scaled.metal", """
                //!HOOK SCALED
                //!SCALE 4
                float4 hook(texture2d<float> rgb, sampler smp, float2 pos, constant VideoHookContext &ctx) {
                    return rgb.sample(smp, pos) + float4(0.0, 0.0, ctx.inputSize.x == 96 ? 0.1 : 0.0, 0.0);
                }
                """),
            ("invalid.metal", "this is not Metal Shading Language")
        ]
        for (name, source) in fixtures {
            try source.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        guard let engine = RenderingEngine(device: device, shaderDirectory: directory)
        else { throw ProbeError("Could not create shader rendering engine") }
        let compilationFinished = DispatchSemaphore(value: 0)
        engine.setShaderCompilationHandler { _ in compilationFinished.signal() }
        let buffer = try makeNV12Buffer(width: 32, height: 32) { _, _ in (100, 128, 128) }
        let frame = makeFrame(buffer)
        let target = try makeTargetTexture(device: device, width: 96, height: 96, format: .bgra8Unorm)
        var picture = VideoPictureAdjustments()
        picture.processing.dither = .off
        let baseline = try renderAndReadBGRA8(engine: engine, frame: frame, target: target, picture: picture)
        try expect(engine.processingStatistics.chain.isEmpty, "Default scaling should sample the source directly")
        picture.processing.userShaders = [
            "luma.metal", "KrigBilateral.metal", "main.metal", "scaled.metal", "FineSharp.metal", "invalid.metal"
        ]
        _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: target, picture: picture)
        // A paused presenter waits for these callbacks before it submits another draw.
        let deadline = DispatchTime.now() + .seconds(5)
        for _ in picture.processing.userShaders {
            try expect(compilationFinished.wait(timeout: deadline) == .success,
                       "A shader finished compiling without notifying the renderer")
        }
        let pixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: target, picture: picture)
        let stats = engine.processingStatistics
        try expect(stats.chain.contains("luma.metal · KrigBilateral.metal · main.metal · Bilinear ↑")
                   && stats.chain.contains("scaled.metal · FineSharp.metal") && stats.failedShaders == ["invalid.metal"],
                   "Compilation notifications must publish the shaders and errors before redrawing")
        let i = (48 * target.width + 48) * 4
        let delta = (0..<3).map { Int(pixels[i + $0]) - Int(baseline[i + $0]) }
        try expect((26...33).contains(delta[2]) && (49...60).contains(delta[1]) && (49...60).contains(delta[0]),
                   "LUMA, MAIN and SCALED hooks should affect pixels at their respective sizes, got BGR deltas \(delta)")
        print("  [PASS] Bundled and Custom Shader Hooks, Scale Directives and Compile Failures")
    }

    static func testMultiPassNeuralShaders(device: MTLDevice) throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        UserShaderLibrary.installStarterShaders(in: directory)

        let artcnn16Source = try String(
            contentsOf: directory.appendingPathComponent("ArtCNN_C4F16.metal"), encoding: .utf8)
        let artcnn16Info = UserShaderLibrary.parse(name: "ArtCNN_C4F16.metal", source: artcnn16Source)
        try expect(artcnn16Info.hook == .luma && artcnn16Info.scale == 2 && artcnn16Info.passes.count == 6,
                   "ArtCNN_C4F16.metal should parse as a 6-pass folded simdgroup COMPUTE LUMA 2x upscaling shader")

        let artcnn32Source = try String(
            contentsOf: directory.appendingPathComponent("ArtCNN_C4F32.metal"), encoding: .utf8)
        let artcnn32Info = UserShaderLibrary.parse(name: "ArtCNN_C4F32.metal", source: artcnn32Source)
        try expect(artcnn32Info.hook == .luma && artcnn32Info.scale == 2 && artcnn32Info.passes.count == 6,
                   "ArtCNN_C4F32.metal should parse as a 6-pass simdgroup COMPUTE LUMA 2x upscaling shader")

        guard let engine = RenderingEngine(device: device, shaderDirectory: directory)
        else { throw ProbeError("Could not create multi-pass shader rendering engine") }
        let compilationFinished = DispatchSemaphore(value: 0)
        engine.setShaderCompilationHandler { _ in compilationFinished.signal() }

        let buffer = try makeNV12Buffer(width: 32, height: 32) { x, y in
            let edge: UInt8 = (x >= 16) ? 180 : 60
            return (edge, 128, 128)
        }
        let frame = makeFrame(buffer)
        let upscaledTarget = try makeTargetTexture(device: device, width: 64, height: 64, format: .bgra8Unorm)
        let downscaledTarget = try makeTargetTexture(device: device, width: 16, height: 16, format: .bgra8Unorm)

        for shaderName in ["ArtCNN_C4F16.metal", "ArtCNN_C4F32.metal"] {
            var picture = VideoPictureAdjustments()
            picture.processing.dither = .off
            picture.processing.userShaders = [shaderName]

            _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: upscaledTarget, picture: picture)
            let deadline = DispatchTime.now() + .seconds(5)
            try expect(compilationFinished.wait(timeout: deadline) == .success,
                       "\(shaderName) failed to finish compiling")

            let upscaledPixels = try renderAndReadBGRA8(
                engine: engine, frame: frame, target: upscaledTarget, picture: picture)
            let upStats = engine.processingStatistics
            try expect(upStats.failedShaders.isEmpty && upStats.chain.contains(shaderName),
                       "\(shaderName) should compile cleanly and run when upscaling, got chain='\(upStats.chain)' failed=\(upStats.failedShaders)")

            let leftIdx = (32 * 64 + 8) * 4
            let rightIdx = (32 * 64 + 56) * 4
            try expect(upscaledPixels[rightIdx] > upscaledPixels[leftIdx] + 80,
                       "\(shaderName) should preserve step-edge contrast")

            _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: downscaledTarget, picture: picture)
            let downStats = engine.processingStatistics
            try expect(!downStats.chain.contains(shaderName),
                       "\(shaderName) should be skipped by //!WHEN UPSCALING when downscaling")
        }

        let computeSource = """
            //!HOOK LUMA
            //!WHEN OUTPUT.w HOOKED.w / 1.5 >
            //!PASS doubleTile
            //!WIDTH HOOKED.w 2 *
            //!HEIGHT HOOKED.h 2 *
            //!COMPUTE 16 16 8 8
            kernel void doubleTile(
                texture2d<float> HOOKED [[texture(0)]],
                texture2d<float, access::write> OUTPUT [[texture(1)]],
                texture2d<float> LUMA [[texture(2)]],
                constant VideoHookContext &ctx [[buffer(0)]],
                uint2 tid [[thread_position_in_threadgroup]],
                uint2 tgid [[threadgroup_position_in_grid]]
            ) {
                threadgroup float tile[8][8];
                uint2 inCoord = tgid * 8 + tid;
                float val = (inCoord.x < HOOKED.get_width() && inCoord.y < HOOKED.get_height())
                    ? HOOKED.read(inCoord).r : 0.0;
                tile[tid.y][tid.x] = val;
                threadgroup_barrier(mem_flags::mem_threadgroup);
                float outVal = tile[tid.y][tid.x];
                uint2 base = inCoord * 2;
                for (uint dy = 0; dy < 2; dy++) {
                    for (uint dx = 0; dx < 2; dx++) {
                        uint2 p = base + uint2(dx, dy);
                        if (p.x < OUTPUT.get_width() && p.y < OUTPUT.get_height()) {
                            OUTPUT.write(float4(outVal, 0.0, 0.0, 1.0), p);
                        }
                    }
                }
            }
            """
        try computeSource.write(
            to: directory.appendingPathComponent("ComputeTile.metal"), atomically: true, encoding: .utf8)
        var computePic = VideoPictureAdjustments()
        computePic.processing.dither = .off
        computePic.processing.userShaders = ["ComputeTile.metal"]
        _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: upscaledTarget, picture: computePic)
        try expect(compilationFinished.wait(timeout: .now() + .seconds(5)) == .success,
                   "ComputeTile.metal failed to finish compiling")
        let computePixels = try renderAndReadBGRA8(
            engine: engine, frame: frame, target: upscaledTarget, picture: computePic)
        let computeStats = engine.processingStatistics
        try expect(computeStats.failedShaders.isEmpty && computeStats.chain.contains("ComputeTile.metal"),
                   "ComputeTile.metal should compile and run via //!COMPUTE, got chain='\(computeStats.chain)' failed=\(computeStats.failedShaders)")
        let leftIdx = (32 * 64 + 8) * 4
        let rightIdx = (32 * 64 + 56) * 4
        try expect(computePixels[rightIdx] > computePixels[leftIdx] + 80,
                   "ComputeTile.metal should preserve step-edge contrast via threadgroup shared memory")
        _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: downscaledTarget, picture: computePic)
        try expect(!engine.processingStatistics.chain.contains("ComputeTile.metal"),
                   "ComputeTile.metal should be skipped by RPN //!WHEN when downscaling")

        // A final pass that never runs leaves nothing to show, so the picture must stay as it was.
        let unwrittenSource = """
            //!HOOK LUMA
            //!PASS never
            //!WHEN OUTPUT.w 0 <
            //!COMPUTE 8 8 8 8
            kernel void never(
                texture2d<float> HOOKED [[texture(0)]],
                texture2d<float, access::write> OUTPUT [[texture(1)]],
                texture2d<float> LUMA [[texture(2)]],
                constant VideoHookContext &ctx [[buffer(0)]],
                uint2 tid [[thread_position_in_grid]]
            ) {
                if (tid.x < OUTPUT.get_width() && tid.y < OUTPUT.get_height()) {
                    OUTPUT.write(float4(1.0), tid);
                }
            }
            """
        try unwrittenSource.write(
            to: directory.appendingPathComponent("Unwritten.metal"), atomically: true, encoding: .utf8)
        var plainPic = VideoPictureAdjustments()
        plainPic.processing.dither = .off
        let plainPixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: upscaledTarget, picture: plainPic)
        plainPic.processing.userShaders = ["Unwritten.metal"]
        _ = try renderAndReadBGRA8(engine: engine, frame: frame, target: upscaledTarget, picture: plainPic)
        try expect(compilationFinished.wait(timeout: .now() + .seconds(5)) == .success,
                   "Unwritten.metal failed to finish compiling")
        let unwrittenPixels = try renderAndReadBGRA8(
            engine: engine, frame: frame, target: upscaledTarget, picture: plainPic)
        let unwrittenStats = engine.processingStatistics
        try expect(unwrittenStats.failedShaders.isEmpty && !unwrittenStats.chain.contains("Unwritten.metal"),
                   "A shader that wrote nothing should not count as applied, got chain='\(unwrittenStats.chain)' failed=\(unwrittenStats.failedShaders)")
        try expect(zip(plainPixels, unwrittenPixels).allSatisfy { abs(Int($0) - Int($1)) <= 1 },
                   "A shader that wrote nothing should leave the picture unchanged")

        let models = NeuralModelLibrary.availableModels()
        try expect(models.contains(where: { $0.name == "ArtCNN/ArtCNN_C4F32.mlmodelc" }),
                   "ArtCNN/ArtCNN_C4F32.mlmodelc should be discovered in bundled resources")
        var neuralPic = VideoPictureAdjustments()
        neuralPic.processing.dither = .off
        neuralPic.processing.neuralModel = "ArtCNN/ArtCNN_C4F32.mlmodelc"
        let neuralPixels = try renderUntil(
            engine: engine, frame: frame, target: upscaledTarget, picture: neuralPic,
            description: "ArtCNN_C4F32 CoreML model did not finish loading"
        ) {
            engine.processingStatistics.chain.contains("ArtCNN_C4F32")
        }
        try expect(neuralPixels[rightIdx] > neuralPixels[leftIdx] + 80,
                   "ArtCNN_C4F32 CoreML model should preserve step-edge contrast (left=\(neuralPixels[leftIdx]), right=\(neuralPixels[rightIdx]))")
        print("  [PASS] Multi-Pass Neural Shaders (ArtCNN), RPN Expressions, COMPUTE & CoreML/ANE")
    }

    // MARK: - Helpers

    static func renderUntil(
        engine: RenderingEngine, frame: VideoFrame, target: MTLTexture, picture: VideoPictureAdjustments,
        description: String, ready: () -> Bool
    ) throws -> [UInt8] {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            let pixels = try renderAndReadBGRA8(engine: engine, frame: frame, target: target, picture: picture)
            if ready() { return pixels }
            Thread.sleep(forTimeInterval: 0.02)
        } while ProcessInfo.processInfo.systemUptime < deadline
        let stats = engine.processingStatistics
        throw ProbeError("Timed out waiting for \(description); chain: \(stats.chain), failed: \(stats.failedShaders)")
    }

    static func makeFixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "VidCoreProcessingProbe-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    static func makePQFrame(level: UInt16) throws -> VideoFrame {
        let buffer = try makeP010Buffer(width: 64, height: 64, y: level << 6, cb: 512 << 6, cr: 512 << 6)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        return VideoFrame(pixelBuffer: buffer, presentationTime: 0, isHDR: true, colorTransfer: 16)
    }

    struct ProbeError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    struct UnsupportedCheck: Error {
        let reason: String

        init(_ reason: String) { self.reason = reason }
    }

    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw ProbeError(message) }
    }

    static func makeFrame(_ buffer: CVPixelBuffer) -> VideoFrame {
        VideoFrame(pixelBuffer: buffer, presentationTime: 0)
    }

    static func makeNV12Buffer(
        width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
        guard status == kCVReturnSuccess, let pb else {
            throw ProbeError("CVPixelBufferCreate NV12 failed: \(status)")
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for y in 0..<height {
            for x in 0..<width {
                let (yv, cb, cr) = pixel(x, y)
                yBase[y * yStride + x] = yv
                if (x & 1) == 0 && (y & 1) == 0 {
                    let row = (y / 2) * uvStride + x
                    uvBase[row] = cb
                    uvBase[row + 1] = cr
                }
            }
        }
        return pb
    }

    static func makeP010Buffer(
        width: Int, height: Int, y yVal: UInt16, cb: UInt16, cr: UInt16,
        fullRange: Bool = false,
        luma: ((Int, Int) -> UInt16)? = nil
    ) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            attrs as CFDictionary, &pb)
        guard status == kCVReturnSuccess, let pb else {
            throw ProbeError("CVPixelBufferCreate P010 failed: \(status)")
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
        let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt16.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
        for y in 0..<height {
            for x in 0..<width {
                yBase[y * yStride + x] = luma?(x, y) ?? yVal
            }
        }
        for y in 0..<(height / 2) {
            for x in 0..<(width / 2) {
                uvBase[y * uvStride + x * 2] = cb
                uvBase[y * uvStride + x * 2 + 1] = cr
            }
        }
        return pb
    }

    static func makeTargetTexture(
        device: MTLDevice, width: Int, height: Int, format: MTLPixelFormat
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw ProbeError("Failed to create target texture")
        }
        return tex
    }

    static func renderAndReadBGRA8(
        engine: RenderingEngine, frame: VideoFrame, target: MTLTexture, picture: VideoPictureAdjustments,
        blending next: (frame: VideoFrame, weight: Float)? = nil, hints: VideoColorHints = VideoColorHints(),
        outputMode: OutputMode? = nil
    ) throws -> [UInt8] {
        var renderTarget = RenderTarget(
            texture: target, displayPeakNits: 100,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            pointScale: 1, fillsViewport: true, frameBudget: 1.0 / 60.0)
        renderTarget.outputMode = outputMode
        let geometry = VideoDisplayGeometry()
        guard let cmd = engine.render(
            frame, to: renderTarget, geometry: geometry, hints: hints, picture: picture, blending: next)
        else {
            throw ProbeError("RenderingEngine.render returned nil")
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        if let err = cmd.error { throw err }
        var bytes = [UInt8](repeating: 0, count: target.width * target.height * 4)
        target.getBytes(
            &bytes, bytesPerRow: target.width * 4,
            from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0)
        return bytes
    }

    static func luma8(_ bgra: [UInt8], width: Int, x: Int, y: Int) -> Int {
        let i = (y * width + x) * 4
        return Int(bgra[i + 1]) // Green channel (neutral gray)
    }

    static func red8(_ bgra: [UInt8], width: Int, x: Int, y: Int) -> Int {
        let i = (y * width + x) * 4
        return Int(bgra[i + 2])
    }

    static func channelStats(_ bgra: [UInt8]) -> (mean: Double, stddev: Double) {
        let n = bgra.count / 4
        var sum = 0.0
        for i in 0..<n { sum += Double(bgra[i * 4 + 1]) }
        let mean = sum / Double(n)
        var varSum = 0.0
        for i in 0..<n {
            let d = Double(bgra[i * 4 + 1]) - mean
            varSum += d * d
        }
        return (mean, sqrt(varSum / Double(n)))
    }
}
