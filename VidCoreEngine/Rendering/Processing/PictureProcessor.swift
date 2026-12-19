// Metal picture-processing chain between decode and final draw. With all options at their
// defaults it encodes nothing and the draw samples decoded planes directly. Otherwise it
// encodes: plane hooks -> convert to R'G'B' float16 (chroma upscaling, deblocking, debanding,
// DV reshape to PQ) -> peak measurement -> main hooks -> scale/MetalFX -> scaled hooks ->
// sharpen. The draw samples the result 1:1 with picture controls/tone mapping/dithering fused.
// Private float16 intermediates are reused each frame: one command queue, in-order frames.

@preconcurrency import CoreML
import CoreVideo
import Foundation
@preconcurrency import Metal
#if canImport(MetalFX)
@preconcurrency import MetalFX
#endif
import QuartzCore
import os

public struct VideoPassTiming: Sendable, Equatable {
    public let name: String
    public let milliseconds: Double
}

struct PictureProcessingStatistics: Sendable {
    var chain = ""
    var frameGPUMilliseconds = 0.0
    var passTimings: [VideoPassTiming] = []
    var measuredPeakNits: Float?
    var qualityReduction = 0
    var failedShaders: [String] = []
    var neuralModelError: String?
    var neuralMilliseconds: Double = 0
}

/// Sendable: `encode`, `flush`, `resetMeasurements` and caches belong to the render thread;
/// completion handlers call only `recordFrame`, touching `shared` (locked) and `neuralRunner`.
final class PictureProcessor: @unchecked Sendable {
    static let logger = Logger(subsystem: "VidCore", category: "Processing")

    struct Input {
        var pixelBuffer: CVPixelBuffer
        /// Plane textures (Y, CbCr or Y, Cb, Cr).
        var planes: [MTLTexture]
        /// What owns the luma texture when planes are the decoded picture as-is. A neural upscaler
        /// reads them before this command buffer runs, so they must not be deinterlaced in it.
        var decodedLumaOwner: AnyObject?
        /// Seconds the frame is shown for at its source rate.
        var frameDuration: Double = 0
        var layout: UInt32
        /// `VIDEO_SIGNAL_*` of the decoded frame.
        var signal: UInt32
        var constantLuminance = false
        var yuvToRgb: simd_float3x3
        var yuvOffset: SIMD3<Float>
        var chromaOffset: SIMD2<Float>
        var sampleScale: Float = 1
        var doviColorParams: Data?
        var doviComponents: Data?
        /// Size in pixels the whole source picture covers when drawn.
        var drawnSize: SIMD2<Int>
        /// Size of the render target, which bounds how far the chain scales.
        var targetSize: SIMD2<Int>
        /// Whether a measured peak would be used: by the draw's tone mapping or the
        /// layer's EDR metadata.
        var usesPeak: Bool
        /// Optional translucent watermark matte to invert over its ROI.
        var watermarkMatte: WatermarkMatte? = nil
    }

    struct Output {
        let texture: MTLTexture
        /// The output's `VIDEO_SIGNAL_*`: Dolby Vision comes out as PQ.
        let signal: UInt32
    }

    let device: MTLDevice
    let library: MTLLibrary
    let userShaders: UserShaderCache
    let neuralModels = NeuralModelCache()
    /// Not lazy: `recordFrame` reaches it from command-buffer completion handlers.
    let neuralRunner: NeuralModelRunner
    /// The model the last primary draw upscaled with, and the decoded size it applied to,
    /// for starting the frames queued after it.
    var neuralPrefetch: (
        model: MLModel, secondary: MLModel?, name: String, size: SIMD2<Int>,
        rgbConvert: ((MTLCommandBuffer, [MTLTexture], MTLTexture) -> Void)?
    )?
    var convertPipelines: [ConvertKey: MTLComputePipelineState] = [:]
    var scalePipelines: [ScaleKey: MTLComputePipelineState] = [:]
    lazy var peakPipeline = device.computePipeline("measurePeak", in: library)
    lazy var jincPipeline = device.computePipeline("scaleJinc", in: library)
    lazy var sharpenPipeline = device.computePipeline("sharpenCAS", in: library)
    lazy var adaptiveSharpenPipeline = device.computePipeline("sharpenAdaptive", in: library)
    lazy var lumaMeanPipeline = device.computePipeline("measureLumaMean", in: library)
    lazy var mergeChromaPipeline = device.computePipeline("mergeChroma", in: library)
    lazy var scalePlanePipeline = device.computePipeline("scalePlane", in: library)
    lazy var delogoPipeline = device.computePipeline("removeWatermark", in: library)
    lazy var delogoRefinePipeline = device.computePipeline("refineWatermark", in: library)
    var textures: [String: MTLTexture] = [:]
    var delogoTexture: (id: UUID, strength: Float, texture: MTLTexture)?
    var delogoScratch: MTLTexture?
    var shaderBuffers: [String: MTLBuffer] = [:]
    var weightTables: [WeightKey: WeightTable] = [:]
    #if canImport(MetalFX)
    var spatialScaler: (key: SIMD4<Int>, scaler: MTLFXSpatialScaler)?
    #endif
    /// False where MetalFX is absent (the iOS Simulator SDK); the MetalFX upscaler then
    /// falls back to the separable scalers.
    let supportsMetalFX: Bool
    let timer: PassTimer?
    var frameIndex: UInt32 = 0
    /// Offline rendering (export): never reduce or skip requested processing for budgets, wait
    /// for neural predictions, and record an unusable stage in `offlineFailure` instead of
    /// drawing without it. Render-thread owned; set before the first draw.
    var offline = false {
        didSet { neuralRunner.offline = offline }
    }
    /// The first requested stage an offline draw could not apply, since it was last taken.
    private(set) var offlineFailure: String?

    func takeOfflineFailure() -> String? {
        defer { offlineFailure = nil }
        return offlineFailure
    }

    func failOffline(_ message: @autoclosure () -> String) {
        guard offline, offlineFailure == nil else { return }
        offlineFailure = message()
        Self.logger.error("Offline rendering failed: \(self.offlineFailure ?? "", privacy: .public)")
    }

    let peak = PeakDetector()
    let fade = FadeDetector()
    let shared = OSAllocatedUnfairLock(initialState: SharedState())

    struct SharedState {
        var statistics = PictureProcessingStatistics()
        var quality = AdaptiveQuality()
    }

    init(device: MTLDevice, library: MTLLibrary, userShaders: UserShaderCache) {
        self.device = device
        neuralRunner = NeuralModelRunner(device: device)
        self.library = library
        self.userShaders = userShaders
        #if canImport(MetalFX)
        self.supportsMetalFX = MTLFXSpatialScalerDescriptor.supportsDevice(device)
        #else
        self.supportsMetalFX = false
        #endif
        self.timer = PassTimer(device: device)
    }

    var statistics: PictureProcessingStatistics {
        shared.withLock { $0.statistics }
    }

    /// The tone-mapping peak measured from recent frames, when detection is on.
    var measuredPeakNits: Float? { peak.peakNits }

    var qualityReduction: Int { shared.withLock { $0.quality.level } }

    func recordFrame(gpuTime: Double, budget: Double?, chainActive: Bool, adaptive: Bool) {
        shared.withLock {
            $0.statistics.frameGPUMilliseconds = gpuTime * 1000
            if chainActive, adaptive, let budget { $0.quality.record(gpuTime: gpuTime, budget: budget) }
        }
        if let budget { neuralRunner.recordRender(gpuTime: gpuTime, budget: budget) }
    }

    // MARK: - Encoding

    /// Encodes the chain for `settings`, or returns `nil` when the draw can use the
    /// planes directly.
    func encode(
        _ input: Input, settings requested: VideoProcessingSettings,
        primaryDraw: Bool,
        into commandBuffer: MTLCommandBuffer
    ) -> Output? {
        frameIndex &+= 1
        let level = shared.withLockUnchecked { state -> Int in
            if primaryDraw { state.quality.reset(for: requested, drawnSize: input.drawnSize) }
            return requested.adaptiveQuality && !offline ? state.quality.level : 0
        }
        // Offline rendering has no frame deadline, so memory pressure slows it rather than
        // changing its output.
        let settings = offline ? requested : GPUResourceBudget.shared.limit(requested.reduced(by: level))

        let isPQ = input.signal == UInt32(VIDEO_SIGNAL_PQ) || input.signal == UInt32(VIDEO_SIGNAL_DOVI)
        let measuresPeak = settings.dynamicPeakDetection && isPQ && input.usesPeak
        if primaryDraw, !measuresPeak { peak.reset() }
        let detectsFade = settings.deband != .off && settings.debandFadeBoost
        if primaryDraw, !detectsFade { fade.reset() }
        // Dolby Vision Profile 5 planes are IPT, not the YCbCr plane hooks are written for.
        let planeHooksApply = input.signal != UInt32(VIDEO_SIGNAL_DOVI) && input.layout != UInt32(VIDEO_LAYOUT_PACKED)
        let decodedSize = SIMD2(input.planes[0].width, input.planes[0].height)

        let candidateNeuralModel = (settings.neuralModel != nil && planeHooksApply)
            ? settings.neuralModel.flatMap { neuralModels.model(named: $0) } : nil
        let neuralSpec = candidateNeuralModel.map(NeuralModelRunner.spec(for:))
        let isUpscaling = input.drawnSize.x > decodedSize.x || input.drawnSize.y > decodedSize.y
        let activeNeuralModel: MLModel? = if let candidateNeuralModel, let neuralSpec {
            (!neuralSpec.isUpscaler || isUpscaling) ? candidateNeuralModel : nil
        } else { nil }
        let activeNeuralIsRGB = neuralSpec?.isRGB ?? false
        if primaryDraw { neuralPrefetch = nil }
        if offline, let name = settings.neuralModel {
            if !planeHooksApply || input.layout == UInt32(VIDEO_LAYOUT_PACKED) {
                failOffline("The neural model \(name) can't process this picture format.")
            } else if candidateNeuralModel == nil {
                failOffline(neuralModels.error(named: name).map { "The neural model \(name) did not load: \($0)" }
                    ?? "The neural model \(name) is not loaded.")
            } else if activeNeuralModel == nil {
                failOffline("The neural model \(name) upscales, but the picture is not drawn larger than decoded.")
            } else if input.decodedLumaOwner == nil {
                failOffline("The neural model \(name) can't run on deinterlaced pictures.")
            }
        }
        if offline, input.watermarkMatte != nil, input.signal == UInt32(VIDEO_SIGNAL_DOVI) {
            failOffline("Watermark removal can't process Dolby Vision Profile 5 pictures.")
        }
        if offline, case let failed = userShaders.failures(among: settings.userShaders), !failed.isEmpty {
            failOffline("The shader \(failed.joined(separator: ", ")) could not be built.")
        }

        var allHooks = userShaders.shaders(named: settings.userShaders)
        if activeNeuralModel != nil, let modelName = settings.neuralModel,
           let companionURL = neuralModels.companionShaderURL(named: modelName) {
            if let companion = userShaders.shader(at: companionURL) {
                allHooks.append(companion)
            } else {
                failOffline("The companion shader \(companionURL.lastPathComponent) for \(modelName) could not be loaded.")
            }
        }
        let decodedVars = UserShaderExpression.Variables(
            hooked: decodedSize, output: input.drawnSize, luma: decodedSize)
        let planeHooks = planeHooksApply ? allHooks.filter {
            $0.info.isPlaneHook && ($0.info.condition?.matches(with: decodedVars) ?? true)
        } : []
        if offline, activeNeuralModel != nil, activeNeuralIsRGB, !planeHooks.isEmpty,
           let name = settings.neuralModel {
            failOffline("The neural model \(name) can't run with plane shaders.")
        }
        let hooks = allHooks.filter { !$0.info.isPlaneHook }
        var sourceSize = decodedSize
        let scaling = scalingPlan(from: decodedSize, input: input, settings: settings, hooks: hooks)

        let hasDelogo = input.watermarkMatte != nil && input.signal != UInt32(VIDEO_SIGNAL_DOVI)
        let needsChain = (settings.needsConversion && input.planes.count > 1) || scaling != nil
            || !hooks.isEmpty || !planeHooks.isEmpty || activeNeuralModel != nil
            || measuresPeak || settings.sharpen != .off || hasDelogo
        guard needsChain, input.layout != UInt32(VIDEO_LAYOUT_PACKED) else {
            if primaryDraw { publish(chain: "", level: level, settings: requested) }
            return nil
        }

        let frameTimer = primaryDraw ? timer?.begin() : nil
        var labels: [String] = []
        // 0. CoreML / ANE neural luma upscaler (when upscaling) & plane hooks.
        var planes = input.planes
        var layout = input.layout
        if let activeNeuralModel, !activeNeuralIsRGB, let neuralModelName = settings.neuralModel,
           let lumaOwner = input.decodedLumaOwner {
            // A GPU instance beside the first, loaded once predictions start waiting for it.
            let secondary = neuralRunner.wantsSecondary(frameDuration: input.frameDuration)
                ? neuralModels.model(named: neuralModelName, computeUnits: .cpuAndGPU) : nil
            if primaryDraw { neuralPrefetch = (activeNeuralModel, secondary, neuralModelName, decodedSize, nil) }
            if let doubledLuma = neuralRunner.doubledLuma(
                source: input.pixelBuffer, luma: planes[0], keepAlive: lumaOwner,
                model: activeNeuralModel, secondary: secondary, modelKey: neuralModelName, into: commandBuffer) {
                planes[0] = doubledLuma
                sourceSize = SIMD2(doubledLuma.width, doubledLuma.height)
                labels.append(((neuralModelName as NSString).lastPathComponent as NSString).deletingPathExtension)
            } else {
                failOffline(neuralRunner.error(for: neuralModelName).map { "The neural model \(neuralModelName) failed: \($0)" }
                    ?? "The neural model \(neuralModelName) produced no picture.")
            }
        }
        // Plane hooks on low-aligned high-depth planes see them scaled to the MSB-aligned
        // range; the conversion then undoes the scale, so later stages see unit samples.
        var yuvToRgb = input.yuvToRgb
        var sampleScale = input.sampleScale
        if !planeHooks.isEmpty {
            let applied: [String]
            let scaled: Bool
            (planes, layout, applied, scaled) = encodePlaneHooks(
                planeHooks, planes: planes, layout: layout, sampleScale: input.sampleScale,
                drawnSize: input.drawnSize, transfer: Self.transfer(for: input.signal),
                frameTimer: frameTimer, into: commandBuffer)
            if scaled {
                yuvToRgb = yuvToRgb * (1 / sampleScale)
                sampleScale = 1
            }
            labels += applied
            sourceSize = SIMD2(planes[0].width, planes[0].height)
        }
        let subsampled = planes.count > 1
            && (planes[1].width != planes[0].width || planes[1].height != planes[0].height)
        // Block edges only line up with the 8x8 grid in the luma as decoded.
        let deblocks = settings.deblock != .off && sourceSize == decodedSize
        guard let convertPipeline = convertPipeline(
                layout: layout, signal: input.signal, constantLuminance: input.constantLuminance,
                chroma: subsampled ? settings.chromaUpscaler : .bilinear, deband: settings.deband != .off,
                deblock: deblocks)
        else {
            failOffline("The processing chain's conversion shader could not be built.")
            if primaryDraw { publish(chain: "", level: level, settings: requested) }
            return nil
        }

        let deband = settings.deband.debandParameters
        let isFading = detectsFade && fade.isFading
        if primaryDraw, detectsFade, let lumaMeanPipeline {
            fade.observe(
                input.pixelBuffer, luma: input.planes[0], sampleScale: input.sampleScale, pipeline: lumaMeanPipeline,
                device: device, into: commandBuffer)
        }

        guard let converted = texture("convert", size: sourceSize) else {
            failOffline("The processing chain could not allocate its \(sourceSize.x)×\(sourceSize.y) picture.")
            return nil
        }
        let encodeConvert: (MTLCommandBuffer, PassTimer.Frame?) -> Bool = { targetBuffer, timer in
            guard let encoder = timer.makeEncoder(targetBuffer, name: "Convert") else { return false }
            encoder.label = "Convert"
            encoder.setComputePipelineState(convertPipeline)
            for (index, plane) in [planes[0], planes[min(1, planes.count - 1)],
                                   planes[min(2, planes.count - 1)]].enumerated() {
                encoder.setTexture(plane, index: index)
            }
            encoder.setTexture(converted, index: 3)
            let deblock = settings.deblock.deblockParameters
            var parameters = VideoConvertParameters()
            parameters.yuvToRgb = yuvToRgb
            parameters.yuvOffset = input.yuvOffset
            parameters.chromaOffset = input.chromaOffset
            parameters.sampleScale = sampleScale
            parameters.debandThreshold = (isFading ? deband.threshold * 1.75 : deband.threshold) / sampleScale
            parameters.debandRadius = isFading ? deband.radius * 1.35 : deband.radius
            parameters.debandGrain = deband.grain / sampleScale
            parameters.debandIterations = deband.iterations
            parameters.frameIndex = self.frameIndex
            parameters.deblockThreshold = deblock.threshold / sampleScale
            parameters.deblockLimit = deblock.limit / sampleScale
            encoder.setBytes(&parameters, length: MemoryLayout<VideoConvertParameters>.stride, index: 0)
            if input.signal == UInt32(VIDEO_SIGNAL_DOVI), let params = input.doviColorParams,
               let components = input.doviComponents {
                params.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 1) }
                components.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
            }
            self.dispatch(encoder, convertPipeline, size: sourceSize)
            encoder.endEncoding()
            return true
        }
        var current = converted
        var convertEncoded = false
        if let activeNeuralModel, activeNeuralIsRGB, let neuralModelName = settings.neuralModel,
           input.decodedLumaOwner != nil, planeHooks.isEmpty {
            let secondary = neuralRunner.wantsSecondary(frameDuration: input.frameDuration)
                ? neuralModels.model(named: neuralModelName, computeUnits: .cpuAndGPU) : nil
            if primaryDraw && planeHooks.isEmpty && input.signal != UInt32(VIDEO_SIGNAL_DOVI) {
                let deblock = settings.deblock.deblockParameters
                var baseParams = VideoConvertParameters()
                baseParams.yuvToRgb = yuvToRgb
                baseParams.yuvOffset = input.yuvOffset
                baseParams.chromaOffset = input.chromaOffset
                baseParams.sampleScale = sampleScale
                baseParams.debandThreshold = deband.threshold / sampleScale
                baseParams.debandRadius = deband.radius
                baseParams.debandGrain = deband.grain / sampleScale
                baseParams.debandIterations = deband.iterations
                baseParams.deblockThreshold = deblock.threshold / sampleScale
                baseParams.deblockLimit = deblock.limit / sampleScale
                let convertSize = sourceSize
                neuralPrefetch = (activeNeuralModel, secondary, neuralModelName, decodedSize, { [weak self] cb, srcPlanes, dst in
                    guard let self, let enc = cb.makeComputeCommandEncoder() else { return }
                    enc.label = "Neural Prefetch Convert"
                    enc.setComputePipelineState(convertPipeline)
                    for (i, plane) in [srcPlanes[0], srcPlanes[min(1, srcPlanes.count - 1)],
                                       srcPlanes[min(2, srcPlanes.count - 1)]].enumerated() {
                        enc.setTexture(plane, index: i)
                    }
                    enc.setTexture(dst, index: 3)
                    var p = baseParams
                    enc.setBytes(&p, length: MemoryLayout<VideoConvertParameters>.stride, index: 0)
                    self.dispatch(enc, convertPipeline, size: convertSize)
                    enc.endEncoding()
                })
            }
            if let upscaled = neuralRunner.upscaledRGB(
                source: input.pixelBuffer, rgb: converted,
                keepAlive: ([input.decodedLumaOwner].compactMap { $0 } + planes) as AnyObject,
                model: activeNeuralModel, secondary: secondary, modelKey: neuralModelName,
                prepareInput: { copyBuffer in
                    _ = encodeConvert(copyBuffer, nil)
                },
                into: commandBuffer) {
                current = upscaled
                convertEncoded = true
                labels.append(((neuralModelName as NSString).lastPathComponent as NSString).deletingPathExtension)
            } else {
                failOffline(neuralRunner.error(for: neuralModelName).map { "The neural model \(neuralModelName) failed: \($0)" }
                    ?? "The neural model \(neuralModelName) produced no picture.")
            }
        }
        if !convertEncoded {
            guard encodeConvert(commandBuffer, frameTimer) else {
                failOffline("The processing chain could not be encoded.")
                return nil
            }
        }
        if subsampled && settings.chromaUpscaler != .bilinear { labels.append("Chroma \(settings.chromaUpscaler.label)") }
        if deblocks { labels.append("Deblock \(settings.deblock.label)") }
        if settings.deband != .off {
            labels.append("Deband \(settings.deband.label)" + (isFading ? " (Fade)" : ""))
        }
        if hasDelogo, let matte = input.watermarkMatte {
            if encodeDelogo(matte, on: current, sourceSize: decodedSize, frameTimer: frameTimer, into: commandBuffer) {
                labels.append("Delogo")
            } else {
                failOffline("Watermark removal could not be drawn.")
            }
        }

        if primaryDraw && measuresPeak {
            encodePeakMeasurement(converted, frameTimer: frameTimer, into: commandBuffer)
        }

        let transfer = Self.transfer(for: input.signal)
        var ping = false
        for hook in hooks where hook.info.hook == .main {
            let currentSize = SIMD2(current.width, current.height)
            let vars = UserShaderExpression.Variables(
                hooked: currentSize, output: input.drawnSize, luma: currentSize)
            if let condition = hook.info.condition, !condition.matches(with: vars) {
                continue
            }
            let size = hook.info.outputSize(for: vars)
            guard let output = texture(ping ? "hookA" : "hookB", size: size) else {
                failOffline("The shader \(hook.info.name) could not allocate its \(size.x)×\(size.y) picture.")
                break
            }
            guard encodeHook(hook, input: current, output: output, luma: planes[0], drawnSize: input.drawnSize,
                             transfer: transfer, frameTimer: frameTimer, into: commandBuffer) else {
                failOffline("The shader \(hook.info.name) could not be encoded.")
                break
            }
            current = output
            ping.toggle()
            labels.append(hook.info.name)
        }

        if let scaling = scalingPlan(
            from: SIMD2(current.width, current.height), input: input, settings: settings, hooks: hooks) {
            if let scaled = encodeScaling(
                scaling, source: current, transfer: transfer, settings: settings,
                frameTimer: frameTimer, into: commandBuffer) {
                current = scaled.texture
                labels.append(scaled.label)
            } else {
                failOffline("The scaling stage could not be encoded.")
            }
        }

        for hook in hooks where hook.info.hook == .scaled {
            let currentSize = SIMD2(current.width, current.height)
            let vars = UserShaderExpression.Variables(
                hooked: currentSize, output: input.drawnSize, luma: currentSize)
            if let condition = hook.info.condition, !condition.matches(with: vars) {
                continue
            }
            guard let output = texture(ping ? "hookA" : "hookB", size: currentSize) else {
                failOffline("The shader \(hook.info.name) could not allocate its \(currentSize.x)×\(currentSize.y) picture.")
                break
            }
            guard encodeHook(hook, input: current, output: output, luma: planes[0], drawnSize: input.drawnSize,
                             transfer: transfer, frameTimer: frameTimer, into: commandBuffer) else {
                failOffline("The shader \(hook.info.name) could not be encoded.")
                break
            }
            current = output
            ping.toggle()
            labels.append(hook.info.name)
        }

        let activeSharpenPipeline = settings.sharpenMode == .adaptive
            ? adaptiveSharpenPipeline : sharpenPipeline
        let sharpenName = settings.sharpenMode == .adaptive ? "AdaptiveSharpen" : "Sharpen"
        if settings.sharpen != .off {
            if let activeSharpenPipeline,
               let output = texture(ping ? "hookA" : "hookB", size: SIMD2(current.width, current.height)),
               let encoder = frameTimer.makeEncoder(commandBuffer, name: sharpenName) {
                encoder.label = sharpenName
                encoder.setComputePipelineState(activeSharpenPipeline)
                encoder.setTexture(current, index: 0)
                encoder.setTexture(output, index: 1)
                var parameters = VideoSharpenParameters(amount: settings.sharpen.sharpenAmount, padding: (0, 0, 0))
                encoder.setBytes(&parameters, length: MemoryLayout<VideoSharpenParameters>.stride, index: 0)
                dispatch(encoder, activeSharpenPipeline, size: SIMD2(output.width, output.height))
                encoder.endEncoding()
                current = output
                ping.toggle()
                labels.append("\(sharpenName) \(settings.sharpen.label)")
            } else {
                failOffline("The \(sharpenName) stage could not be encoded.")
            }
        }

        if measuresPeak { labels.append("Peak Detection") }
        if let frameTimer {
            commandBuffer.addCompletedHandler { [weak self, timer] _ in
                guard let timings = timer?.resolve(frameTimer) else { return }
                self?.shared.withLock { $0.statistics.passTimings = timings }
                #if DEBUG
                PictureProcessor.logTimings(timings)
                #endif
            }
        }
        if primaryDraw { publish(chain: labels.joined(separator: " · "), level: level, settings: requested) }
        let signal = input.signal == UInt32(VIDEO_SIGNAL_DOVI) ? UInt32(VIDEO_SIGNAL_PQ) : input.signal
        return Output(texture: current, signal: signal)
    }

    func publish(chain: String, level: Int, settings: VideoProcessingSettings) {
        let failures = userShaders.failures(among: settings.userShaders)
        let neuralError = settings.neuralModel.flatMap { neuralModels.error(named: $0) ?? neuralRunner.error(for: $0) }
        let peakNits = peak.peakNits
        let changed = shared.withLock { $0.statistics.chain != chain }
        if changed {
            Self.logger.notice("Processing chain: \(chain.isEmpty ? "off" : chain, privacy: .public)")
        }
        shared.withLock {
            $0.statistics.chain = chain
            $0.statistics.qualityReduction = level
            $0.statistics.measuredPeakNits = peakNits
            $0.statistics.failedShaders = failures
            $0.statistics.neuralModelError = neuralError
            $0.statistics.neuralMilliseconds = settings.neuralModel != nil ? neuralRunner.predictionMilliseconds : 0
            if chain.isEmpty { $0.statistics.passTimings = [] }
        }
    }

    #if DEBUG
    static let lastTimingLog = OSAllocatedUnfairLock(initialState: 0.0)

    /// Logs pass timings at most every five seconds.
    static func logTimings(_ timings: [VideoPassTiming]) {
        let now = CACurrentMediaTime()
        let due = lastTimingLog.withLock { last -> Bool in
            guard now - last > 5 else { return false }
            last = now
            return true
        }
        guard due else { return }
        let text = timings.map { String(format: "%@ %.3f ms", $0.name, $0.milliseconds) }.joined(separator: ", ")
        logger.debug("Pass timings: \(text, privacy: .public)")
    }
    #endif

    // MARK: - Peak Detection

    func encodePeakMeasurement(
        _ source: MTLTexture, frameTimer: PassTimer.Frame?, into commandBuffer: MTLCommandBuffer
    ) {
        guard let peakPipeline, let sample = peak.takeBuffer(device: device)
        else { return }
        guard let encoder = frameTimer.makeEncoder(commandBuffer, name: "Peak") else {
            peak.finish(sample, succeeded: false)
            return
        }
        encoder.label = "Peak Detection"
        encoder.setComputePipelineState(peakPipeline)
        encoder.setTexture(source, index: 0)
        encoder.setBuffer(sample.buffer, offset: 0, index: 0)
        // Every fourth pixel each way: a sixteenth of the picture is plenty for a histogram.
        var stride: UInt32 = 4
        encoder.setBytes(&stride, length: MemoryLayout<UInt32>.stride, index: 1)
        // All 256 lanes must initialize and flush their own bins, including edge groups.
        let groups = MTLSize(
            width: (source.width + 63) / 64, height: (source.height + 63) / 64, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        commandBuffer.addCompletedHandler { [peak] buffer in
            peak.finish(sample, succeeded: buffer.status == .completed)
        }
    }

    // MARK: - Resources

    func texture(
        _ role: String, size: SIMD2<Int>, format: MTLPixelFormat = .rgba16Float,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) -> MTLTexture? {
        guard (1...16384).contains(size.x), (1...16384).contains(size.y) else { return nil }
        if let texture = textures[role], texture.width == size.x, texture.height == size.y,
           texture.pixelFormat == format, texture.usage.isSuperset(of: usage) {
            return texture
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: size.x, height: size.y, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .private
        let texture = device.makeTexture(descriptor: descriptor)
        texture?.label = "Processing \(role)"
        textures[role] = texture
        return texture
    }

    /// Whether the last draw upscaled with a neural model (frames queued after it can prefetch).
    var prefetchesNeural: Bool { neuralPrefetch != nil }

    /// Starts upscaling a decoded frame queued after the last draw, so that its prediction
    /// runs while the current frame is on screen.
    /// `deadline` is the host time the frame is due.
    func prefetchNeural(_ pixelBuffer: CVPixelBuffer, planes: [MTLTexture], owners: [AnyObject], deadline: Double) {
        guard let neuralPrefetch, let luma = planes.first,
              SIMD2(luma.width, luma.height) == neuralPrefetch.size
        else { return }
        if let rgbConvert = neuralPrefetch.rgbConvert {
            guard let prefetchConverted = texture("prefetchConvert", size: neuralPrefetch.size) else { return }
            neuralRunner.prefetch(
                source: pixelBuffer, luma: prefetchConverted, keepAlive: owners as AnyObject,
                model: neuralPrefetch.model, secondary: neuralPrefetch.secondary, modelKey: neuralPrefetch.name,
                prepareInput: { cb in rgbConvert(cb, planes, prefetchConverted) }, deadline: deadline)
        } else {
            neuralRunner.prefetch(
                source: pixelBuffer, luma: luma, keepAlive: owners.first,
                model: neuralPrefetch.model, secondary: neuralPrefetch.secondary, modelKey: neuralPrefetch.name,
                deadline: deadline)
        }
    }

    /// Drops intermediate textures, e.g. when playback closes.
    func flush() {
        textures.removeAll()
        shaderBuffers.removeAll()
        delogoTexture = nil
        delogoScratch = nil
        #if canImport(MetalFX)
        spatialScaler = nil
        #endif
        neuralPrefetch = nil
        resetMeasurements()
    }

    private func encodeDelogo(
        _ matte: WatermarkMatte,
        on picture: MTLTexture,
        sourceSize: SIMD2<Int>,
        frameTimer: PassTimer.Frame?,
        into commandBuffer: MTLCommandBuffer
    ) -> Bool {
        guard let removePipeline = delogoPipeline, let refinePipeline = delogoRefinePipeline else {
            return false
        }
        let matteWidth = Int(matte.size.x)
        let matteHeight = Int(matte.size.y)
        let count = matteWidth * matteHeight
        guard matteWidth > 0, matteHeight > 0,
              sourceSize.x > 0, sourceSize.y > 0,
              matte.alpha.count == count, matte.edgeRibbon.count == count
        else {
            return false
        }

        let scaleX = Float(picture.width) / Float(sourceSize.x)
        let scaleY = Float(picture.height) / Float(sourceSize.y)
        let scaledOrigin = SIMD2<UInt32>(
            UInt32(max(0, (Float(matte.origin.x) * scaleX).rounded())),
            UInt32(max(0, (Float(matte.origin.y) * scaleY).rounded()))
        )
        let scaledSize = SIMD2<UInt32>(
            max(1, UInt32((Float(matteWidth) * scaleX).rounded())),
            max(1, UInt32((Float(matteHeight) * scaleY).rounded()))
        )
        let width = Int(scaledSize.x)
        let height = Int(scaledSize.y)

        let matteTex: MTLTexture
        if let cached = delogoTexture, cached.id == matte.id, cached.strength == matte.strength {
            matteTex = cached.texture
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: matteWidth, height: matteHeight, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return false }
            tex.label = "Watermark Matte"
            let alphaMax = max(matte.alpha.max() ?? 1e-4, 1e-4)
            let strength = min(max(matte.strength, WatermarkMatte.strengthRange.lowerBound),
                               WatermarkMatte.strengthRange.upperBound)
            var packed = [Float16](repeating: 0, count: count * 4)
            for i in 0..<count {
                let a = min(matte.alpha[i] * strength, 0.85)
                packed[i * 4] = Float16(a)
                packed[i * 4 + 1] = Float16(matte.edgeRibbon[i])
                packed[i * 4 + 2] = Float16(min(a / alphaMax, 1.0))
            }
            packed.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                tex.replace(
                    region: MTLRegionMake2D(0, 0, matteWidth, matteHeight),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: matteWidth * 4 * MemoryLayout<Float16>.stride
                )
            }
            delogoTexture = (matte.id, matte.strength, tex)
            matteTex = tex
        }

        let scratch: MTLTexture
        if let existing = delogoScratch, existing.width == width, existing.height == height {
            scratch = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .private
            guard let tex = device.makeTexture(descriptor: desc) else { return false }
            tex.label = "Watermark Scratch"
            delogoScratch = tex
            scratch = tex
        }

        var params = VideoDelogoParameters(
            origin: scaledOrigin,
            size: scaledSize,
            colorAndGamma: SIMD4(matte.color.x, matte.color.y, matte.color.z, matte.gamma)
        )

        guard let enc1 = frameTimer.makeEncoder(commandBuffer, name: "Delogo") else { return false }
        enc1.label = "Delogo"
        enc1.setComputePipelineState(removePipeline)
        enc1.setTexture(picture, index: 0)
        enc1.setTexture(matteTex, index: 1)
        enc1.setTexture(scratch, index: 2)
        enc1.setBytes(&params, length: MemoryLayout<VideoDelogoParameters>.stride, index: 0)
        dispatch(enc1, removePipeline, size: SIMD2(width, height))
        enc1.endEncoding()

        guard let enc2 = frameTimer.makeEncoder(commandBuffer, name: "Delogo Refine") else { return false }
        enc2.label = "Delogo Refine"
        enc2.setComputePipelineState(refinePipeline)
        enc2.setTexture(scratch, index: 0)
        enc2.setTexture(matteTex, index: 1)
        enc2.setTexture(picture, index: 2)
        enc2.setBytes(&params, length: MemoryLayout<VideoDelogoParameters>.stride, index: 0)
        dispatch(enc2, refinePipeline, size: SIMD2(width, height))
        enc2.endEncoding()
        return true
    }

    func resetMeasurements() {
        peak.reset()
        fade.reset()
        // The neural timeline is history too: a seek must fence off waiting predictions
        // and reset any stateful model's state, or they advance across the discontinuity.
        neuralRunner.flush()
        shared.withLock { $0.statistics.measuredPeakNits = nil }
    }

    func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, size: SIMD2<Int>) {
        let width = pipeline.threadExecutionWidth
        let height = max(1, pipeline.maxTotalThreadsPerThreadgroup / width / 2)
        encoder.dispatchThreads(
            MTLSize(width: size.x, height: size.y, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: min(height, 8), depth: 1))
    }

    struct ConvertKey: Hashable {
        let layout: UInt32
        let signal: UInt32
        let constantLuminance: Bool
        let chroma: VideoChromaUpscaler
        let deband: Bool
        let deblock: Bool
    }

    func convertPipeline(
        layout: UInt32, signal: UInt32, constantLuminance: Bool,
        chroma: VideoChromaUpscaler, deband: Bool, deblock: Bool
    ) -> MTLComputePipelineState? {
        let key = ConvertKey(
            layout: layout, signal: signal, constantLuminance: constantLuminance,
            chroma: chroma, deband: deband, deblock: deblock)
        if let pipeline = convertPipelines[key] { return pipeline }
        let constants = Self.videoConstants(
            layout: layout, signal: signal, outputMode: 0, dither: 0, constantLuminance: constantLuminance)
        var chromaFilter: UInt32 = switch chroma {
        case .bilinear: UInt32(VIDEO_CHROMA_BILINEAR)
        case .bicubic: UInt32(VIDEO_CHROMA_BICUBIC)
        case .lanczos: UInt32(VIDEO_CHROMA_LANCZOS)
        case .guided: UInt32(VIDEO_CHROMA_GUIDED)
        }
        var debands = deband
        var deblocks = deblock
        constants.setConstantValue(&chromaFilter, type: .uint, index: Int(VIDEO_FC_CHROMA_FILTER))
        constants.setConstantValue(&debands, type: .bool, index: Int(VIDEO_FC_DEBAND))
        constants.setConstantValue(&deblocks, type: .bool, index: Int(VIDEO_FC_DEBLOCK))
        guard let pipeline = device.computePipeline("convertPlanes", in: library, constants: constants)
        else { return nil }
        convertPipelines[key] = pipeline
        return pipeline
    }

    struct ScaleKey: Hashable {
        let transfer: UInt32
        let linearIn: Bool
        let linearOut: Bool
    }

    func scalePipeline(transfer: UInt32, linearIn: Bool, linearOut: Bool) -> MTLComputePipelineState? {
        let key = ScaleKey(transfer: transfer, linearIn: linearIn, linearOut: linearOut)
        if let pipeline = scalePipelines[key] { return pipeline }
        let constants = MTLFunctionConstantValues()
        var transfer = transfer
        var linearIn = linearIn
        var linearOut = linearOut
        constants.setConstantValue(&transfer, type: .uint, index: Int(VIDEO_FC_SCALE_TRANSFER))
        constants.setConstantValue(&linearIn, type: .bool, index: Int(VIDEO_FC_SCALE_LINEAR_IN))
        constants.setConstantValue(&linearOut, type: .bool, index: Int(VIDEO_FC_SCALE_LINEAR_OUT))
        guard let pipeline = device.computePipeline("resampleAxis", in: library, constants: constants)
        else { return nil }
        scalePipelines[key] = pipeline
        return pipeline
    }

    /// Function constants shared by `videoFragment` and `convertPlanes`.
    static func videoConstants(
        layout: UInt32, signal: UInt32, outputMode: UInt32, dither: UInt32,
        lut: Bool = false, constantLuminance: Bool = false
    ) -> MTLFunctionConstantValues {
        let constants = MTLFunctionConstantValues()
        var layout = layout
        var signal = signal
        var outputMode = outputMode
        var dither = dither
        var chroma = UInt32(VIDEO_CHROMA_BILINEAR)
        var deband = false
        var deblock = false
        var lut = lut
        var constantLuminance = constantLuminance
        constants.setConstantValue(&deblock, type: .bool, index: Int(VIDEO_FC_DEBLOCK))
        constants.setConstantValue(&lut, type: .bool, index: Int(VIDEO_FC_LUT))
        constants.setConstantValue(&constantLuminance, type: .bool, index: Int(VIDEO_FC_CONSTANT_LUMINANCE))
        constants.setConstantValue(&layout, type: .uint, index: Int(VIDEO_FC_PLANE_LAYOUT))
        constants.setConstantValue(&signal, type: .uint, index: Int(VIDEO_FC_SIGNAL))
        constants.setConstantValue(&outputMode, type: .uint, index: Int(VIDEO_FC_OUTPUT_MODE))
        constants.setConstantValue(&dither, type: .uint, index: Int(VIDEO_FC_DITHER))
        constants.setConstantValue(&chroma, type: .uint, index: Int(VIDEO_FC_CHROMA_FILTER))
        constants.setConstantValue(&deband, type: .bool, index: Int(VIDEO_FC_DEBAND))
        return constants
    }

    static func transfer(for signal: UInt32) -> UInt32 {
        switch signal {
        case UInt32(VIDEO_SIGNAL_PQ), UInt32(VIDEO_SIGNAL_DOVI): UInt32(VIDEO_TRANSFER_PQ)
        case UInt32(VIDEO_SIGNAL_HLG): UInt32(VIDEO_TRANSFER_HLG)
        default: UInt32(VIDEO_TRANSFER_GAMMA)
        }
    }
}
