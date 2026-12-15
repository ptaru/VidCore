import CoreVideo
import Metal
import XCTest
@testable import VidCoreEngine

/// Dolby Vision reconstruction in 10-bit P010 code values after reshaping and FEL composition,
/// before colour conversion or display mapping. Expected values come from a scalar model of
/// the published NLQ definition (matching `Scripts/Rendering/check-fel-reference.py`), not the
/// shaders; flat frames mean upsampling filters cannot alter a sample:
///
///     prediction16 = 65536 * (c0 + c1 x + c2 x^2),   x = BL code / 1024
///     residual     = ((EL - offset) - 0.5 sign) * slope + threshold * sign, clamped to ±maximum
///     output10     = ((prediction16 + floor(residual * 65536) + 8) >> 4 + 2) >> 2
final class DolbyVisionReferenceTests: XCTestCase {
    /// NLQ parameters per component: offset (EL code), slope (per EL code), threshold, maximum.
    private struct NLQ { var offset: Float = 512, slope: Float = 1.0 / 1024, threshold: Float = 0, maximum: Float = 0.5 }

    private func referenceFEL(base: Int, enhancement: Int, nlq: NLQ, applyResidual: Bool = true,
                              prediction: Int? = nil) -> Int {
        let prediction = prediction ?? base * 64  // identity reshaping: 65536 * base / 1024
        let delta = Float(enhancement) - nlq.offset
        let sign: Float = delta > 0 ? 1 : (delta < 0 ? -1 : 0)
        let residual = min(max((delta - 0.5 * sign) * nlq.slope + nlq.threshold * sign, -nlq.maximum), nlq.maximum)
        let residual16 = applyResidual ? Int((residual * 65536).rounded(.down)) : 0
        let twelveBit = min(max((prediction + residual16 + 8) >> 4, 0), 4095)
        return min(max((twelveBit + 2) >> 2, 0), 1023)
    }

    private func p010(width: Int, height: Int, luma: Int, cb: Int, cr: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs as CFDictionary, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, plane))
            let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(pixels, plane) {
                let row = (base + y * rowBytes).assumingMemoryBound(to: UInt16.self)
                for x in 0..<CVPixelBufferGetWidthOfPlane(pixels, plane) * (plane == 0 ? 1 : 2) {
                    let value = plane == 0 ? luma : (x % 2 == 0 ? cb : cr)
                    row[x] = UInt16(value << 6)
                }
            }
        }
        return pixels
    }

    private func codes(_ pixels: CVPixelBuffer) throws -> (y: Double, cb: Double, cr: Double, spread: Int) {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        var sums = [0.0, 0.0, 0.0], counts = [0.0, 0.0, 0.0]
        var extremes = [(Int.max, Int.min), (Int.max, Int.min), (Int.max, Int.min)]
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, plane))
            let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(pixels, plane) {
                let row = (base + y * rowBytes).assumingMemoryBound(to: UInt16.self)
                for x in 0..<CVPixelBufferGetWidthOfPlane(pixels, plane) * (plane == 0 ? 1 : 2) {
                    let component = plane == 0 ? 0 : 1 + x % 2
                    let value = Int(row[x] >> 6)
                    sums[component] += Double(value); counts[component] += 1
                    extremes[component] = (min(extremes[component].0, value), max(extremes[component].1, value))
                }
            }
        }
        let spread = extremes.map { $0.1 - $0.0 }.max() ?? 0
        return (sums[0] / counts[0], sums[1] / counts[1], sums[2] / counts[2], spread)
    }

    private func identityComponent() -> DoViReshapeComponent {
        var component = DoViReshapeComponent()
        component.coeffs.0 = SIMD4(0, 1, 0, 0)  // one polynomial piece, (c0, c1, c2, 0): x -> x
        component.pivots.0 = 0
        component.pivots.1 = 1
        component.numPivots = 2
        return component
    }

    private func reshaping(_ components: [DoViReshapeComponent]) -> Data {
        var data = Data()
        for component in components { withUnsafeBytes(of: component) { data.append(contentsOf: $0) } }
        return data
    }

    private func identityReshaping() -> Data { reshaping(Array(repeating: identityComponent(), count: 3)) }

    /// Two polynomial pieces over pivots 0.1, 0.5, 0.9, deliberately discontinuous at 0.5.
    private static let lumaPieces: [(pivot: Double, c: (Double, Double, Double))] = [
        (0.1, (0.02, 0.9, 0.1)), (0.5, (0.05, 0.8, 0.12)),
    ]
    private static let lumaEnd = 0.9

    /// Published polynomial reshaping: clamp x to the pivot range, pick the piece with the largest
    /// lower pivot <= x, and evaluate c0 + c1 x + c2 x^2.
    private func referencePrediction(base: Int) -> Int {
        let x = min(max(Double(base) / 1024, Self.lumaPieces[0].pivot), Self.lumaEnd)
        let piece = Self.lumaPieces.last { $0.pivot <= x }!
        let value = piece.c.0 + piece.c.1 * x + piece.c.2 * x * x
        return Int((65536 * value).rounded(.down))
    }

    private func parameters(_ components: [NLQ]) -> Data {
        var parameters = DoViFELParameters()
        let vectors = components.map { SIMD4($0.offset, $0.slope, $0.threshold, $0.maximum) }
        parameters.nlq = (vectors[0], vectors[1], vectors[2])
        return withUnsafeBytes(of: parameters) { Data($0) }
    }

    /// Polynomial reshaping of the base layer with a neutral enhancement layer (residual zero):
    /// a code below the first pivot clamps, and each piece uses its own coefficients.
    func testPolynomialReshapingSelectsAndEvaluatesEachPiece() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let source = ExportSource(
            width: 64, height: 64, frameRate: 24, duration: 1,
            colorPrimaries: 9, colorTransfer: 16, colorSpace: 9, bitDepth: 10,
            doviProfile: 7, doviCompatibilityID: 6, videoStreamIndex: 0, videoCodecName: "hevc")
        var settings = ExportSettings()
        settings.dynamicRange = .dolbyVision
        let geometry = VideoDisplayGeometry(sourceAspect: 1)
        let renderer = try ExportFrameRenderer(plan: ExportVideoPlan(settings: settings, source: source, geometry: geometry),
            picture: settings.picture, geometry: geometry, hints: VideoColorHints())

        var luma = DoViReshapeComponent()
        luma.coeffs.0 = SIMD4(Float(Self.lumaPieces[0].c.0), Float(Self.lumaPieces[0].c.1), Float(Self.lumaPieces[0].c.2), 0)
        luma.coeffs.1 = SIMD4(Float(Self.lumaPieces[1].c.0), Float(Self.lumaPieces[1].c.1), Float(Self.lumaPieces[1].c.2), 0)
        luma.pivots.0 = Float(Self.lumaPieces[0].pivot)
        luma.pivots.1 = Float(Self.lumaPieces[1].pivot)
        luma.pivots.2 = Float(Self.lumaEnd)
        luma.numPivots = 3
        let nlq = NLQ()
        // Worked by hand: 51 clamps to x = 0.1 (piece 0) -> 0.111 -> 114; 256 is x = 0.25
        // (piece 0) -> 0.25125 -> 257; 768 is x = 0.75 (piece 1) -> 0.7175 -> 735.
        for (base, worked) in [(51, 114), (256, 257), (768, 735)] {
            let expected = referenceFEL(base: base, enhancement: 512, nlq: nlq, prediction: referencePrediction(base: base))
            XCTAssertEqual(expected, worked, "reference model at code \(base)")
            let frame = VideoFrame(
                pixelBuffer: try p010(width: 64, height: 64, luma: base, cb: 512, cr: 512),
                presentationTime: 0, isHDR: true, colorTransfer: 16, doviProfile: 7, dolbyVisionFEL: true,
                enhancement: DolbyVisionEnhancement(
                    pixels: try p010(width: 32, height: 32, luma: 512, cb: 512, cr: 512),
                    reshapeComponents: reshaping([luma, identityComponent(), identityComponent()]),
                    parameters: parameters([nlq, nlq, nlq]), rpu: Data([0x19])))
            let (reconstructed, commandBuffer) = try renderer.reconstruct(frame)
            commandBuffer?.commit()
            commandBuffer?.waitUntilCompleted()
            let output = try codes(reconstructed.pixelBuffer)
            XCTAssertEqual(output.y, Double(expected), accuracy: 1, "reshaped luma at code \(base)")
            XCTAssertEqual(output.cb, 512, accuracy: 1, "identity Cb at code \(base)")
            XCTAssertLessThanOrEqual(output.spread, 1)
        }
    }

    @MainActor
    func testNativeScrubPreparesTheFELSignalAndMatchingRPU() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let target = VideoPresentationTarget(metal: MetalVideoPresenter())
        target.isSystemScrub = true
        let rpu = Data([0x19, 1])
        let frame = VideoFrame(
            pixelBuffer: try p010(width: 64, height: 64, luma: 400, cb: 512, cr: 512),
            presentationTime: 1, isHDR: true, colorTransfer: 16, doviProfile: 7, dolbyVisionFEL: true,
            enhancement: DolbyVisionEnhancement(
                pixels: try p010(width: 32, height: 32, luma: 612, cb: 512, cr: 512),
                reshapeComponents: identityReshaping(), parameters: parameters([NLQ(), NLQ(), NLQ()]), rpu: rpu))
        let sample = target.nativeSample(frame, immediately: true,
            orientation: VideoPixelOrientation(inverse: SIMD4(1, 0, 0, 1)), pip: nil)
        let result = await sample.preparation?.value
        let output = try XCTUnwrap(result)
        XCTAssertTrue(output.reconstructedSignal)
        XCTAssertEqual(output.nativeRPU, rpu)
        XCTAssertEqual(try codes(output.pixelBuffer).y, 500, accuracy: 1)
    }

    /// A Profile 7 FEL whose enhancement layer raises luma and moves chroma components in opposite
    /// directions: dropping the EL, wrong component or wrong sign fails.
    func testFELResidualReconstructsKnownLumaAndChroma() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let source = ExportSource(
            width: 64, height: 64, frameRate: 24, duration: 1,
            colorPrimaries: 9, colorTransfer: 16, colorSpace: 9, bitDepth: 10,
            doviProfile: 7, doviCompatibilityID: 6, videoStreamIndex: 0, videoCodecName: "hevc")
        var settings = ExportSettings()
        settings.dynamicRange = .dolbyVision
        let geometry = VideoDisplayGeometry(sourceAspect: 1)
        let renderer = try ExportFrameRenderer(plan: ExportVideoPlan(settings: settings, source: source, geometry: geometry),
            picture: settings.picture, geometry: geometry, hints: VideoColorHints())

        let base = (y: 400, cb: 512, cr: 512)
        let enhancement = (y: 612, cb: 462, cr: 562)
        let nlq = NLQ()
        let expected = (y: referenceFEL(base: base.y, enhancement: enhancement.y, nlq: nlq),
                        cb: referenceFEL(base: base.cb, enhancement: enhancement.cb, nlq: nlq),
                        cr: referenceFEL(base: base.cr, enhancement: enhancement.cr, nlq: nlq))
        // Worked by hand from the formula above: the residual moves Y by +100, Cb by -49 and Cr by +50.
        XCTAssertEqual([expected.y, expected.cb, expected.cr], [500, 463, 562])
        XCTAssertEqual(referenceFEL(base: base.y, enhancement: enhancement.y, nlq: nlq, applyResidual: false), 400)

        let frame = VideoFrame(
            pixelBuffer: try p010(width: 64, height: 64, luma: base.y, cb: base.cb, cr: base.cr),
            presentationTime: 0, isHDR: true, colorTransfer: 16, doviProfile: 7, dolbyVisionFEL: true,
            enhancement: DolbyVisionEnhancement(
                pixels: try p010(width: 32, height: 32, luma: enhancement.y, cb: enhancement.cb, cr: enhancement.cr),
                reshapeComponents: identityReshaping(), parameters: parameters([nlq, nlq, nlq]), rpu: Data([0x19])))

        let (reconstructed, commandBuffer) = try renderer.reconstruct(frame)
        XCTAssertTrue(reconstructed.reconstructedSignal)
        commandBuffer?.commit()
        commandBuffer?.waitUntilCompleted()
        let output = try codes(reconstructed.pixelBuffer)
        // Up to one code: the shader composes in floating point rather than 16-bit integers.
        XCTAssertEqual(output.y, Double(expected.y), accuracy: 1, "luma residual")
        XCTAssertEqual(output.cb, Double(expected.cb), accuracy: 1, "Cb residual")
        XCTAssertEqual(output.cr, Double(expected.cr), accuracy: 1, "Cr residual")
        XCTAssertLessThanOrEqual(output.spread, 1, "a flat picture stays flat")
    }
}

/// The direct-path RPU parser's cache semantics: what survives a flush and a malformed RPU.
final class DolbyVisionRPUParserTests: XCTestCase {
    /// A Profile 8.1 RPU with a full mapping and colour metadata, to seed the caches.
    private let seed = SynthesizeProfile81RPUFromHDR10Plus(0, 3079, 1000)!

    /// Builds an RPU with the synthesised header, mapping 0 reused, and optional `displayMetadata`
    /// (affected/current/scene IDs then colour bytes).
    private func reusingRPU(displayMetadata colour: [UInt8]? = nil) -> Data {
        var bits: [Bool] = []
        func write(_ value: UInt64, _ count: Int) {
            for i in stride(from: count - 1, through: 0, by: -1) { bits.append((value >> UInt64(i)) & 1 == 1) }
        }
        func writeUE(_ value: UInt64) {
            let code = value + 1
            let length = 64 - code.leadingZeroBitCount
            write(0, length - 1)
            write(code, length)
        }
        write(0x19, 8)
        write(2, 6); write(18, 11); write(1, 4); write(0, 4); write(1, 1); write(0, 1); write(0, 2)
        writeUE(14); write(1, 2); write(0, 1); writeUE(2); writeUE(2); writeUE(4)
        write(0, 1); write(0, 3); write(0, 1); write(1, 1) // no residual
        write(colour == nil ? 0 : 1, 1) // vdr_dm_metadata_present_flag
        write(1, 1) // use_prev_vdr_rpu_flag
        writeUE(0)  // vdr_rpu_id
        if let colour {
            writeUE(0); writeUE(0); writeUE(0)
            for byte in colour { write(UInt64(byte), 8) }
        }
        while bits.count % 8 != 0 { bits.append(false) }
        var bytes = stride(from: 0, to: bits.count, by: 8).map { start in
            bits[start..<start + 8].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
        }
        var crc: UInt32 = 0xffff_ffff
        for byte in bytes.dropFirst() {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = (crc << 1) ^ ((crc & 0x8000_0000) != 0 ? 0x04c1_1db7 : 0) }
        }
        bytes += [UInt8(crc >> 24), UInt8(crc >> 16 & 0xff), UInt8(crc >> 8 & 0xff), UInt8(crc & 0xff), 0x80]
        var escaped: [UInt8] = []
        for byte in bytes {
            if escaped.count >= 2, escaped[escaped.count - 2] == 0, escaped[escaped.count - 1] == 0, byte <= 3 {
                escaped.append(3)
            }
            escaped.append(byte)
        }
        return Data(escaped)
    }

    func testReusedMappingResolvesAgainstEarlierRPU() {
        let parser = DolbyVisionRPUParser()
        XCTAssertNil(parser.metadata(fromRPU: reusingRPU()), "nothing to reuse yet")
        XCTAssertNotNil(parser.metadata(fromRPU: seed))
        XCTAssertNotNil(parser.metadata(fromRPU: reusingRPU()))
    }

    /// After a seek the decoder resets the parser: an RPU reusing a mapping must not resolve
    /// against one from before the discontinuity.
    func testResetForgetsMappingsAndColour() {
        let parser = DolbyVisionRPUParser()
        XCTAssertNotNil(parser.metadata(fromRPU: seed))
        parser.reset()
        XCTAssertNil(parser.metadata(fromRPU: reusingRPU()))
        XCTAssertNotNil(parser.metadata(fromRPU: seed), "a full RPU after the reset resolves again")
        XCTAssertNotNil(parser.metadata(fromRPU: reusingRPU()))
    }

    /// An RPU with truncated colour metadata fails without replacing the cached colour.
    func testMalformedRPULeavesCachedStateUnchanged() throws {
        let parser = DolbyVisionRPUParser()
        XCTAssertNotNil(parser.metadata(fromRPU: seed))
        let before = try XCTUnwrap(parser.metadata(fromRPU: reusingRPU()))
        XCTAssertNil(parser.metadata(fromRPU: reusingRPU(displayMetadata: [0x5a, 0x5a, 0x5a, 0x5a])))
        XCTAssertEqual(parser.metadata(fromRPU: reusingRPU()), before)
    }
}
