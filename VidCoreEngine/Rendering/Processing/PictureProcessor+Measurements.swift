import CoreVideo
import Foundation
@preconcurrency import Metal
import QuartzCore
import os



// MARK: - Adaptive Quality

/// Steps built-in quality down while frames overrun the display budget; stays down until
/// settings or drawn size change, so it never oscillates.
struct AdaptiveQuality {
    private(set) var level = 0
    var overruns = 0
    var settings: VideoProcessingSettings?
    var drawnSize = SIMD2<Int>.zero

    mutating func reset(for settings: VideoProcessingSettings, drawnSize: SIMD2<Int>) {
        guard settings != self.settings || drawnSize != self.drawnSize else { return }
        self.settings = settings
        self.drawnSize = drawnSize
        level = 0
        overruns = 0
    }

    mutating func record(gpuTime: Double, budget: Double) {
        guard budget > 0, level < 2 else { return }
        if gpuTime > 0.85 * budget {
            overruns += 1
            if overruns >= 20 {
                level += 1
                overruns = 0
            }
        } else {
            overruns = max(0, overruns - 1)
        }
    }
}

// MARK: - Frame Measurements

/// Tracks directional luma changes from completed GPU samples.
/// Sendable: all state is in `state`; samples arrive on completion threads.
final class FadeDetector: @unchecked Sendable {
    struct State {
        var free: [MTLBuffer] = []
        var generation = 0
        var lastFrame: CVPixelBuffer?
        var lastMean: Float?
        var streak = 0
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())

    var isFading: Bool { state.withLockUnchecked { abs($0.streak) >= 2 } }

    func reset() {
        state.withLockUnchecked {
            guard $0.lastFrame != nil else { return }
            $0.generation &+= 1
            $0.lastFrame = nil
            $0.lastMean = nil
            $0.streak = 0
        }
    }

    func observe(
        _ frame: CVPixelBuffer, luma: MTLTexture, sampleScale: Float = 1, pipeline: MTLComputePipelineState,
        device: MTLDevice, into commandBuffer: MTLCommandBuffer
    ) {
        let sample = state.withLockUnchecked { state -> (buffer: MTLBuffer, generation: Int)? in
            guard state.lastFrame !== frame,
                  let buffer = state.free.popLast() ?? device.makeBuffer(
                      length: MemoryLayout<Float>.size, options: .storageModeShared)
            else { return nil }
            state.lastFrame = frame
            return (buffer, state.generation)
        }
        guard let sample else { return }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            state.withLockUnchecked { $0.free.append(sample.buffer) }
            return
        }
        encoder.label = "Luma Mean"
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(luma, index: 0)
        encoder.setBuffer(sample.buffer, offset: 0, index: 0)
        let one = MTLSize(width: 1, height: 1, depth: 1)
        encoder.dispatchThreads(one, threadsPerThreadgroup: one)
        encoder.endEncoding()
        commandBuffer.addCompletedHandler { [state] completed in
            state.withLockUnchecked {
                $0.free.append(sample.buffer)
                guard completed.status == .completed, $0.generation == sample.generation else { return }
                let mean = sample.buffer.contents().load(as: Float.self) * sampleScale
                defer { $0.lastMean = mean }
                guard let previous = $0.lastMean else { return }
                let delta = mean - previous
                if (0.002...0.045).contains(delta) {
                    $0.streak = min(max($0.streak, 0) + 1, 6)
                } else if (-0.045 ... -0.002).contains(delta) {
                    $0.streak = max(min($0.streak, 0) - 1, -6)
                } else {
                    $0.streak = 0
                }
            }
        }
    }
}

/// Turns per-frame PQ histograms into a smoothed tone-mapping peak, resetting on scene
/// changes. Sendable: all state is in `state`; histograms arrive on completion threads.
final class PeakDetector: @unchecked Sendable {
    struct State {
        var free: [MTLBuffer] = []
        var smoothedPeak: Float = 0
        var smoothedAverage: Float = 0
        var hasValue = false
        var generation = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    static let length = Int(VIDEO_PEAK_HISTOGRAM_BINS) * MemoryLayout<UInt32>.stride

    var peakNits: Float? {
        state.withLock { $0.hasValue ? ToneMapping.pqToNits($0.smoothedPeak) : nil }
    }

    func reset() {
        state.withLock {
            $0.hasValue = false
            $0.generation &+= 1
        }
    }

    /// A cleared histogram buffer.
    func takeBuffer(device: MTLDevice) -> (buffer: MTLBuffer, generation: Int)? {
        let (reused, generation) = state.withLock { ($0.free.popLast(), $0.generation) }
        guard let buffer = reused ?? device.makeBuffer(length: Self.length, options: .storageModeShared) else {
            return nil
        }
        memset(buffer.contents(), 0, Self.length)
        return (buffer, generation)
    }

    func finish(_ sample: (buffer: MTLBuffer, generation: Int), succeeded: Bool) {
        let buffer = sample.buffer
        defer { state.withLock { $0.free.append(buffer) } }
        guard succeeded else { return }
        let bins = Int(VIDEO_PEAK_HISTOGRAM_BINS)
        let counts = buffer.contents().bindMemory(to: UInt32.self, capacity: bins)
        var total: UInt64 = 0
        var weighted = 0.0
        for bin in 0..<bins {
            total += UInt64(counts[bin])
            weighted += Double(counts[bin]) * (Double(bin) + 0.5)
        }
        var peak: Float = 0
        if total > 0 {
            // The 99.99th percentile, so single hot pixels don't set the peak.
            let target = UInt64((Double(total) * 0.9999).rounded(.up))
            var cumulative: UInt64 = 0
            for bin in 0..<bins {
                cumulative += UInt64(counts[bin])
                if cumulative >= target {
                    peak = Float(bin + 1) / Float(bins)
                    break
                }
            }
        }
        let average = total > 0 ? Float(weighted / Double(total) / Double(bins)) : 0
        let (sampleCount, framePeak) = (total, peak)
        state.withLock { state in
            guard state.generation == sample.generation, sampleCount > 0 else { return }
            if !state.hasValue || abs(average - state.smoothedAverage) > 0.08 {
                // First frame or a scene change: take the new frame as it is.
                PictureProcessor.logger.debug(
                    "Peak detection: new scene at \(ToneMapping.pqToNits(framePeak), format: .fixed(precision: 0)) nits, average PQ \(average, format: .fixed(precision: 3))")
                state.smoothedPeak = framePeak
                state.smoothedAverage = average
                state.hasValue = true
                return
            }
            // Rise quickly so highlights don't clip; fall slowly so the picture doesn't pump.
            let rate: Float = framePeak > state.smoothedPeak ? 0.25 : 0.04
            state.smoothedPeak += (framePeak - state.smoothedPeak) * rate
            state.smoothedAverage += (average - state.smoothedAverage) * 0.04
        }
    }
}

// MARK: - Pass Timing

/// Per-pass GPU timestamps through counter sample buffers sampled at encoder boundaries.
/// Sendable: free buffers and calibration each have their own lock; neither is taken holding the other.
final class PassTimer: @unchecked Sendable {
    /// Sendable: `names` is filled while encoding on the render thread, then read only by the
    /// completion handler once the command buffer has finished.
    final class Frame: @unchecked Sendable {
        let buffer: MTLCounterSampleBuffer
        var names: [String] = []
        let capacity: Int

        init(buffer: MTLCounterSampleBuffer, capacity: Int) {
            self.buffer = buffer
            self.capacity = capacity
        }
    }

    let device: MTLDevice
    let free = OSAllocatedUnfairLock(initialState: [MTLCounterSampleBuffer]())
    let calibration = OSAllocatedUnfairLock(initialState: Calibration())
    let counterSet: MTLCounterSet
    static let passes = 16

    struct Calibration {
        var cpu: MTLTimestamp = 0
        var gpu: MTLTimestamp = 0
        /// Nanoseconds per GPU tick.
        var scale = 1.0
        var lastUpdate = 0.0
    }

    init?(device: MTLDevice) {
        guard device.supportsCounterSampling(.atStageBoundary),
              let counterSet = device.counterSets?.first(where: {
                  $0.name == MTLCommonCounterSet.timestamp.rawValue
              })
        else { return nil }
        self.device = device
        self.counterSet = counterSet
        let (cpu, gpu) = device.sampleTimestamps()
        calibration.withLock {
            $0.cpu = cpu
            $0.gpu = gpu
            $0.lastUpdate = CACurrentMediaTime()
        }
    }

    func begin() -> Frame? {
        let reused = free.withLock { $0.popLast() }
        if let reused { return Frame(buffer: reused, capacity: Self.passes) }
        let descriptor = MTLCounterSampleBufferDescriptor()
        descriptor.counterSet = counterSet
        descriptor.sampleCount = Self.passes * 2
        descriptor.storageMode = .shared
        guard let buffer = try? device.makeCounterSampleBuffer(descriptor: descriptor) else { return nil }
        return Frame(buffer: buffer, capacity: Self.passes)
    }

    func resolve(_ frame: Frame) -> [VideoPassTiming]? {
        defer { free.withLock { $0.append(frame.buffer) } }
        guard !frame.names.isEmpty,
              let data = try? frame.buffer.resolveCounterRange(0..<(frame.names.count * 2))
        else { return nil }
        let scale = updatedScale()
        return data.withUnsafeBytes { raw -> [VideoPassTiming] in
            let samples = raw.bindMemory(to: MTLCounterResultTimestamp.self)
            return frame.names.enumerated().compactMap { index, name in
                let start = samples[index * 2].timestamp
                let end = samples[index * 2 + 1].timestamp
                guard start != UInt64.max, end != UInt64.max, end >= start else { return nil }
                return VideoPassTiming(name: name, milliseconds: Double(end - start) * scale / 1_000_000)
            }
        }
    }

    /// Nanoseconds per GPU tick, recalibrated against the CPU clock every few seconds.
    func updatedScale() -> Double {
        let now = CACurrentMediaTime()
        let stale = calibration.withLock { now - $0.lastUpdate > 2 }
        guard stale else { return calibration.withLock { $0.scale } }
        let (cpu, gpu) = device.sampleTimestamps()
        return calibration.withLock { state in
            // Metal reports the CPU side of the pair in nanoseconds.
            if gpu > state.gpu, cpu > state.cpu {
                state.scale = Double(cpu - state.cpu) / Double(gpu - state.gpu)
            }
            state.cpu = cpu
            state.gpu = gpu
            state.lastUpdate = now
            return state.scale
        }
    }
}

extension Optional where Wrapped == PassTimer.Frame {
    /// A compute encoder that samples timestamps around itself when timing is available.
    func makeEncoder(_ commandBuffer: MTLCommandBuffer, name: String) -> MTLComputeCommandEncoder? {
        guard let frame = self, frame.names.count < frame.capacity else {
            return commandBuffer.makeComputeCommandEncoder()
        }
        let descriptor = MTLComputePassDescriptor()
        let attachment = descriptor.sampleBufferAttachments[0]!
        attachment.sampleBuffer = frame.buffer
        attachment.startOfEncoderSampleIndex = frame.names.count * 2
        attachment.endOfEncoderSampleIndex = frame.names.count * 2 + 1
        frame.names.append(name)
        return commandBuffer.makeComputeCommandEncoder(descriptor: descriptor)
    }
}
