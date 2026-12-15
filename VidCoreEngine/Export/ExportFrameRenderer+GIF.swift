import Foundation
@preconcurrency import Metal

struct GIFPicture: Sendable {
    let indices: [UInt8]
    let palette: [SIMD3<UInt8>]
}

extension ExportFrameRenderer {
    /// GPU state for GIF quantisation, made on the first GIF picture.
    final class GIFQuantizer {
        let histogram: MTLBuffer
        let indices: MTLBuffer
        let histogramPipeline: MTLComputePipelineState
        let palettePipeline: MTLComputePipelineState

        init(device: MTLDevice, library: MTLLibrary, pixels: Int) throws {
            guard let histogramPipeline = device.computePipeline("exportColorHistogram", in: library),
                  let palettePipeline = device.computePipeline("exportPaletteIndices", in: library)
            else { throw Failure.pipeline("GIF quantization") }
            guard let histogram = device.makeBuffer(
                      length: GIFPalette.binCount * MemoryLayout<UInt32>.stride, options: .storageModeShared),
                  let indices = device.makeBuffer(length: pixels, options: .storageModeShared)
            else { throw Failure.metalUnavailable }
            self.histogram = histogram
            self.indices = indices
            self.histogramPipeline = histogramPipeline
            self.palettePipeline = palettePipeline
        }
    }

    func gifPicture(
        _ frame: VideoFrame, upcoming: [VideoFrame], dithers: Bool, quantizer: GIFQuantizer, frameIndex: UInt32
    ) async throws -> GIFPicture {
        guard let draw = try draw(frame, upcoming: upcoming),
              let blit = draw.makeBlitCommandEncoder() else { throw Failure.metalUnavailable }
        blit.fill(buffer: quantizer.histogram, range: 0..<quantizer.histogram.length, value: 0)
        blit.endEncoding()
        guard let count = draw.makeComputeCommandEncoder() else { throw Failure.metalUnavailable }
        count.label = "GIF Histogram"
        count.setComputePipelineState(quantizer.histogramPipeline)
        count.setTexture(canvas, index: 0)
        count.setBuffer(quantizer.histogram, offset: 0, index: 0)
        dispatch(count)
        count.endEncoding()
        guard await Self.complete(draw) else { throw Failure.metalUnavailable }

        let histogram = UnsafeBufferPointer(
            start: quantizer.histogram.contents().assumingMemoryBound(to: UInt32.self), count: GIFPalette.binCount)
        let colors = GIFPalette.colors(histogram: histogram)

        guard let map = engine.commandQueue.makeCommandBuffer(),
              let encoder = map.makeComputeCommandEncoder() else { throw Failure.metalUnavailable }
        var palette = colors.map { SIMD4<Float>($0, 1) }
        var parameters = ExportPaletteParameters()
        parameters.paletteSize = UInt32(palette.count)
        // About one palette step per channel, for a palette spread evenly over the cube.
        parameters.ditherAmplitude = dithers ? Float(1 / cbrt(Double(palette.count))) : 0
        parameters.frameIndex = frameIndex
        encoder.label = "GIF Palette Indices"
        encoder.setComputePipelineState(quantizer.palettePipeline)
        encoder.setTexture(canvas, index: 0)
        encoder.setTexture(engine.blueNoiseTexture, index: 1)
        encoder.setBytes(&palette, length: MemoryLayout<SIMD4<Float>>.stride * palette.count, index: 0)
        encoder.setBytes(&parameters, length: MemoryLayout<ExportPaletteParameters>.stride, index: 1)
        encoder.setBuffer(quantizer.indices, offset: 0, index: 2)
        dispatch(encoder)
        encoder.endEncoding()
        guard await Self.complete(map) else { throw Failure.metalUnavailable }

        let pixels = canvas.width * canvas.height
        let indices = Array(UnsafeBufferPointer(
            start: quantizer.indices.contents().assumingMemoryBound(to: UInt8.self), count: pixels))
        return GIFPicture(indices: indices, palette: GIFPalette.tableEntries(colors))
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder) {
        encoder.dispatchThreads(
            MTLSize(width: canvas.width, height: canvas.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
    }

    /// Commits `commandBuffer` now so draws reach the GPU in order; the task finishes with whether it completed.
    static func committed(_ commandBuffer: MTLCommandBuffer) -> Task<Bool, Never> {
        let (completion, continuation) = AsyncStream<Bool>.makeStream()
        commandBuffer.addCompletedHandler { buffer in
            continuation.yield(buffer.status == .completed)
            continuation.finish()
        }
        commandBuffer.commit()
        return Task {
            for await completed in completion { return completed }
            return false
        }
    }

    static func complete(_ commandBuffer: MTLCommandBuffer) async -> Bool {
        await withCheckedContinuation { continuation in
            commandBuffer.addCompletedHandler { buffer in
                continuation.resume(returning: buffer.status == .completed)
            }
            commandBuffer.commit()
        }
    }
}
