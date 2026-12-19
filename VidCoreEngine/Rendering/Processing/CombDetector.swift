// Measures field combing in decoded frames for automatic deinterlacing.

import CoreVideo
@preconcurrency import Metal
import os

/// Combed fraction of a frame's 16×16 luma blocks, as decoded and as woven with
/// the previous frame's fields.
struct CombMeasurement: Sendable, Equatable {
    let current: Float
    /// This frame's top field with the previous frame's bottom field.
    let previousBottom: Float?
    /// The previous frame's top field with this frame's bottom field.
    let previousTop: Float?

    /// Above this, fields that do not belong together are visible in a frame flagged
    /// as interlaced. Progressive film stays below 0.002; moving interlaced video
    /// measures 0.03 and up.
    static let combedFraction: Float = 0.005
    /// The evidence a frame flagged progressive needs. Moving fine horizontal detail,
    /// such as slatted panels, can reach 0.017 without any interlacing.
    static let strongCombedFraction: Float = 0.02
    /// A woven candidate this clean shows the fields belong to one picture.
    static let cleanFraction: Float = 0.001

    func isCombed(flagged: Bool) -> Bool {
        current > (flagged ? Self.combedFraction : Self.strongCombedFraction)
    }

    /// The row parity of this frame's field that, woven with the previous frame's
    /// other field, rebuilds a clean progressive picture: the telecine pattern.
    var matchedField: Int? {
        let candidates = [(0, previousBottom), (1, previousTop)]
            .compactMap { field, score in score.map { (field, $0) } }
            .filter { $0.1 < Self.cleanFraction && $0.1 < current / 10 }
        return candidates.min { $0.1 < $1.1 }?.0
    }
}

/// A measurement, with the previous frame it compared against.
/// Sendable: immutable after the measurement completes.
struct CombResult: @unchecked Sendable {
    let measurement: CombMeasurement
    let previous: CVPixelBuffer?
}

/// Counts combed blocks on the GPU. Frames go through ``measure(_:)`` in decode order;
/// each is compared with the one before when they are neighbours.
/// Sendable: immutable Metal objects (`queue`, `pipeline`); `previous` and `textureCache`
/// are in `state`, guarded by its lock.
final class CombDetector: @unchecked Sendable {
    private struct State {
        var previous: VideoFrame?
        let textureCache: CVMetalTextureCache
    }

    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let state: OSAllocatedUnfairLock<State>

    /// Matches `CombParameters` in Deinterlace.metal.
    private struct Parameters {
        var threshold: Float = 12 / 255
        var minimumPixels: UInt32 = 24
        var hasReference: UInt32 = 0
    }

    init?(device: MTLDevice) {
        var cache: CVMetalTextureCache?
        guard let queue = device.makeCommandQueue() else { return nil }
        let library: MTLLibrary
        do {
            library = try device.makeDefaultLibrary(bundle: Bundle(for: CombDetector.self))
        } catch {
            return nil
        }
        guard let pipeline = device.computePipeline("combBlocks", in: library),
              CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache
        else { return nil }
        queue.label = "VidCore.CombDetection"
        self.queue = queue
        self.pipeline = pipeline
        self.state = OSAllocatedUnfairLock(uncheckedState: State(previous: nil, textureCache: cache))
    }

    /// FFmpeg decoder names that cannot carry interlaced frames. HEVC can signal fields,
    /// but FFmpeg outputs them as separate pictures; unknown codecs are measured.
    private static let progressiveCodecs: Set<String> = [
        "hevc", "av1", "libdav1d", "libaom-av1", "vp8", "vp9", "libvpx", "libvpx-vp9",
        "theora", "vvc",
    ]

    static func measures(codec: String) -> Bool {
        !progressiveCodecs.contains(codec.lowercased())
    }

    /// Forgets the previous frame, such as after a seek.
    func reset() {
        state.withLockUnchecked { state in
            state.previous = nil
            CVMetalTextureCacheFlush(state.textureCache, 0)
        }
    }

    /// Measures `frame`, or returns `nil` for pictures interlacing never applies to.
    func measure(_ frame: VideoFrame) async -> CombMeasurement? {
        await measureWithPrevious(frame)?.measurement
    }

    /// Measures `frame`, naming the previous frame its field-match scores refer to.
    func measureWithPrevious(_ frame: VideoFrame) async -> CombResult? {
        let buffer = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let last = state.withLockUnchecked { state -> VideoFrame? in
            defer { state.previous = frame }
            return state.previous
        }
        // Interlaced formats stop at 1080 lines; Dolby Vision is always progressive.
        guard height >= 8, height <= 1088, frame.doviProfile == 0,
              CVPixelBufferGetPlaneCount(buffer) >= 2,
              let currentTexture = lumaTexture(buffer),
              let current = CVMetalTextureGetTexture(currentTexture)
        else { return nil }
        let neighbourTexture = last.flatMap { last -> CVMetalTexture? in
            let gap = frame.presentationTime - last.presentationTime
            let duration = frame.sourceDuration > 0 ? frame.sourceDuration : 1.0 / 24
            guard gap > 0, gap <= duration * 2.5,
                  CVPixelBufferGetWidth(last.pixelBuffer) == width,
                  CVPixelBufferGetHeight(last.pixelBuffer) == height,
                  CVPixelBufferGetPixelFormatType(last.pixelBuffer)
                    == CVPixelBufferGetPixelFormatType(buffer)
            else { return nil }
            return lumaTexture(last.pixelBuffer)
        }
        let neighbour = neighbourTexture.flatMap(CVMetalTextureGetTexture)

        let pairs = [(current, current)]
            + (neighbour.map { [(current, $0), ($0, current)] } ?? [])
        guard let counts = queue.device.makeBuffer(length: 4 * pairs.count, options: .storageModeShared),
              let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder()
        else { return nil }
        memset(counts.contents(), 0, counts.length)
        var parameters = Parameters(hasReference: neighbour == nil ? 0 : 1)
        parameters.threshold /= PlaneFormat(CVPixelBufferGetPixelFormatType(buffer))?.sampleScale ?? 1
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(neighbour ?? current, index: 2)
        encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 1)
        for (index, (top, bottom)) in pairs.enumerated() {
            encoder.setTexture(top, index: 0)
            encoder.setTexture(bottom, index: 1)
            encoder.setBuffer(counts, offset: index * 4, index: 0)
            encoder.dispatchThreadgroups(
                MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        }
        encoder.endEncoding()

        let blocks = Float(((width + 15) / 16) * ((height + 15) / 16))
        let hasNeighbour = neighbour != nil
        let previousBuffer = neighbour == nil ? nil : last?.pixelBuffer
        let cache = state.withLockUnchecked { $0.textureCache }
        // Cache textures are only valid while their CVMetalTexture is retained, and the cache
        // itself must outlive those textures when the completion handler tears down.
        let retained = Retained(
            counts: counts, previous: previousBuffer,
            values: [frame, last as Any, currentTexture, neighbourTexture as Any, cache])
        return await withCheckedContinuation { continuation in
            command.addCompletedHandler { command in
                guard command.status == .completed else {
                    continuation.resume(returning: nil)
                    return
                }
                let values = retained.counts.contents().assumingMemoryBound(to: UInt32.self)
                continuation.resume(returning: CombResult(
                    measurement: CombMeasurement(
                        current: Float(values[0]) / blocks,
                        previousBottom: hasNeighbour ? Float(values[1]) / blocks : nil,
                        previousTop: hasNeighbour ? Float(values[2]) / blocks : nil),
                    previous: retained.previous))
            }
            command.commit()
        }
    }

    /// Keeps the inputs alive until the GPU is done, and carries the results back.
    private struct Retained: @unchecked Sendable {
        let counts: MTLBuffer
        let previous: CVPixelBuffer?
        let values: [Any]
    }

    private func lumaTexture(_ buffer: CVPixelBuffer) -> CVMetalTexture? {
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        // Stride includes decoder padding even for narrow 8-bit frames.
        guard let layout = PlaneFormat(CVPixelBufferGetPixelFormatType(buffer)) else { return nil }
        let format = layout.componentFormat(channels: 1)
        var texture: CVMetalTexture?
        let status = state.withLockUnchecked { state in
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, state.textureCache, buffer, nil, format,
                width, height, 0, &texture
            )
        }
        guard status == kCVReturnSuccess else { return nil }
        return texture
    }
}
