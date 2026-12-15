import CoreVideo
import CryptoKit
import Metal
import XCTest
@testable import VidCoreEngine

@MainActor
final class PlanarFormatTests: XCTestCase {
    override func setUp() async throws {
        // Playback uses CPU grain until the shared kernel is ready; make it deterministic here.
        FFmpegDecoder.prepareSoftwareDecoding(waiting: true)
    }

    // Lossless FFV1 tracks in layout, depth, then range order; each plane has a distinct
    // pattern with all low bits set, including the 12-bit tracks.
    func testNativeYUVLayouts() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "planar-yuv", withExtension: "mkv"))
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let engine = try XCTUnwrap(RenderingEngine(device: device))
        let target = try ProcessingChecks.makeTargetTexture(
            device: device, width: 98, height: 66, format: .bgra8Unorm)
        var picture = VideoPictureAdjustments()
        picture.processing.dither = .off
        for index in 0..<18 {
            let depth = [8, 10, 12][index / 2 % 3]
            let full = index % 2 == 1
            let chromaWidth = index < 12 ? 49 : 98
            let chromaHeight = index < 6 ? 33 : 66
            let label = "track \(index), \(depth)-bit, full \(full)"
            let decoder = try MediaDecoder(url: url, videoStreamIndex: index, nativePlanarPlayback: true)
            defer { decoder.close() }
            let decoded = try await decoder.seek(to: 0)
            let frame = try XCTUnwrap(decoded, label)
            let pixels = frame.pixelBuffer
            let type = CVPixelBufferGetPixelFormatType(pixels)
            let format = try XCTUnwrap(PlaneFormat(type), label)
            XCTAssertTrue(CVBufferHasAttachment(pixels, "VidCoreSoftwareLease" as CFString), label)
            XCTAssertNotNil(CVPixelBufferGetIOSurface(pixels), label)
            XCTAssertEqual(format.bitDepth, depth, label)
            XCTAssertEqual(format.isFullRange ?? false, full, label)
            XCTAssertEqual(VideoDisplaySample.requiresMetal(pixels), index >= 2, label)
            let planes = try XCTUnwrap(engine.makeTextures(pixels, format: format), label)
            XCTAssertEqual(planes.count, 3, label)
            guard planes.count == 3 else { continue }
            for (i, plane) in planes.enumerated() {
                let texture = try XCTUnwrap(CVMetalTextureGetTexture(plane), label)
                XCTAssertEqual(texture.width, i == 0 ? 98 : chromaWidth, label)
                XCTAssertEqual(texture.height, i == 0 ? 66 : chromaHeight, label)
                XCTAssertEqual(texture.pixelFormat, depth == 8 ? .r8Unorm : .r16Unorm, label)
            }
            try checkCodes(pixels, depth: depth, label: label)
            let direct = try ProcessingChecks.renderAndReadBGRA8(
                engine: engine, frame: frame, target: target, picture: picture)
            XCTAssertTrue(engine.renderMode.contains(RenderingEngine.fourCC(type)), label)
            XCTAssertEqual(engine.renderMode.contains(" Full"), full, label)
            guard index >= 2 else { continue }
            let standard = frame.withStandardPlanes
            XCTAssertEqual(CVPixelBufferGetPlaneCount(standard.pixelBuffer), 2, label)
            XCTAssertEqual(CVPixelBufferGetWidthOfPlane(standard.pixelBuffer, 1), chromaWidth, label)
            XCTAssertEqual(CVPixelBufferGetHeightOfPlane(standard.pixelBuffer, 1), chromaHeight, label)
            let converted = try ProcessingChecks.renderAndReadBGRA8(
                engine: engine, frame: standard, target: target, picture: picture)
            let delta = zip(direct, converted).map { abs(Int($0) - Int($1)) }.max()
            XCTAssertLessThanOrEqual(try XCTUnwrap(delta), 1, label)
            if depth == 10 || (depth == 12 && index >= 6 && !full) {
                var filtered = picture
                filtered.processing.chromaUpscaler = .guided
                filtered.processing.deblock = .high
                let nativeFiltered = try ProcessingChecks.renderAndReadBGRA8(
                    engine: engine, frame: frame, target: target, picture: filtered)
                let standardFiltered = try ProcessingChecks.renderAndReadBGRA8(
                    engine: engine, frame: standard, target: target, picture: filtered)
                let difference = zip(nativeFiltered, standardFiltered).map { abs(Int($0) - Int($1)) }.max()
                XCTAssertLessThanOrEqual(try XCTUnwrap(difference), 1, label)
            }
        }
    }

    // SHA-256 of the first raw planar picture from CPU libdav1d (with grain), visible Y, U, V rows concatenated.
    func testAV1GrainAtNativeSamplingAndDepth() async throws {
        let cases = [
            ("420-12", "de0d12d86f7bd71d6ea8fd8f7c81031ba2b2702f6f991cb6cf71e374a2d6574c"),
            ("422-10", "b71a98cefc0b6dd447e77074b7f058db0a36f3dea58c9f676d975c616a830e5c"),
            ("444-10", "8d8bcbb0f12ecbfba0911010354089d3a25e2e5f7800e3b7415f5d70d75aef9d")
        ]
        for (name, expected) in cases {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(
                forResource: "av1-grain-\(name)", withExtension: "mkv"))
            var hardware = HardwareCodecs()
            hardware.decodeAV1 = false
            let decoder = try MediaDecoder(
                url: url, videoStreamIndex: -1, hardware: hardware, nativePlanarPlayback: true)
            defer { decoder.close() }
            let decoded = try await decoder.seek(to: 0)
            let pixels = try XCTUnwrap(decoded?.pixelBuffer)
            XCTAssertTrue(CVBufferHasAttachment(pixels, "VidCoreMetalAV1Grain" as CFString), name)
            guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            var digest = SHA256()
            for i in 0..<CVPixelBufferGetPlaneCount(pixels) {
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, i))
                let bytes = 2 * CVPixelBufferGetWidthOfPlane(pixels, i)
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, i)
                guard stride >= bytes else { return XCTFail("Short row for \(name)") }
                for y in 0..<CVPixelBufferGetHeightOfPlane(pixels, i) {
                    digest.update(bufferPointer: UnsafeRawBufferPointer(start: base + y * stride, count: bytes))
                }
            }
            XCTAssertEqual(digest.finalize().map { String(format: "%02x", $0) }.joined(), expected, name)
        }
    }

    private func checkCodes(_ pixels: CVPixelBuffer, depth: Int, label: String) throws {
        guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let step = 1 << (depth - 8)
        for (i, baseCode) in [90, 100, 150].enumerated() {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, i))
            for y in 0..<CVPixelBufferGetHeightOfPlane(pixels, i) {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRowOfPlane(pixels, i))
                for x in 0..<CVPixelBufferGetWidthOfPlane(pixels, i) {
                    let expected = (baseCode + (x % 4) * 4 + y % 3) * step + step - 1
                    let actual = depth == 8 ? Int(row.load(fromByteOffset: x, as: UInt8.self))
                        : Int(row.load(fromByteOffset: x * 2, as: UInt16.self))
                    if actual != expected {
                        XCTFail("\(label) plane \(i) at (\(x), \(y)) expected \(expected), got \(actual)")
                        return
                    }
                }
            }
        }
    }
}
