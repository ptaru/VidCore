// Measures letterbox/pillarbox bars from per-row/column luma maxima on the GPU and reads
// them back on completion. A crop is adopted once steady, or at once when the picture
// grows past it, so dark scenes and fades never cut picture away.

@preconcurrency import Metal
import os

/// Sendable: immutable Metal objects; measurements arrive on completion threads and live in `state`.
final class BlackBarDetector: @unchecked Sendable {
    /// A crop as a normalized source rectangle (x, y, width, height).
    typealias Crop = SIMD4<Float>
    static let uncropped = Crop(0, 0, 1, 1)

    private let device: MTLDevice
    private let pipeline: MTLComputePipelineState?
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private static let logger = Logger(subsystem: "VidCore", category: "Processing")

    private struct State {
        var free: [MTLBuffer] = []
        var lastFrame: AnyObject?
        var frameCount = 0
        var generation = 0
        var applied = BlackBarDetector.uncropped
        var candidate: SIMD4<Int>?
        var candidateCount = 0
    }

    init(device: MTLDevice, library: MTLLibrary) {
        self.device = device
        pipeline = device.computePipeline("measureBars", in: library)
    }

    var crop: Crop { state.withLock { $0.applied } }

    func reset() {
        state.withLock {
            $0.generation &+= 1
            $0.applied = Self.uncropped
            $0.candidate = nil
            $0.candidateCount = 0
            $0.lastFrame = nil
            $0.frameCount = 0
        }
    }

    /// Measures every fourth new frame (or immediately when paused).
    /// `blackLevel` is the normalized luma of black.
    func observe(
        luma: MTLTexture, frame: AnyObject, blackLevel: Float, sampleScale: Float = 1,
        immediate: Bool = false, onCropUpdated: (@Sendable () -> Void)? = nil,
        into commandBuffer: MTLCommandBuffer
    ) {
        guard let pipeline else { return }
        let (due, generation) = state.withLockUnchecked { state -> (Bool, Int) in
            if state.lastFrame === frame {
                guard immediate, state.applied == Self.uncropped else { return (false, 0) }
                return (true, state.generation)
            }
            state.lastFrame = frame
            state.frameCount &+= 1
            return (immediate || state.frameCount % 4 == 1, state.generation)
        }
        guard due else { return }
        let width = luma.width
        let height = luma.height
        let length = (width + height) * MemoryLayout<Float>.stride
        let reused = state.withLock { state -> MTLBuffer? in
            guard let index = state.free.firstIndex(where: { $0.length == length }) else { return nil }
            return state.free.remove(at: index)
        }
        guard let buffer = reused ?? device.makeBuffer(length: length, options: .storageModeShared),
              let encoder = commandBuffer.makeComputeCommandEncoder()
        else { return }
        encoder.label = "Black Bars"
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(luma, index: 0)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        // About ten 8-bit codes above black separates picture from bars and their noise.
        var parameters = VideoBarParameters(threshold: (blackLevel + 0.04) / sampleScale, stride: 3, padding: (0, 0))
        encoder.setBytes(&parameters, length: MemoryLayout<VideoBarParameters>.stride, index: 1)
        let count = width + height
        let threads = min(pipeline.maxTotalThreadsPerThreadgroup, 64)
        encoder.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        encoder.endEncoding()
        commandBuffer.addCompletedHandler { [weak self] completed in
            guard let self else { return }
            defer { self.state.withLock { $0.free.append(buffer) } }
            guard completed.status == .completed else { return }
            let maxima = Array(UnsafeBufferPointer(
                start: buffer.contents().bindMemory(to: Float.self, capacity: count), count: count))
            self.analyze(
                maxima, width: width, height: height, blackLevel: blackLevel,
                generation: generation, immediate: immediate, onCropUpdated: onCropUpdated
            )
        }
    }

    private func analyze(
        _ maxima: [Float], width: Int, height: Int, blackLevel: Float,
        generation: Int, immediate: Bool, onCropUpdated: (@Sendable () -> Void)?
    ) {
        // Require at least 20% of a row/column to be lit so corner watermarks and
        // small promos inside the letterbox bars are ignored.
        let coverageThreshold: Float = 0.20
        let rows = maxima[0..<height]
        let columns = maxima[height...]
        guard let top = rows.firstIndex(where: { $0 >= coverageThreshold }),
              let bottom = rows.lastIndex(where: { $0 >= coverageThreshold }),
              let left = columns.firstIndex(where: { $0 >= coverageThreshold }).map({ $0 - height }),
              let right = columns.lastIndex(where: { $0 >= coverageThreshold }).map({ $0 - height })
        else { return }  // A dark frame says nothing about the bars.

        // Ignore slivers, keep edges on even pixels, and never crop more than 40% per axis.
        func edge(_ value: Int, _ total: Int, fromEnd: Bool) -> Int {
            let bar = fromEnd ? total - 1 - value : value
            guard bar >= max(4, total / 100) else { return 0 }
            return bar & ~1
        }
        var bars = SIMD4(
            edge(left, width, fromEnd: false), edge(top, height, fromEnd: false),
            edge(right, width, fromEnd: true), edge(bottom, height, fromEnd: true))
        if Double(bars.x + bars.z) > 0.4 * Double(width) { bars.x = 0; bars.z = 0 }
        if Double(bars.y + bars.w) > 0.4 * Double(height) { bars.y = 0; bars.w = 0 }
        let measured = bars

        let cropUpdated = state.withLock { state -> Bool in
            guard state.generation == generation else { return false }
            let current = SIMD4<Int>(
                Int((state.applied.x * Float(width)).rounded()),
                Int((state.applied.y * Float(height)).rounded()),
                Int(((1 - state.applied.x - state.applied.z) * Float(width)).rounded()),
                Int(((1 - state.applied.y - state.applied.w) * Float(height)).rounded()))
            func near(_ a: SIMD4<Int>, _ b: SIMD4<Int>) -> Bool {
                (0..<4).allSatisfy { Swift.abs(a[$0] - b[$0]) <= 2 }
            }
            // Measurements jitter by a line or two; hold the crop while they stay near it.
            guard !near(measured, current) else {
                state.candidate = nil
                state.candidateCount = 0
                return false
            }
            // Picture beyond the current crop: uncrop at once.
            let grows = measured.x < current.x - 2 || measured.y < current.y - 2
                || measured.z < current.z - 2 || measured.w < current.w - 2
            if let candidate = state.candidate, near(candidate, measured) {
                // Keep the least cropping of the matching measurements.
                state.candidate = pointwiseMin(candidate, measured)
                state.candidateCount += 1
            } else {
                state.candidate = measured
                state.candidateCount = 1
            }
            // Relax growing edges immediately. Tightening on other edges needs confirmation unless paused.
            guard grows || immediate || state.candidateCount >= 3,
                  let bars = grows ? pointwiseMin(current, measured) : state.candidate else { return false }
            let crop = Crop(
                Float(bars.x) / Float(width), Float(bars.y) / Float(height),
                Float(width - bars.x - bars.z) / Float(width), Float(height - bars.y - bars.w) / Float(height))
            guard crop != state.applied else { return false }
            state.applied = crop
            state.candidate = nil
            state.candidateCount = 0
            Self.logger.notice(
                "Black bars: \(bars.y) top, \(bars.w) bottom, \(bars.x) left, \(bars.z) right of \(width)×\(height)")
            return true
        }
        if cropUpdated {
            onCropUpdated?()
        }
    }
}
