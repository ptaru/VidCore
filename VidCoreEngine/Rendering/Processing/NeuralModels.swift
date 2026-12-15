// CoreML / ANE neural upscaler loader and runner; discovers bundled `.mlmodelc` models and
// user drop-in models in `Application Support/VidCore/Models/`.

import Accelerate
@preconcurrency import CoreML
import CoreVideo
import Foundation
@preconcurrency import Metal
import os
import QuartzCore

/// Runs a CoreML FP16 luma/RGB upscaler off the render thread (input `[1, H, W]` or `[3, H, W]`;
/// output `[4, H, W]` before depth-to-space, or direct scaled). Predictions write into
/// IOSurface outputs; the draw encodes depth-to-space in its own buffer and waits only on the
/// prediction, never alternating with fallback frames. `prefetch` starts the next frame queued.
/// A secondary GPU instance takes waiting predictions while the first is busy (`wantsSecondary`
/// once its time nears the frame duration); stale predictions are dropped only while draws leave
/// GPU room (`recordRender`), otherwise the first instance keeps every frame.
/// Sendable: jobs, pending queue, governor counters, `generation`, model state and `offline` are
/// under `lock`; `result` and pipelines belong to the render thread (`doubledLuma`, `flush`).
final class NeuralModelRunner: @unchecked Sendable {
    static let logger = Logger(subsystem: "VidCore", category: "NeuralModels")
    /// The frame being drawn, the three queued next, and one a submitted draw still reads.
    private static let jobLimit = 5
    /// Offline, draws in flight (export keeps several) and the frames read ahead each hold one.
    private static let offlineJobLimit = 9
    /// The longest an offline draw waits for one prediction before failing.
    private static let offlineWaitLimit: Double = 120
    /// The draws' share of each frame interval above which the GPU instance stops taking
    /// predictions, and below which it may again.
    private static let secondaryOffShare = 0.6
    private static let secondaryOnShare = 0.4
    /// How long a draw waits for its prediction before drawing without it.
    private static let waitLimit: DispatchTimeInterval = .milliseconds(250)

    /// Static characteristics inferred from a CoreML model's input/output tensor shapes.
    struct Spec: Hashable, Sendable {
        let isRGB: Bool
        let scale: Int
        let isStateful: Bool
        var isUpscaler: Bool { scale > 1 }
    }

    enum Channels: Hashable {
        /// `[1, H, W]` luma plane.
        case luma
        /// `[3, H, W]` planar RGB.
        case rgb
    }

    enum Layout: Hashable {
        /// `[4, H, W]`: the four sub-pixel planes of each 2x2 output block.
        case depthToSpace
        /// `[1, sH, sW]` (luma) or `[3, sH, sW]` (RGB).
        case direct
    }

    struct Shape: Hashable {
        var size, modelSize: SIMD2<Int>
        var channels: Channels
        var scale: Int
        var layout: Layout
        var inputName, outputName: String
        var inputRank, outputRank: Int
        var backsOutput: Bool
    }

    fileprivate enum State { case idle, running, ready, failed }

    /// IOSurface-backed input and output for one prediction, reused across frames.
    /// Sendable: the mutable fields (state, holds, source, sequence, lastUse, done) are
    /// read and written under the runner's `lock`; the arrays and textures are fixed.
    final class Job: @unchecked Sendable {
        fileprivate let shape: Shape
        fileprivate let inputArray: MLMultiArray
        fileprivate let inputTexture: MTLTexture
        fileprivate let outputArray: MLMultiArray
        let outputTexture: MTLTexture
        /// Keeps the textures' IOSurfaces alive.
        private let backing: [AnyObject]

        // Guarded by the runner's lock.
        var source: CVPixelBuffer?
        var modelKey = ""
        fileprivate var state = State.idle
        /// Submitted draws that still read `outputTexture`.
        var holds = 0
        var lastUse: UInt64 = 0
        /// Order the prediction started in, so a draw can drop older ones still waiting.
        var sequence: UInt64 = 0
        var done = DispatchGroup()
        /// The runner's `generation` when the prediction started.
        var generation: UInt64 = 0

        fileprivate init(shape: Shape, inputArray: MLMultiArray, inputTexture: MTLTexture,
             outputArray: MLMultiArray, outputTexture: MTLTexture, backing: [AnyObject]) {
            self.shape = shape
            self.inputArray = inputArray
            self.inputTexture = inputTexture
            self.outputArray = outputArray
            self.outputTexture = outputTexture
            self.backing = backing
        }
    }

    private let device: MTLDevice
    private let copyQueue: MTLCommandQueue?
    /// One per instance, so the two predict at the same time.
    private let engineQueues = [
        DispatchQueue(label: "VidCore.NeuralModelRunner.primary", qos: .userInteractive),
        DispatchQueue(label: "VidCore.NeuralModelRunner.secondary", qos: .userInteractive),
    ]
    private var textureCache: CVMetalTextureCache?
    private var copyPipeline: MTLComputePipelineState?
    private var depthToSpacePipeline: MTLComputePipelineState?
    private var copyRGBPipeline: MTLComputePipelineState?
    private var planarToRGBPipeline: MTLComputePipelineState?
    private let lock = NSLock()
    private var jobs: [Job] = []
    /// Copied inputs waiting for an instance, oldest first.
    private var pending: [(job: Job, group: DispatchGroup, models: [MLModel])] = []
    private var engineBusy = [false, false]
    /// Smoothed share of each frame interval the draws take on the GPU.
    private var renderShare = 0.0
    private var secondaryAllowed = true
    private var secondaryWanted = false
    private var engineCounts = [0, 0]
    private var sequence: UInt64 = 0
    /// Smoothed seconds per prediction on the first instance and on either.
    private var firstInstanceTime = 0.0
    private var firstInstanceSamples = 0
    private var engineTimes = [0.0, 0.0]
    /// Model instances and sizes that have predicted at least once; a cold first prediction
    /// (e.g. an un-warmed enumerated size) is left out of `engineTimes` and the governor timings.
    private var warmPredictions: Set<String> = []
    /// How long before a frame is due its prediction has to start, with a margin for the
    /// input copy and scheduling.
    private var predictionLatency: Double { engineTimes.max()! + 0.002 }
    private var uses: UInt64 = 0
    private var lastError: (modelKey: String, message: String)?
    /// Per-model CoreML state for stateful video models (macOS 15+), reset on `flush` or model change.
    private var modelStateKey = ""
    private var modelState: AnyObject?
    /// Bumped by `flush` at every timeline discontinuity. Earlier predictions are never drawn,
    /// never run once dequeued and never touch a later generation's model state, so stateful
    /// models only see one continuous run of frames in start order.
    private var generation: UInt64 = 0
    private var modelStateGeneration: UInt64 = 0
    /// Offline rendering (export): draws wait for every prediction (cancellably) rather than
    /// drawing without it after `waitLimit`.
    var offline: Bool {
        get { locked { isOffline } }
        set { locked { isOffline = newValue } }
    }
    private var isOffline = false
    /// Depth-to-space / planar-to-RGBA output, written by the draws on the render thread.
    private var result: MTLTexture?

    private static let helperMSL = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void copyLumaToF16(texture2d<float, access::read> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        uint2 c = min(gid, uint2(src.get_width() - 1, src.get_height() - 1));
        dst.write(float4(src.read(c).r, 0.0, 0.0, 1.0), gid);
    }
    // `src` is mW x 4*mH: the four sub-pixel planes of the model output, stacked.
    kernel void depthToSpace2x(texture2d<half, access::read> src [[texture(0)]],
                               texture2d<half, access::write> dst [[texture(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        uint height = src.get_height() / 4;
        uint sub = ((gid.y & 1u) << 1) | (gid.x & 1u);
        half v = src.read(uint2(gid.x >> 1, sub * height + (gid.y >> 1))).r;
        dst.write(half4(clamp(v, 0.0h, 1.0h), 0.0h, 0.0h, 1.0h), gid);
    }
    // `src` is W x H rgba16Float; `dst` is mW x 3*mH r16Float (planar R, G, B; bilinearly resized when mW/mH != W/H).
    kernel void copyRGBAToPlanarF16(texture2d<half, access::sample> src [[texture(0)]],
                                    texture2d<half, access::write> dst [[texture(1)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        uint mw = dst.get_width();
        uint mh = dst.get_height() / 3;
        if (gid.x >= mw || gid.y >= mh) return;
        constexpr sampler linearSampler(coord::normalized, filter::linear, address::clamp_to_edge);
        float2 uv = (float2(gid) + 0.5f) / float2(float(mw), float(mh));
        half4 c = src.sample(linearSampler, uv);
        dst.write(half4(c.r, 0.0h, 0.0h, 1.0h), uint2(gid.x, gid.y));
        dst.write(half4(c.g, 0.0h, 0.0h, 1.0h), uint2(gid.x, mh + gid.y));
        dst.write(half4(c.b, 0.0h, 0.0h, 1.0h), uint2(gid.x, 2u * mh + gid.y));
    }
    // `src` is outW x 3*outH r16Float (planar R, G, B); `dst` is s*W x s*H rgba16Float (bilinearly resized if needed).
    kernel void copyPlanarF16ToRGBA(texture2d<half, access::sample> src [[texture(0)]],
                                    texture2d<half, access::write> dst [[texture(1)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        uint dw = dst.get_width();
        uint dh = dst.get_height();
        if (gid.x >= dw || gid.y >= dh) return;
        constexpr sampler linearSampler(coord::normalized, filter::linear, address::clamp_to_edge);
        float u = (float(gid.x) + 0.5f) / float(dw);
        float v = (float(gid.y) + 0.5f) / float(dh);
        float halfTexel = 0.5f / float(src.get_height());
        float third = 1.0f / 3.0f;
        float vR = clamp(v * third, halfTexel, third - halfTexel);
        float vG = clamp(third + v * third, third + halfTexel, 2.0f * third - halfTexel);
        float vB = clamp(2.0f * third + v * third, 2.0f * third + halfTexel, 1.0f - halfTexel);
        half r = clamp(src.sample(linearSampler, float2(u, vR)).r, 0.0h, 1.0h);
        half g = clamp(src.sample(linearSampler, float2(u, vG)).r, 0.0h, 1.0h);
        half b = clamp(src.sample(linearSampler, float2(u, vB)).r, 0.0h, 1.0h);
        dst.write(half4(r, g, b, 1.0h), gid);
    }
    """

    init(device: MTLDevice) {
        self.device = device
        copyQueue = device.makeCommandQueue()
        copyQueue?.label = "Neural Luma Copy"
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        if let library = try? device.makeLibrary(source: Self.helperMSL, options: nil) {
            copyPipeline = device.computePipeline("copyLumaToF16", in: library)
            depthToSpacePipeline = device.computePipeline("depthToSpace2x", in: library)
            copyRGBPipeline = device.computePipeline("copyRGBAToPlanarF16", in: library)
            planarToRGBPipeline = device.computePipeline("copyPlanarF16ToRGBA", in: library)
        }
    }

    /// Why the runner can't drive `model`, or nil: it needs one multi-array input (luma
    /// `[1?, H, W]` or planar RGB `[3, H, W]`) and one matching multi-array output.
    static func incompatibility(of model: MLModel) -> String? {
        let description = model.modelDescription
        let inEntry = description.inputDescriptionsByName["input"].map { ("input", $0) }
            ?? description.inputDescriptionsByName.first { $0.value.multiArrayConstraint != nil }
        let outEntry = description.outputDescriptionsByName["output"].map { ("output", $0) }
            ?? description.outputDescriptionsByName.first { $0.value.multiArrayConstraint != nil }
        guard let (inputName, inDesc) = inEntry, let input = inDesc.multiArrayConstraint,
              let (outputName, outDesc) = outEntry, let output = outDesc.multiArrayConstraint
        else { return "it needs a multi-array input and output." }

        guard input.dataType == .float16 || input.dataType == .float32 else {
            return "its input \(inputName) uses an unsupported data type."
        }
        guard output.dataType == .float16 || output.dataType == .float32 else {
            return "its output \(outputName) uses an unsupported data type."
        }
        let inDims = input.shape.map(\.intValue)
        if !inDims.isEmpty {
            guard (2...4).contains(inDims.count) else { return "its input \(inputName) has rank \(inDims.count); rank 2 to 4 is needed." }
            if inDims.count == 4, inDims[0] > 1 { return "its input \(inputName) has batch size \(inDims[0]); batch size 1 is needed." }
            if inDims.count >= 3, inDims[inDims.count - 3] != 1, inDims[inDims.count - 3] != 3 {
                return "its input \(inputName) has \(inDims[inDims.count - 3]) channels; 1 (luma) or 3 (RGB) are needed."
            }
            if inDims.count >= 2, (inDims[inDims.count - 2] > 0 && inDims[inDims.count - 2] < 16) || (inDims[inDims.count - 1] > 0 && inDims[inDims.count - 1] < 16) {
                return "its fixed input size \(inDims[inDims.count - 1])×\(inDims[inDims.count - 2]) is too small."
            }
        }
        let outDims = output.shape.map(\.intValue)
        if !outDims.isEmpty {
            guard (2...4).contains(outDims.count) else { return "its output \(outputName) has rank \(outDims.count); rank 2 to 4 is needed." }
            if outDims.count == 4, outDims[0] > 1 { return "its output \(outputName) has batch size \(outDims[0]); batch size 1 is needed." }
        }
        guard let shape = shape(for: model, size: SIMD2(256, 256)) else {
            return "its input or output tensor shape is not supported."
        }
        if !outDims.isEmpty, outDims.count >= 3 {
            let channels = outDims[outDims.count - 3]
            let expected = switch (shape.channels, shape.layout) {
            case (.luma, .depthToSpace): 4
            case (.luma, .direct): 1
            case (.rgb, _): 3
            }
            if channels != expected { return "its output \(shape.outputName) has \(channels) channels; \(expected) are needed." }
        }
        if inDims.count >= 2, outDims.count >= 2 {
            let (inH, inW) = (inDims[inDims.count - 2], inDims[inDims.count - 1])
            let (outH, outW) = (outDims[outDims.count - 2], outDims[outDims.count - 1])
            if inH > 0, inW > 0, outH > 0, outW > 0 {
                if shape.layout == .depthToSpace, (outH != inH || outW != inW) {
                    return "its depth-to-space output size \(outW)×\(outH) does not match input \(inW)×\(inH)."
                } else if shape.layout == .direct, (outH % inH != 0 || outW % inW != 0 || outH / inH != outW / inW || !(1...4).contains(outH / inH)) {
                    return "its output size \(outW)×\(outH) is not a 1×–4× integer scale of \(inW)×\(inH)."
                }
            }
        }
        let required = description.inputDescriptionsByName.filter { !$0.value.isOptional }.map(\.key)
        if required.count > 1 { return "it needs inputs besides \(shape.inputName): \(required.sorted().joined(separator: ", "))." }
        if shape.modelSize.x * shape.modelSize.y * shape.scale * shape.scale > 7680 * 4320 * 4 {
            return "its fixed input size \(shape.modelSize.x)×\(shape.modelSize.y) is too large."
        }
        return nil
    }

    /// Infers channel layout, spatial scale factor (`1` for filters, `2...4` for upscalers),
    /// and whether the model declares persistent CoreML `MLState` buffers.
    static func spec(for model: MLModel) -> Spec {
        let s = shape(for: model, size: SIMD2(256, 256))
        let stateful: Bool
        if #available(macOS 15.0, *) {
            stateful = !model.modelDescription.stateDescriptionsByName.isEmpty
        } else {
            stateful = false
        }
        return Spec(isRGB: s?.channels == .rgb, scale: s?.scale ?? 2, isStateful: stateful)
    }

    /// Starts upscaling `source` so a later draw finds it ready; `luma` is the decoded plane,
    /// `keepAlive` holds its backing until the GPU reads it, `secondary` is an optional GPU
    /// instance. Frames due at host time `deadline` sooner than a prediction takes are skipped:
    /// the presenter skips them too when behind, and the frames drawn instead need the time.
    func prefetch(
        source: CVPixelBuffer, luma: MTLTexture, keepAlive: AnyObject?,
        model: MLModel, secondary: MLModel?, modelKey: String,
        prepareInput: ((MTLCommandBuffer) -> Void)? = nil, deadline: Double = .infinity
    ) {
        guard deadline - CACurrentMediaTime() > locked({ predictionLatency }) else { return }
        _ = start(source: source, luma: luma, keepAlive: keepAlive, models: [model] + [secondary].compactMap { $0 }, modelKey: modelKey, prepareInput: prepareInput)
    }

    /// Whether a GPU instance could help with frames `frameDuration` apart: the first takes too
    /// long or frames come fast enough that it might. Stays wanted until `flush` (no reload).
    func wantsSecondary(frameDuration: Double) -> Bool {
        locked {
            // Above 45 fps, load it straight away: it takes a moment to load, and it only
            // takes predictions while the first instance is busy, so it costs nothing idle.
            let measuredSlow = firstInstanceSamples >= 4 && firstInstanceTime > 0.85 * frameDuration
            if !secondaryWanted, frameDuration > 0, measuredSlow || frameDuration < 1.0 / 45 {
                secondaryWanted = true
                Self.logger.info("Neural GPU instance wanted: \(Int(self.firstInstanceTime * 1000)) ms per prediction, \(Int(frameDuration * 1000)) ms per frame")
            }
            return secondaryWanted && secondaryAllowed
        }
    }

    /// Records a draw's GPU time against the frame interval, for the GPU instance's governor.
    func recordRender(gpuTime: Double, budget: Double) {
        guard budget > 0 else { return }
        locked {
            renderShare += (gpuTime / budget - renderShare) * 0.1
            if secondaryAllowed, renderShare > Self.secondaryOffShare {
                secondaryAllowed = false
                Self.logger.info("Neural GPU instance paused: draws take \(Int(self.renderShare * 100))% of the frame interval")
            } else if !secondaryAllowed, renderShare < Self.secondaryOnShare {
                secondaryAllowed = true
            }
        }
    }

    /// The upscaled luma of `source` as an `r16Float` texture for a draw encoded into
    /// `commandBuffer`, or `nil` to draw without it.
    func doubledLuma(
        source: CVPixelBuffer, luma: MTLTexture, keepAlive: AnyObject?,
        model: MLModel, secondary: MLModel?, modelKey: String, into commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        guard let job = awaitJob(
            source: source, input: luma, keepAlive: keepAlive,
            model: model, secondary: secondary, modelKey: modelKey,
            prepareInput: nil, into: commandBuffer)
        else { return nil }
        switch job.shape.layout {
        case .direct:
            if job.shape.modelSize == job.shape.size { return job.outputTexture }
            return encodeResult(from: job.outputTexture, size: job.shape.size &* job.shape.scale, format: .r16Float,
                                pipeline: copyPipeline, label: "Neural Luma Crop", into: commandBuffer)
        case .depthToSpace:
            return encodeResult(
                from: job.outputTexture, size: job.shape.size &* job.shape.scale, format: .r16Float,
                pipeline: depthToSpacePipeline, label: "Neural Depth-To-Space", into: commandBuffer)
        }
    }

    /// Upscales `rgb` (`rgba16Float`) with a 3-channel model into `commandBuffer`, or nil on
    /// failure. `prepareInput` is encoded on the internal copy buffer before reading `rgb` so an
    /// upstream conversion completes before prediction.
    func upscaledRGB(
        source: CVPixelBuffer, rgb: MTLTexture, keepAlive: AnyObject?,
        model: MLModel, secondary: MLModel?, modelKey: String,
        prepareInput: ((MTLCommandBuffer) -> Void)? = nil,
        into commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        guard let job = awaitJob(
            source: source, input: rgb, keepAlive: keepAlive,
            model: model, secondary: secondary, modelKey: modelKey,
            prepareInput: prepareInput, into: commandBuffer)
        else { return nil }
        return encodeResult(
            from: job.outputTexture, size: job.shape.size &* job.shape.scale, format: .rgba16Float,
            pipeline: planarToRGBPipeline, label: "Neural Planar To RGBA", into: commandBuffer)
    }

    func awaitJob(
        source: CVPixelBuffer, input: MTLTexture, keepAlive: AnyObject?,
        model: MLModel, secondary: MLModel?, modelKey: String,
        prepareInput: ((MTLCommandBuffer) -> Void)?, into commandBuffer: MTLCommandBuffer
    ) -> Job? {
        let models = [model] + [secondary].compactMap { $0 }
        guard let job = start(source: source, luma: input, keepAlive: keepAlive, models: models,
                              modelKey: modelKey, prepareInput: prepareInput)
        else { return nil }
        let (group, offline, jobGeneration) = locked { () -> (DispatchGroup, Bool, UInt64) in
            cancelPending(before: job)
            return (job.done, isOffline, job.generation)
        }
        if offline {
            // No deadline, but cancellation of the export's task still stops the wait.
            let deadline = CACurrentMediaTime() + Self.offlineWaitLimit
            while group.wait(timeout: .now() + .milliseconds(20)) == .timedOut {
                if Task.isCancelled {
                    locked { if jobGeneration == generation { lastError = (modelKey, "Cancelled") } }
                    return nil
                }
                if CACurrentMediaTime() > deadline {
                    locked { if jobGeneration == generation { lastError = (modelKey, "Prediction timed out") } }
                    Self.logger.error("Neural prediction did not finish in \(Int(Self.offlineWaitLimit)) s")
                    return nil
                }
            }
        } else if group.wait(timeout: .now() + Self.waitLimit) == .timedOut {
            let message = "Prediction timed out"
            locked { if jobGeneration == generation { lastError = (modelKey, message) } }
            Self.logger.error("Neural prediction did not finish in time; drawing without it")
            return nil
        }
        let ready = locked { () -> Bool in
            guard job.state == .ready, job.source === source, job.modelKey == modelKey,
                  job.generation == jobGeneration, jobGeneration == generation else { return false }
            uses &+= 1; job.lastUse = uses; job.holds += 1
            return true
        }
        guard ready else { return nil }
        commandBuffer.addCompletedHandler { [weak self] _ in self?.locked { job.holds -= 1 } }
        return job
    }

    private func encodeResult(
        from source: MTLTexture, size: SIMD2<Int>, format: MTLPixelFormat,
        pipeline: MTLComputePipelineState?, label: String, into commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        if result.map({ $0.width != size.x || $0.height != size.y || $0.pixelFormat != format }) ?? true {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: size.x, height: size.y, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            result = device.makeTexture(descriptor: descriptor)
        }
        guard let result, let pipeline, let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }
        encoder.label = label
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(result, index: 1)
        Self.dispatch(encoder, size: size)
        encoder.endEncoding()
        return result
    }

    /// Smoothed CoreML prediction time in milliseconds (`0` before the first prediction).
    var predictionMilliseconds: Double {
        locked { (engineTimes.max() ?? 0) * 1000 }
    }

    /// Last prediction error for `modelKey`, cleared once a prediction succeeds or on `flush`.
    func error(for modelKey: String) -> String? {
        locked { lastError?.modelKey == modelKey ? lastError?.message : nil }
    }

    func flush() {
        locked {
            generation &+= 1
            // Waiting predictions belong to the old timeline: fail them now rather than let
            // them advance the next generation's state.
            for entry in pending {
                entry.job.state = .failed
                entry.group.leave()
            }
            pending.removeAll()
            jobs.removeAll { $0.state != .running && $0.holds == 0 }
            result = nil; modelState = nil; modelStateKey = ""
            lastError = nil; secondaryWanted = false; firstInstanceSamples = 0; engineTimes = [0, 0]
        }
    }

    // MARK: - Predictions

    /// Called with the lock held: drops predictions still waiting for frames older than
    /// `job`'s, which the presenter skipped.
    private func cancelPending(before job: Job) {
        let stale = pending.filter { $0.job.sequence < job.sequence }
        guard !stale.isEmpty else { return }
        pending.removeAll { $0.job.sequence < job.sequence }
        for entry in stale {
            entry.job.state = .failed
            entry.group.leave()
        }
    }

    /// The job for `source`, starting a prediction for it unless one is running or done.
    private func start(
        source: CVPixelBuffer, luma: MTLTexture, keepAlive: AnyObject?, models: [MLModel], modelKey: String,
        prepareInput: ((MTLCommandBuffer) -> Void)? = nil
    ) -> Job? {
        let size = SIMD2(luma.width, luma.height)
        guard size.x >= 16, size.y >= 16, size.x <= 3840, size.y <= 2160,
              let model = models.first, let shape = Self.shape(for: model, size: size),
              let inputCopyPipeline = shape.channels == .rgb ? copyRGBPipeline : copyPipeline,
              let copyQueue
        else { return nil }

        let claimed = locked { () -> (job: Job, isNew: Bool)? in
            uses &+= 1
            if let existing = jobs.first(where: {
                $0.source === source && $0.modelKey == modelKey && $0.generation == generation
                    && ($0.state == .running || $0.state == .ready)
            }) {
                existing.lastUse = uses
                return (existing, false)
            }
            let isFree = { (job: Job) in job.state != .running && job.holds == 0 }
            jobs.removeAll { $0.shape != shape && isFree($0) }
            let job: Job
            if let reused = jobs.filter({ $0.shape == shape && isFree($0) }).min(by: { $0.lastUse < $1.lastUse }) {
                job = reused
            } else if jobs.count < (isOffline ? Self.offlineJobLimit : Self.jobLimit), let created = makeJob(shape) {
                jobs.append(created)
                job = created
            } else {
                lastError = (modelKey, "No prediction buffer was free")
                return nil
            }
            job.source = source
            job.modelKey = modelKey
            job.state = .running
            job.lastUse = uses
            sequence &+= 1
            job.sequence = sequence
            job.generation = generation
            job.done = DispatchGroup()
            job.done.enter()
            return (job, true)
        }
        guard let (job, isNew) = claimed else { return nil }
        guard isNew else { return job }
        let group = locked { job.done }

        guard let commandBuffer = copyQueue.makeCommandBuffer() else {
            finish(job, group: group, succeeded: false)
            return job
        }
        prepareInput?(commandBuffer)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            finish(job, group: group, succeeded: false)
            return job
        }
        encoder.label = shape.channels == .rgb ? "Neural RGB Copy" : "Neural Luma Copy"
        encoder.setComputePipelineState(inputCopyPipeline)
        encoder.setTexture(luma, index: 0)
        encoder.setTexture(job.inputTexture, index: 1)
        Self.dispatch(encoder, size: shape.modelSize)
        encoder.endEncoding()
        commandBuffer.retain(untilCompleted: keepAlive as Any)
        commandBuffer.addCompletedHandler { [weak self] buffer in
            guard let self else {
                group.leave()
                return
            }
            guard buffer.status == .completed else {
                self.finish(job, group: group, succeeded: false)
                return
            }
            let current = self.locked { () -> Bool in
                // A flush since the copy started: the job belongs to an old timeline.
                guard job.generation == self.generation else { return false }
                self.pending.append((job, group, models))
                return true
            }
            guard current else {
                self.finish(job, group: group, succeeded: false)
                return
            }
            self.schedule()
        }
        commandBuffer.commit()
        return job
    }

    /// Hands waiting inputs to free instances: the first whenever it is free, the GPU one
    /// only while the first is busy and the governor allows it.
    private func schedule() {
        let starts = locked { () -> [(Int, Job, DispatchGroup, MLModel)] in
            var starts: [(Int, Job, DispatchGroup, MLModel)] = []
            while let next = pending.first {
                let engine: Int
                let isStateful: Bool
                if #available(macOS 15.0, *) {
                    isStateful = !next.models[0].modelDescription.stateDescriptionsByName.isEmpty
                } else {
                    isStateful = false
                }
                if !engineBusy[0] {
                    engine = 0
                } else {
                    guard !isStateful, next.models.count > 1, secondaryAllowed, !engineBusy[1] else { break }
                    engine = 1
                }
                pending.removeFirst()
                engineBusy[engine] = true
                engineCounts[engine] += 1
                if (engineCounts[0] + engineCounts[1]) % 240 == 0 {
                    Self.logger.debug("Neural predictions: \(self.engineCounts[0]) first instance, \(self.engineCounts[1]) GPU")
                }
                starts.append((engine, next.job, next.group, next.models[engine]))
            }
            return starts
        }
        for (engine, job, group, model) in starts {
            engineQueues[engine].async {
                let start = DispatchTime.now().uptimeNanoseconds
                self.predict(job, group: group, model: model)
                let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                let warmKey = Self.warmKey(model, job.shape.modelSize)
                let warmedAtLoad = Self.isWarmedUp(model, size: job.shape.modelSize)
                self.locked {
                    self.engineBusy[engine] = false
                    if self.warmPredictions.count > 64 { self.warmPredictions.removeAll() }
                    let isFirst = self.warmPredictions.insert(warmKey).inserted
                    // A cold first prediction says nothing about steady-state cost.
                    if isFirst && !warmedAtLoad { return }
                    let previous = self.engineTimes[engine]
                    self.engineTimes[engine] = previous == 0 ? seconds : previous + (seconds - previous) * 0.1
                    if engine == 0 {
                        self.firstInstanceSamples += 1
                        self.firstInstanceTime = self.firstInstanceSamples == 1
                            ? seconds : self.firstInstanceTime + (seconds - self.firstInstanceTime) * 0.1
                    }
                }
                self.schedule()
            }
        }
    }

    private func predict(_ job: Job, group: DispatchGroup, model: MLModel) {
        var succeeded = false
        autoreleasepool {
            do {
                let provider = try MLDictionaryFeatureProvider(
                    dictionary: [job.shape.inputName: MLFeatureValue(multiArray: job.inputArray)])
                let result: MLFeatureProvider
                let options = MLPredictionOptions()
                if job.shape.backsOutput {
                    options.outputBackings = [job.shape.outputName: job.outputArray]
                }
                if #available(macOS 15.0, *), !model.modelDescription.stateDescriptionsByName.isEmpty {
                    // The state of the job's own generation; a job from before a flush
                    // must not create or advance the new generation's state.
                    let state: MLState? = locked {
                        guard job.generation == generation else { return nil }
                        if modelStateKey == job.modelKey, modelStateGeneration == generation,
                           let existing = modelState as? MLState {
                            return existing
                        }
                        let created = model.makeState()
                        modelState = created
                        modelStateKey = job.modelKey
                        modelStateGeneration = generation
                        return created
                    }
                    guard let state else { throw CancellationError() }
                    result = try model.prediction(from: provider, using: state, options: options)
                } else if job.shape.backsOutput {
                    result = try model.prediction(from: provider, options: options)
                } else {
                    result = try model.prediction(from: provider)
                }
                guard let output = result.featureValue(for: job.shape.outputName)?.multiArrayValue else {
                    throw CocoaError(.coderValueNotFound)
                }
                if output !== job.outputArray {
                    try Self.copy(output, into: job.outputArray)
                }
                succeeded = true
            } catch is CancellationError {
                // Superseded by a flush; not an error.
            } catch {
                let message = error.localizedDescription
                locked { if job.generation == generation { lastError = (job.modelKey, message) } }
                Self.logger.error("Neural prediction failed: \(message, privacy: .public)")
            }
        }
        if succeeded {
            locked {
                if job.generation == generation, lastError?.modelKey == job.modelKey { lastError = nil }
            }
        }
        finish(job, group: group, succeeded: succeeded)
    }

    private func finish(_ job: Job, group: DispatchGroup, succeeded: Bool) {
        locked { job.state = (succeeded && job.generation == generation) ? .ready : .failed }
        group.leave()
    }

    // MARK: - Buffers

    static func shape(for model: MLModel, size: SIMD2<Int>) -> Shape? {
        let description = model.modelDescription
        let inEntry = description.inputDescriptionsByName["input"].map { ("input", $0) }
            ?? description.inputDescriptionsByName.first { $0.value.multiArrayConstraint != nil }
        let outEntry = description.outputDescriptionsByName["output"].map { ("output", $0) }
            ?? description.outputDescriptionsByName.first { $0.value.multiArrayConstraint != nil }
        guard let (inputName, inDesc) = inEntry, let input = inDesc.multiArrayConstraint,
              let (outputName, outDesc) = outEntry, let output = outDesc.multiArrayConstraint,
              input.dataType == .float16 || input.dataType == .float32,
              output.dataType == .float16 || output.dataType == .float32 else { return nil }
        let inDims = input.shape.map(\.intValue)
        let dims = output.shape.map(\.intValue)
        if !inDims.isEmpty {
            guard (2...4).contains(inDims.count) else { return nil }
            if inDims.count == 4, inDims[0] > 1 { return nil }
        }
        if !dims.isEmpty {
            guard (2...4).contains(dims.count) else { return nil }
            if dims.count == 4, dims[0] > 1 { return nil }
        }
        let channels: Channels
        if inDims.count >= 3 {
            switch inDims[inDims.count - 3] {
            case 1: channels = .luma
            case 3: channels = .rgb
            default: return nil
            }
        } else {
            channels = .luma
        }
        let descText = (description.metadata[.description] as? String)?.lowercased() ?? ""
        let layout: Layout
        let scale: Int
        if channels == .luma, (dims.count >= 3 && dims[dims.count - 3] == 4) || (dims.isEmpty && descText.contains("depth-to-space")) {
            layout = .depthToSpace; scale = 2
        } else {
            layout = .direct
            if inDims.count >= 2, dims.count >= 2,
               let inH = inDims.dropLast().last, let inW = inDims.last,
               let outH = dims.dropLast().last, let outW = dims.last,
               inH > 0, inW > 0, outH > 0, outW > 0,
               outH % inH == 0, outW % inW == 0, outH / inH == outW / inW,
               (1...4).contains(outH / inH) {
                scale = outH / inH
            } else {
                scale = (descText.contains("4x") || descText.contains("4×")) ? 4 : (descText.contains("3x") || descText.contains("3×")) ? 3 : 2
            }
        }
        let modelSize: SIMD2<Int>
        if input.shapeConstraint.type == .enumerated {
            let candidates = input.shapeConstraint.enumeratedShapes.compactMap { s -> SIMD2<Int>? in
                let v = s.map(\.intValue); guard v.count >= 2 else { return nil }
                return SIMD2(v[v.count - 1], v[v.count - 2])
            }
            modelSize = candidates.filter { $0.x >= size.x && $0.y >= size.y }.min(by: { $0.x * $0.y < $1.x * $1.y })
                ?? (scale == 1 ? candidates.max(by: { $0.x * $0.y < $1.x * $1.y }) : nil)
                ?? size
        } else if input.shapeConstraint.type == .unspecified,
                  inDims.count >= 2, let inH = inDims.dropLast().last, let inW = inDims.last,
                  inH > 0, inW > 0 {
            modelSize = SIMD2(inW, inH)
        } else {
            modelSize = size
        }
        let produced: [Int] = switch (channels, layout) {
        case (.luma, .depthToSpace): [4, modelSize.y, modelSize.x]
        case (.luma, .direct): [modelSize.y * scale, modelSize.x * scale]
        case (.rgb, _): [3, modelSize.y * scale, modelSize.x * scale]
        }
        let declared = [dims] + output.shapeConstraint.enumeratedShapes.map { $0.map(\.intValue) }
        let backsOutput = output.dataType == .float16 && declared.contains { Array($0.drop { $0 == 1 }) == produced }
        return Shape(size: size, modelSize: modelSize, channels: channels, scale: scale, layout: layout,
                     inputName: inputName, outputName: outputName,
                     inputRank: max(2, input.shape.count), outputRank: max(produced.count, dims.count), backsOutput: backsOutput)
    }

    /// Called with the lock held.
    private func makeJob(_ shape: Shape) -> Job? {
        let (w, h) = (shape.modelSize.x, shape.modelSize.y)
        let inputSize = shape.channels == .rgb ? SIMD2(w, h * 3) : SIMD2(w, h)
        let inputDims = shape.channels == .rgb ? [3, h, w] : [h, w]
        let (outputSize, outputDims): (SIMD2<Int>, [Int]) = switch (shape.channels, shape.layout) {
        case (.luma, .depthToSpace): (SIMD2(w, h * 4), [4, h, w])
        case (.luma, .direct): (SIMD2(w * shape.scale, h * shape.scale), [h * shape.scale, w * shape.scale])
        case (.rgb, _): (SIMD2(w * shape.scale, h * shape.scale * 3), [3, h * shape.scale, w * shape.scale])
        }
        guard let input = makePixelBuffer(width: inputSize.x, height: inputSize.y),
              let output = makePixelBuffer(width: outputSize.x, height: outputSize.y),
              let inputTexture = makeTexture(input),
              let outputTexture = makeTexture(output)
        else { return nil }
        func dims(_ trailing: [Int], rank: Int) -> [NSNumber] {
            (Array(repeating: 1, count: max(0, rank - trailing.count)) + trailing).map { NSNumber(value: $0) }
        }
        return Job(
            shape: shape,
            inputArray: MLMultiArray(pixelBuffer: input, shape: dims(inputDims, rank: shape.inputRank)),
            inputTexture: CVMetalTextureGetTexture(inputTexture)!,
            outputArray: MLMultiArray(pixelBuffer: output, shape: dims(outputDims, rank: shape.outputRank)),
            outputTexture: CVMetalTextureGetTexture(outputTexture)!,
            backing: [input, output, inputTexture, outputTexture])
    }

    private func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_OneComponent16Half,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }

    private func makeTexture(_ buffer: CVPixelBuffer) -> CVMetalTexture? {
        guard let textureCache else { return nil }
        var texture: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, buffer, nil, .r16Float,
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &texture) == kCVReturnSuccess,
            let texture, CVMetalTextureGetTexture(texture) != nil else { return nil }
        return texture
    }

    /// Copies a returned output into the backing, converting FP32 to FP16.
    private static func copy(_ source: MLMultiArray, into destination: MLMultiArray) throws {
        let shape = source.shape.map(\.intValue)
        guard shape.reduce(1, *) == destination.shape.map(\.intValue).reduce(1, *), shape.count >= 2 else {
            throw CocoaError(.coderInvalidValue)
        }
        let destinationShape = destination.shape.map(\.intValue)
        let rows = shape.dropLast().reduce(1, *)
        let width = shape[shape.count - 1]
        guard destinationShape.last == width else { throw CocoaError(.coderInvalidValue) }
        let sourceStrides = source.strides.map(\.intValue)
        let destinationStrides = destination.strides.map(\.intValue)
        // Element offset of row `row` (all but the last dimension, row-major) in an array.
        func offset(_ row: Int, shape: [Int], strides: [Int]) -> Int {
            var remainder = row
            var result = 0
            for axis in stride(from: shape.count - 2, through: 0, by: -1) {
                result += (remainder % shape[axis]) * strides[axis]
                remainder /= shape[axis]
            }
            return result
        }
        guard source.dataType == .float16 || source.dataType == .float32 else { throw CocoaError(.coderInvalidValue) }
        let (isHalf, step) = (source.dataType == .float16, sourceStrides[sourceStrides.count - 1])
        destination.withUnsafeMutableBytes { outBytes, _ in
            source.withUnsafeBytes { inBytes in
                let (out, input) = (outBytes.baseAddress!, inBytes.baseAddress!)
                for row in 0..<rows {
                    let target = out + offset(row, shape: destinationShape, strides: destinationStrides) * 2
                    let s = offset(row, shape: shape, strides: sourceStrides)
                    if isHalf && step == 1 {
                        memcpy(target, input + s * 2, width * 2)
                    } else if isHalf {
                        for x in 0..<width { memcpy(target + x * 2, input + (s + x * step) * 2, 2) }
                    } else if step == 1 {
                        var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: input + s * 4), height: 1, width: vImagePixelCount(width), rowBytes: width * 4)
                        var to = vImage_Buffer(data: target, height: 1, width: vImagePixelCount(width), rowBytes: width * 2)
                        vImageConvert_PlanarFtoPlanar16F(&from, &to, vImage_Flags(kvImageNoFlags))
                    } else {
                        let (values, halves) = (input.assumingMemoryBound(to: Float.self), target.assumingMemoryBound(to: Float16.self))
                        for x in 0..<width { halves[x] = Float16(values[s + x * step]) }
                    }
                }
            }
        }
    }

    private static func dispatch(_ encoder: MTLComputeCommandEncoder, size: SIMD2<Int>) {
        encoder.dispatchThreadgroups(MTLSize(width: (size.x + 15) / 16, height: (size.y + 15) / 16, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try body()
    }
}
