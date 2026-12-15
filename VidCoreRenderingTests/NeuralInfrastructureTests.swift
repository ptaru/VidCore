@preconcurrency import CoreML
import CoreVideo
import Foundation
@preconcurrency import Metal
import XCTest
@testable import VidCoreEngine

final class NeuralInfrastructureTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreNeuralTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testCompilationCacheKeyChangesAndPrunesObsoleteEntries() throws {
        let dir = try makeTempDir()
        let cacheDir = dir.appendingPathComponent("Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let modelFile = dir.appendingPathComponent("test.mlmodel")
        try Data("v1".utf8).write(to: modelFile)
        let key1 = NeuralModelCompilationCache.key(for: modelFile)

        try Data("version-two-longer".utf8).write(to: modelFile)
        let key2 = NeuralModelCompilationCache.key(for: modelFile)
        XCTAssertNotEqual(key1, key2)

        let activeEntry = cacheDir.appendingPathComponent("\(key2).mlmodelc", isDirectory: true)
        let obsoleteEntry = cacheDir.appendingPathComponent("\(key1).mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: activeEntry, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: obsoleteEntry, withIntermediateDirectories: true)

        NeuralModelCompilationCache.prune(keeping: [key2], in: cacheDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeEntry.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: obsoleteEntry.path))
    }

    func testNeuralModelCacheInvalidation() async throws {
        let cache = NeuralModelCache()
        let loaded = await cache.load(named: "ArtCNN/ArtCNN_C4F16.mlmodelc")
        XCTAssertTrue(loaded)
        XCTAssertNotNil(cache.model(named: "ArtCNN/ArtCNN_C4F16.mlmodelc"))

        cache.invalidate(named: "ArtCNN/ArtCNN_C4F16.mlmodelc")
        // Triggers background reload.
        XCTAssertNil(cache.model(named: "ArtCNN/ArtCNN_C4F16.mlmodelc"))
        cache.invalidateAll()
    }

    func testComputeUnitFallbackStoreRemembersFingerprints() throws {
        let file = try makeTempDir().appendingPathComponent("Fallbacks.plist")
        XCTAssertFalse(NeuralModelComputeUnitFallbacks.needsFallback("a", file: file))
        NeuralModelComputeUnitFallbacks.record("a", file: file)
        NeuralModelComputeUnitFallbacks.record("a", file: file)
        XCTAssertTrue(NeuralModelComputeUnitFallbacks.needsFallback("a", file: file))
        XCTAssertFalse(NeuralModelComputeUnitFallbacks.needsFallback("b", file: file))
        for index in 0..<NeuralModelComputeUnitFallbacks.limit {
            NeuralModelComputeUnitFallbacks.record("k\(index)", file: file)
        }
        // The oldest entry goes once the store is full.
        XCTAssertFalse(NeuralModelComputeUnitFallbacks.needsFallback("a", file: file))
        XCTAssertTrue(NeuralModelComputeUnitFallbacks.needsFallback("k0", file: file))
    }

    /// A remembered fallback (model file and OS fingerprint) loads on `.cpuAndGPU`; without one, `.all`.
    func testRememberedFallbackLoadsOnCPUAndGPU() async throws {
        let name = "ArtCNN/ArtCNN_C4F16.mlmodelc"
        let info = try XCTUnwrap(NeuralModelLibrary.availableModels().first { $0.name == name })
        let file = try makeTempDir().appendingPathComponent("Fallbacks.plist")

        let plain = NeuralModelCache(fallbacksFile: file)
        let loadedPlain = await plain.load(named: name)
        XCTAssertTrue(loadedPlain)
        XCTAssertEqual(plain.model(named: name)?.configuration.computeUnits, .all)

        NeuralModelComputeUnitFallbacks.record(NeuralModelCompilationCache.key(for: info.url), file: file)
        let remembered = NeuralModelCache(fallbacksFile: file)
        let loadedRemembered = await remembered.load(named: name)
        XCTAssertTrue(loadedRemembered)
        XCTAssertEqual(remembered.model(named: name)?.configuration.computeUnits, .cpuAndGPU)
    }

    func testWarmUpPredictsOnceAtFrameSize() async throws {
        let name = "ArtCNN/ArtCNN_C4F16.mlmodelc"
        let info = try XCTUnwrap(NeuralModelLibrary.availableModels().first { $0.name == name })
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        let model = try MLModel(contentsOf: info.url, configuration: config)
        XCTAssertTrue(NeuralModelRunner.warmUp(model, name: name, size: SIMD2(640, 360)))
    }

    /// The synthetic accumulator (output = input + previous output per model state) makes stale
    /// work visible: earlier-generation or other-model results carry unexpected accumulated state.
    private struct Accumulator {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let model: MLModel
        let runner: NeuralModelRunner

        static func make() async throws -> Accumulator {
            guard #available(macOS 15.0, *) else { throw XCTSkip("MLState requires macOS 15+") }
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
            else { throw XCTSkip("Metal unavailable") }
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/StatefulAccumulator.mlpackage", isDirectory: true)
            let compiled = try await MLModel.compileModel(at: fixture)
            let config = MLModelConfiguration()
            config.computeUnits = .cpuOnly
            let model = try MLModel(contentsOf: compiled, configuration: config)
            let runner = NeuralModelRunner(device: device)
            runner.offline = true
            return Accumulator(device: device, queue: queue, model: model, runner: runner)
        }

        func frame(_ luma: UInt8) throws -> (CVPixelBuffer, MTLTexture) {
            var buffer: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
            CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &buffer)
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 16, height: 16, mipmapped: false)
            desc.usage = [.shaderRead]
            let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))
            var pixels = [UInt8](repeating: luma, count: 16 * 16)
            texture.replace(region: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0, withBytes: &pixels, bytesPerRow: 16)
            return (try XCTUnwrap(buffer), texture)
        }

        /// Runs `frame` under `key`, checking the output is a uniform 16x16 picture, and returns its value.
        func run(_ frame: (CVPixelBuffer, MTLTexture), key: String) throws -> Float {
            let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
            let out = try XCTUnwrap(runner.doubledLuma(source: frame.0, luma: frame.1, keepAlive: frame.0,
                model: model, secondary: nil, modelKey: key, into: commandBuffer), "no output for \(key)")
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            XCTAssertEqual(out.width, 16); XCTAssertEqual(out.height, 16)
            var pixels = [Float16](repeating: 0, count: 16 * 16)
            out.getBytes(&pixels, bytesPerRow: 16 * MemoryLayout<Float16>.stride,
                         from: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0)
            XCTAssertEqual(Float(pixels.max()!), Float(pixels.min()!), accuracy: 0.01, "output is not one value")
            return Float(pixels[0])
        }

        func prefetch(_ frame: (CVPixelBuffer, MTLTexture), key: String) {
            runner.prefetch(source: frame.0, luma: frame.1, keepAlive: frame.0, model: model, secondary: nil, modelKey: key)
        }
    }

    /// Work started before a timeline discontinuity or for another model never supplies a later
    /// result, even for the same source picture.
    func testStaleGenerationAndModelResultsAreNeverReused() async throws {
        let acc = try await Accumulator.make()
        let level = { (byte: Float) in byte / 255 }
        let tolerance: Float = 0.02  // FP16 output and 8-bit input quantisation

        // Build up model A's state so its stale work is recognisable.
        let warm = try acc.frame(26)
        XCTAssertEqual(try acc.run(warm, key: "A"), level(26), accuracy: tolerance)
        XCTAssertEqual(try acc.run(try acc.frame(26), key: "A"), level(52), accuracy: tolerance)

        // Old-generation work in flight for picture S, then a seek, then S again.
        let picture = try acc.frame(128)
        acc.prefetch(picture, key: "A")
        acc.runner.flush()
        XCTAssertEqual(try acc.run(picture, key: "A"), level(128), accuracy: tolerance,
                       "the result for S came from before the seek")

        // Same again, but let the old generation's prediction finish before the seek.
        let finished = try acc.frame(51)
        XCTAssertEqual(try acc.run(finished, key: "A"), level(179), accuracy: tolerance)
        acc.runner.flush()
        XCTAssertEqual(try acc.run(finished, key: "A"), level(51), accuracy: tolerance,
                       "a completed result from before the seek was reused")

        // Switch model while A's work for the same picture is in flight: B starts fresh.
        let switched = try acc.frame(77)
        acc.prefetch(switched, key: "A")
        XCTAssertEqual(try acc.run(switched, key: "B"), level(77), accuracy: tolerance,
                       "model B was given model A's result or state")
        XCTAssertNil(acc.runner.error(for: "B"))
        acc.runner.flush()
    }

    func testStatefulMLStateResetOrderingAndInFlightSeek() async throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("MLState requires macOS 15+") }
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else { throw XCTSkip("Metal unavailable") }

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/StatefulAccumulator.mlpackage", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixtureURL.path), "Missing StatefulAccumulator.mlpackage fixture")
        let compiledURL = try await MLModel.compileModel(at: fixtureURL)
        defer { try? FileManager.default.removeItem(at: compiledURL) }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        let model = try MLModel(contentsOf: compiledURL, configuration: config)

        let spec = NeuralModelRunner.spec(for: model)
        XCTAssertTrue(spec.isStateful, "Synthetic accumulator model must be detected as stateful")
        XCTAssertEqual(spec.scale, 1)
        XCTAssertFalse(spec.isRGB)
        XCTAssertNil(NeuralModelRunner.incompatibility(of: model))

        let runner = NeuralModelRunner(device: device)
        runner.offline = true

        func makeFrame(lumaByte: UInt8) throws -> (CVPixelBuffer, MTLTexture) {
            var pb: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
            XCTAssertEqual(
                CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb),
                kCVReturnSuccess
            )
            let buffer = try XCTUnwrap(pb)
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 16, height: 16, mipmapped: false)
            desc.usage = [.shaderRead]
            let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
            var pixels = [UInt8](repeating: lumaByte, count: 16 * 16)
            tex.replace(region: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0, withBytes: &pixels, bytesPerRow: 16)
            return (buffer, tex)
        }

        func runFrame(lumaByte: UInt8) throws -> Float {
            let (buffer, tex) = try makeFrame(lumaByte: lumaByte)
            let cb = try XCTUnwrap(queue.makeCommandBuffer())
            let out = try XCTUnwrap(runner.doubledLuma(
                source: buffer, luma: tex, keepAlive: buffer,
                model: model, secondary: nil, modelKey: "SyntheticAccumulator", into: cb
            ))
            cb.commit()
            cb.waitUntilCompleted()

            var outPixels = [Float16](repeating: 0, count: 16 * 16)
            out.getBytes(&outPixels, bytesPerRow: 16 * MemoryLayout<Float16>.stride,
                         from: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0)
            return Float(outPixels[0])
        }

        let v1 = try runFrame(lumaByte: 26) // 26/255 ≈ 0.102
        XCTAssertEqual(v1, 26.0 / 255.0, accuracy: 0.02)

        let v2 = try runFrame(lumaByte: 26)
        XCTAssertEqual(v2, 52.0 / 255.0, accuracy: 0.03)

        runner.flush()

        let v3 = try runFrame(lumaByte: 26)
        XCTAssertEqual(v3, 26.0 / 255.0, accuracy: 0.02, "MLState must reset on flush()")

        // In-flight seek: prefetch a large value, immediately flush, then run in the new generation.
        let (stalePB, staleTex) = try makeFrame(lumaByte: 128)
        runner.prefetch(
            source: stalePB, luma: staleTex, keepAlive: stalePB,
            model: model, secondary: nil, modelKey: "SyntheticAccumulator"
        )
        runner.flush()
        let vAfterSeek = try runFrame(lumaByte: 26)
        XCTAssertEqual(vAfterSeek, 26.0 / 255.0, accuracy: 0.02, "Stale prefetched frame must not advance post-flush MLState")

        // Sustained resource check: repeated flushes & predictions leave no errors.
        for _ in 0..<8 {
            runner.flush()
            let v = try runFrame(lumaByte: 26)
            XCTAssertEqual(v, 26.0 / 255.0, accuracy: 0.02)
        }
        runner.flush()
    }

    /// A seek reaches the neural runner only through `RenderingEngine.resetPictureAnalysis()`
    /// (called by the presenter on the first draw of a new queue generation), which must fence
    /// the neural timeline like `flush()`. Warm-up predicts into a throwaway state.
    func testWarmUpLeavesStatefulTimelineUntouched() async throws {
        let acc = try await Accumulator.make()
        XCTAssertTrue(NeuralModelRunner.warmUp(acc.model, name: "acc", size: SIMD2(16, 16)))
        let first = try acc.run(try acc.frame(64), key: "acc")
        acc.runner.flush()
        let fresh = try acc.run(try acc.frame(64), key: "acc")
        XCTAssertEqual(first, fresh, accuracy: 0.01)
    }

    func testResetPictureAnalysisResetsStatefulTimeline() async throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("MLState requires macOS 15+") }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw XCTSkip("Metal unavailable") }
        guard let engine = RenderingEngine(device: device) else {
            throw XCTSkip("RenderingEngine unavailable")
        }

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/StatefulAccumulator.mlpackage", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixtureURL.path), "Missing StatefulAccumulator.mlpackage fixture")
        let compiledURL = try await MLModel.compileModel(at: fixtureURL)
        defer { try? FileManager.default.removeItem(at: compiledURL) }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        let model = try MLModel(contentsOf: compiledURL, configuration: config)
        XCTAssertTrue(NeuralModelRunner.spec(for: model).isStateful)

        let runner = engine.processor.neuralRunner
        runner.offline = true
        let key = "SyntheticAccumulator"

        func makeFrame(lumaByte: UInt8) throws -> (CVPixelBuffer, MTLTexture) {
            var pb: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
            XCTAssertEqual(
                CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb),
                kCVReturnSuccess
            )
            let buffer = try XCTUnwrap(pb)
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 16, height: 16, mipmapped: false)
            desc.usage = [.shaderRead]
            let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
            var pixels = [UInt8](repeating: lumaByte, count: 16 * 16)
            tex.replace(region: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0, withBytes: &pixels, bytesPerRow: 16)
            return (buffer, tex)
        }

        func runFrame(lumaByte: UInt8) throws -> Float {
            let (buffer, tex) = try makeFrame(lumaByte: lumaByte)
            let cb = try XCTUnwrap(queue.makeCommandBuffer())
            let out = try XCTUnwrap(runner.doubledLuma(
                source: buffer, luma: tex, keepAlive: buffer,
                model: model, secondary: nil, modelKey: key, into: cb
            ))
            cb.commit()
            cb.waitUntilCompleted()
            var outPixels = [Float16](repeating: 0, count: 16 * 16)
            out.getBytes(&outPixels, bytesPerRow: 16 * MemoryLayout<Float16>.stride,
                         from: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0)
            return Float(outPixels[0])
        }

        // Build up state, then a seek (resetPictureAnalysis) must restart it.
        XCTAssertEqual(try runFrame(lumaByte: 26), 26.0 / 255.0, accuracy: 0.02)
        XCTAssertEqual(try runFrame(lumaByte: 26), 52.0 / 255.0, accuracy: 0.03)
        engine.resetPictureAnalysis()
        XCTAssertEqual(try runFrame(lumaByte: 26), 26.0 / 255.0, accuracy: 0.02,
                       "MLState must reset when a seek drops picture-analysis history")

        // A prediction prefetched before the seek must not advance the new timeline.
        let (staleBuffer, staleTex) = try makeFrame(lumaByte: 128)
        runner.prefetch(source: staleBuffer, luma: staleTex, keepAlive: staleBuffer,
                        model: model, secondary: nil, modelKey: key)
        engine.resetPictureAnalysis()
        XCTAssertEqual(try runFrame(lumaByte: 26), 26.0 / 255.0, accuracy: 0.02,
                       "Stale prefetched frame must not advance post-seek MLState")
    }
}
