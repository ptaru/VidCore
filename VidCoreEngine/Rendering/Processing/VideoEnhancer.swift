// VideoToolbox frame processors (temporal noise filter, low-latency super resolution and
// interpolation) run on decoded frames before the presenter queue: they need whole frames and
// neighbours, so they sit beside deinterlacing, not in the per-draw Metal chain. Only
// progressive SDR/HDR10/HLG in an accepted format is enhanced; DV, deinterlaced and
// unsupported frames pass through unchanged.

import CoreMedia
import CoreVideo
import VideoToolbox
import QuartzCore
import os

struct VideoEnhancementRequest: Equatable, Sendable {
    var denoise = VideoFilterStrength.off
    /// Scale factor super resolution should reach, or 1 for none.
    var upscale: Float = 1
    /// Presentation rate to interpolate up to, or 0 for none.
    var interpolationRate = 0.0

    var isActive: Bool { denoise != .off || upscale > 1 || interpolationRate > 0 }
}

extension VideoFrame {
    /// Whether VideoToolbox's processors can take the frame as it is.
    var acceptsEnhancement: Bool {
        guard doviProfile == 0, enhancement == nil, reconstruction == nil,
              fieldOrder == .progressive, deinterlace == nil
        else { return false }
        if let combing, combing.isCombed(flagged: false) { return false }
        return true
    }
}

@available(macOS 26.0, *)
actor VideoEnhancer {
    private static let logger = Logger(subsystem: "VidCore", category: "Enhancement")

    fileprivate final class Stage {
        let processor: VTFrameProcessor
        let key: String
        let pool: CVPixelBufferPool
        let format: OSType
        let previousFrameCount: Int
        let scaleFactor: Float
        let sourceAttributes: [String: Any]
        var sourcePool: CVPixelBufferPool?

        init(processor: VTFrameProcessor, key: String, pool: CVPixelBufferPool, format: OSType,
             previousFrameCount: Int, scaleFactor: Float, sourceAttributes: [String: Any]) {
            self.processor = processor
            self.key = key
            self.pool = pool
            self.format = format
            self.previousFrameCount = previousFrameCount
            self.scaleFactor = scaleFactor
            self.sourceAttributes = sourceAttributes
        }

        deinit { processor.endSession() }
    }

    private var denoiser: Stage?
    private var scaler: Stage?
    private var interpolator: Stage?
    /// Configurations that failed to start, so they aren't retried every frame.
    private var unavailable: Set<String> = []
    private var previousSources: [VideoFrame] = []
    private var previousOutput: VideoFrame?
    private var hasDiscontinuity = true
    private var interpolationLoad = 0.0
    private var pairsMeasured = 0
    private var generation = -1
    private var denoiseGovernor = StageGovernor(name: "Noise reduction")
    private var scaleGovernor = StageGovernor(name: "Super resolution")
    /// Halvings of the requested interpolation rate while this Mac can't keep up with it.
    private var rateDivisor = 1.0
    /// Frames left to pass through before trying interpolation again, after even the
    /// lowest useful rate fell behind.
    private var pausedFrames = 0
    private var pauseLength = 0
    /// Pairs of steady, light load needed before trying a higher rate, doubled each
    /// time a raise has to be taken back so the rate doesn't oscillate.
    private var raiseAfterPairs = 48
    private var lastStepRaised = false
    /// Serializes `process` and `enhanceStill` across `await` suspension points so
    /// `VTFrameProcessor` sessions are never invoked concurrently or released mid-flight.
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var label = ""
    /// The rate frames are being interpolated to, or 0 when they aren't.
    private(set) var interpolationRate = 0.0

    private func acquireExecution() async {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
    }

    private func releaseExecution() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// Forgets neighbouring frames, after a seek or flush.
    private func reset() {
        previousSources.removeAll()
        previousOutput = nil
        hasDiscontinuity = true
        pairsMeasured = 0
    }

    /// Releases the processors, such as when playback closes.
    func close(before generation: Int) {
        guard generation > self.generation else { return }
        self.generation = generation
        reset()
        denoiser = nil
        scaler = nil
        interpolator = nil
        unavailable.removeAll()
        transferSession = nil
        denoiseGovernor = StageGovernor(name: "Noise reduction")
        scaleGovernor = StageGovernor(name: "Super resolution")
        rateDivisor = 1
        pausedFrames = 0
        pauseLength = 0
        raiseAfterPairs = 48
        lastStepRaised = false
        label = ""
        interpolationRate = 0
    }

    /// The frames to queue for `frame`: interpolated frames ahead of it, then the
    /// frame itself, each denoised and upscaled as requested.
    func process(_ frame: VideoFrame, request: VideoEnhancementRequest, generation: Int) async -> [VideoFrame] {
        await acquireExecution()
        defer { releaseExecution() }
        // A new queue generation follows a seek or flush: neighbours no longer apply.
        guard generation >= self.generation, !Task.isCancelled else { return [] }
        if generation != self.generation {
            self.generation = generation
            reset()
        }
        if request.denoise == .off { denoiser = nil }
        if request.upscale <= 1 { scaler = nil }
        if request.interpolationRate <= 0 { interpolator = nil }
        guard request.isActive, frame.acceptsEnhancement else {
            // Say why requested processing isn't applied, rather than nothing.
            let newLabel = request.isActive ? "Skipped: interlaced, combed or Dolby Vision" : ""
            if newLabel != label {
                label = newLabel
                Self.logger.notice("Enhancement: \(newLabel.isEmpty ? "off" : newLabel, privacy: .public)")
            }
            interpolationRate = 0
            reset()
            return [frame]
        }
        let frame = frame.withStandardPlanes
        let processStarted = CACurrentMediaTime()
        var current = frame
        var stages: [String] = []
        // The source frame interval, the time budget each stage is measured against.
        let interval = previousSources.last.map { frame.presentationTime - $0.presentationTime } ?? 0

        if request.denoise != .off, denoiseGovernor.admits() {
            let started = CACurrentMediaTime()
            let denoised = await denoise(frame, strength: request.denoise.denoiseStrength)
            guard generation == self.generation, !Task.isCancelled else { return [] }
            if let denoised {
                current = denoised
                stages.append("Denoise \(request.denoise.label)")
                denoiseGovernor.record(CACurrentMediaTime() - started, interval: interval)
            }
        }
        previousSources.append(frame)
        if previousSources.count > max(1, denoiser?.previousFrameCount ?? 1) { previousSources.removeFirst() }

        if request.upscale > 1, scaleGovernor.admits() {
            let started = CACurrentMediaTime()
            let upscaled = await upscale(current, factor: request.upscale)
            guard generation == self.generation, !Task.isCancelled else { return [] }
            if let upscaled, let scaler {
                current = upscaled
                stages.append(String(format: "Super Resolution %g×", scaler.scaleFactor))
                scaleGovernor.record(CACurrentMediaTime() - started, interval: interval)
            }
        }

        var output: [VideoFrame] = []
        var rate = 0.0
        if request.interpolationRate > 0, pausedFrames > 0 {
            pausedFrames -= 1
            if pausedFrames == 0 {
                Self.logger.notice("Frame interpolation resuming")
                pairsMeasured = 0
            }
        } else if request.interpolationRate > 0 {
            let target = request.interpolationRate / rateDivisor
            if let previous = previousOutput {
                let interpolated = await interpolate(from: previous, to: current, rate: target)
                guard generation == self.generation, !Task.isCancelled else { return [] }
                output += interpolated
                let interval = current.presentationTime - previous.presentationTime
                if !interpolated.isEmpty, interval > 0 {
                    // All of this frame's enhancement counts, so the rate also makes
                    // room for noise reduction and super resolution.
                    adjustInterpolationRate(
                        load: (CACurrentMediaTime() - processStarted) / interval, target: target,
                        requested: request.interpolationRate, interval: interval)
                }
            }
            if pausedFrames == 0, interpolator != nil {
                rate = request.interpolationRate / rateDivisor
                stages.append(String(format: "Interpolation → %.0f fps", rate))
            }
        }
        interpolationRate = rate
        previousOutput = current
        hasDiscontinuity = false
        output.append(current)

        let newLabel = stages.joined(separator: " · ")
        if newLabel != label {
            label = newLabel
            Self.logger.notice("Enhancement: \(newLabel.isEmpty ? "off" : newLabel, privacy: .public)")
        }
        return output
    }

    /// Re-enhances a single paused frame with spatial stages (denoise / super resolution)
    /// without disturbing playback's temporal history.
    func enhanceStill(
        _ frame: VideoFrame, request: VideoEnhancementRequest, generation: Int
    ) async -> (frame: VideoFrame, label: String)? {
        await acquireExecution()
        defer { releaseExecution() }
        guard generation >= self.generation, !Task.isCancelled else { return nil }
        if request.denoise == .off { denoiser = nil }
        if request.upscale <= 1 { scaler = nil }
        guard request.isActive, frame.acceptsEnhancement else {
            let newLabel = request.isActive ? "Skipped: interlaced, combed or Dolby Vision" : ""
            return (frame, newLabel)
        }
        let frame = frame.withStandardPlanes
        var current = frame
        var stages: [String] = []
        if request.denoise != .off {
            let denoised = await denoise(frame, strength: request.denoise.denoiseStrength, spatialOnly: true)
            guard generation >= self.generation, !Task.isCancelled else { return nil }
            if let denoised {
                current = denoised
                stages.append("Denoise \(request.denoise.label)")
            }
        }
        if request.upscale > 1 {
            let upscaled = await upscale(current, factor: request.upscale)
            guard generation >= self.generation, !Task.isCancelled else { return nil }
            if let upscaled, let scaler {
                current = upscaled
                stages.append(String(format: "Super Resolution %g×", scaler.scaleFactor))
            }
        }
        return (current, stages.joined(separator: " · "))
    }

    // MARK: - Stages

    @available(macOS 26.0, *)
    private func denoise(_ frame: VideoFrame, strength: Float, spatialOnly: Bool = false) async -> VideoFrame? {
        #if targetEnvironment(simulator)
        // The Simulator SDK has no VideoToolbox frame processors; playback continues unenhanced.
        return nil
        #else
        let source = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        let key = "denoise \(width)×\(height) \(Self.fourCC(format))"
        if denoiser?.key != key {
            denoiser = nil
            guard !unavailable.contains(key) else { return nil }
            let supported = VTTemporalNoiseFilterConfiguration.isSupported
                ? VTTemporalNoiseFilterConfiguration.supportedSourcePixelFormats : []
            guard let working = Self.workingFormat(for: format, supported: supported),
                  let configuration = VTTemporalNoiseFilterConfiguration(
                    frameWidth: width, frameHeight: height, sourcePixelFormat: working),
                  let stage = makeStage(
                    configuration, key: key, attributes: configuration.destinationPixelBufferAttributes,
                    sourceAttributes: configuration.sourcePixelBufferAttributes,
                    width: width, height: height, format: working,
                    previousFrameCount: configuration.previousFrameCount ?? 1)
            else {
                reportUnavailable(key, supported: VTTemporalNoiseFilterConfiguration.isSupported ? supported : nil)
                return nil
            }
            denoiser = stage
        }
        guard let stage = denoiser, let input = sourcePixels(source, for: stage),
              let destination = stage.makeBuffer(),
              let sourceFrame = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: frame.time),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: frame.time)
        else { return nil }
        let previous: [VTFrameProcessorFrame] = spatialOnly ? [] : previousSources.suffix(stage.previousFrameCount).compactMap { previous in
            sourcePixels(previous.pixelBuffer, for: stage).flatMap {
                VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: previous.time)
            }
        }
        guard let parameters = VTTemporalNoiseFilterParameters(
                sourceFrame: sourceFrame, nextFrames: [], previousFrames: previous.reversed(),
                destinationFrame: destinationFrame, filterStrength: strength,
                hasDiscontinuity: spatialOnly || hasDiscontinuity),
              await run(stage, parameters)
        else { return nil }
        CVBufferPropagateAttachments(source, destination)
        return frame.replacingPixels(destination)
        #endif
    }

    @available(macOS 26.0, *)
    private func upscale(_ frame: VideoFrame, factor: Float) async -> VideoFrame? {
        #if targetEnvironment(simulator)
        // The Simulator SDK has no VideoToolbox frame processors; playback continues unenhanced.
        return nil
        #else
        let source = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        let key = "upscale \(width)×\(height) \(Self.fourCC(format)) \(factor)"
        if scaler?.key != key {
            scaler = nil
            guard !unavailable.contains(key) else { return nil }
            let factors = VTLowLatencySuperResolutionScalerConfiguration.isSupported
                ? VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: width, frameHeight: height)
                : []
            // The largest supported factor up to what's asked for.
            guard let chosen = factors.filter({ $0 > 1 && $0 <= max(factor, 2) }).max() else {
                reportUnavailable(key, supported: nil, factors: factors)
                return nil
            }
            let configuration = VTLowLatencySuperResolutionScalerConfiguration(
                frameWidth: width, frameHeight: height, scaleFactor: chosen)
            let outputWidth = Int((Float(width) * chosen).rounded())
            let outputHeight = Int((Float(height) * chosen).rounded())
            guard let working = Self.workingFormat(for: format, supported: configuration.supportedPixelFormats),
                  let stage = makeStage(
                    configuration, key: key, attributes: configuration.destinationPixelBufferAttributes,
                    sourceAttributes: configuration.sourcePixelBufferAttributes,
                    width: outputWidth, height: outputHeight, format: working, scaleFactor: chosen)
            else {
                reportUnavailable(key, supported: configuration.supportedPixelFormats)
                return nil
            }
            scaler = stage
        }
        guard let stage = scaler, let input = sourcePixels(source, for: stage),
              let destination = stage.makeBuffer(),
              let sourceFrame = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: frame.time),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: frame.time)
        else { return nil }
        let parameters = VTLowLatencySuperResolutionScalerParameters(
            sourceFrame: sourceFrame, destinationFrame: destinationFrame)
        guard await run(stage, parameters) else { return nil }
        CVBufferPropagateAttachments(source, destination)
        return frame.replacingPixels(destination)
        #endif
    }

    /// Scales interpolation rate to what this Mac sustains; `load` is the share of a frame
    /// interval a pair took (decoding/drawing need the rest). Halve when averaged load stays
    /// high, double back when twice the work fits; below the lowest doubling rate, pause.
    private func adjustInterpolationRate(load: Double, target: Double, requested: Double, interval: Double) {
        // The first pairs after a start or change include the model warming up.
        interpolationLoad = pairsMeasured <= 4 ? load : 0.9 * interpolationLoad + 0.1 * load
        pairsMeasured += 1
        guard pairsMeasured >= 16 else { return }
        if interpolationLoad > 0.6 {
            pairsMeasured = 0
            if lastStepRaised { raiseAfterPairs = min(raiseAfterPairs * 2, 4096) }
            lastStepRaised = false
            if target / 2 * interval >= 1.9 {
                rateDivisor *= 2
                Self.logger.notice(
                    "Frame interpolation can't keep up at \(target, format: .fixed(precision: 0)) fps; lowering to \(target / 2, format: .fixed(precision: 0)) fps")
            } else {
                // Pause for about 30 seconds, then longer each time it happens again.
                pauseLength = pauseLength == 0 ? Int(30 / interval) : min(pauseLength * 2, Int(600 / interval))
                pausedFrames = pauseLength
                Self.logger.notice(
                    "Frame interpolation paused: it can't keep up at \(target, format: .fixed(precision: 0)) fps")
            }
        } else if rateDivisor > 1, pairsMeasured >= raiseAfterPairs, interpolationLoad < 0.25 {
            pairsMeasured = 0
            rateDivisor /= 2
            lastStepRaised = true
            let raised = requested / rateDivisor
            Self.logger.notice(
                "Frame interpolation has headroom; raising to \(raised, format: .fixed(precision: 0)) fps")
        }
    }

    /// Frames between `previous` and `next` on a `rate` fps grid. Uses the low-latency
    /// interpolator (takes the decoder's biplanar 4:2:0; full conversion needs RGBA) at quarter
    /// phases, so each frame lands within an eighth of its time.
    @available(macOS 26.0, *)
    private func interpolate(from previous: VideoFrame, to next: VideoFrame, rate: Double) async -> [VideoFrame] {
        #if targetEnvironment(simulator)
        // The Simulator SDK has no VideoToolbox frame processors; playback continues unenhanced.
        return []
        #else
        let start = previous.presentationTime
        let interval = next.presentationTime - start
        // Skip gaps and discontinuities, and sources already at the rate.
        guard interval > 0, interval < 0.25, rate * interval > 1.2 else { return [] }
        let step = 1 / rate
        var times: [Double] = []
        var k = (start / step + 1e-3).rounded(.up)
        while k * step < next.presentationTime - 0.25 * step, times.count < 7 {
            times.append(k * step)
            k += 1
        }
        // Snap to the processor's phases, dropping times that collapse together.
        var phases: [Float] = []
        var phaseTimes: [Double] = []
        for time in times {
            let phase = (Float((time - start) / interval) * Self.phaseSteps).rounded() / Self.phaseSteps
            guard phase > 0, phase < 1, phase != phases.last else { continue }
            phases.append(phase)
            phaseTimes.append(start + Double(phase) * interval)
        }
        guard !phases.isEmpty else { return [] }

        let source = previous.pixelBuffer
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        guard CVPixelBufferGetWidth(next.pixelBuffer) == width, CVPixelBufferGetHeight(next.pixelBuffer) == height
        else { return [] }
        let key = "interpolate \(width)×\(height) \(Self.fourCC(format))"
        if interpolator?.key != key {
            interpolator = nil
            guard !unavailable.contains(key) else { return [] }
            let configuration = VTLowLatencyFrameInterpolationConfiguration.isSupported
                ? VTLowLatencyFrameInterpolationConfiguration(
                    frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: Int(Self.phaseSteps).trailingZeroBitCount)
                : nil
            guard let configuration,
                  let working = Self.workingFormat(for: format, supported: configuration.supportedPixelFormats),
                  let stage = makeStage(
                    configuration, key: key, attributes: configuration.destinationPixelBufferAttributes,
                    sourceAttributes: configuration.sourcePixelBufferAttributes,
                    width: width, height: height, format: working)
            else {
                reportUnavailable(key, supported: configuration?.supportedPixelFormats)
                return []
            }
            interpolator = stage
        }
        guard let stage = interpolator,
              let previousPixels = sourcePixels(source, for: stage),
              let nextPixels = sourcePixels(next.pixelBuffer, for: stage),
              let previousFrame = VTFrameProcessorFrame(buffer: previousPixels, presentationTimeStamp: previous.time),
              let nextFrame = VTFrameProcessorFrame(buffer: nextPixels, presentationTimeStamp: next.time)
        else { return [] }
        var buffers: [CVPixelBuffer] = []
        var destinations: [VTFrameProcessorFrame] = []
        for time in phaseTimes {
            guard let buffer = stage.makeBuffer(),
                  let frame = VTFrameProcessorFrame(
                    buffer: buffer, presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 90_000))
            else { return [] }
            buffers.append(buffer)
            destinations.append(frame)
        }
        guard let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: nextFrame, previousFrame: previousFrame, interpolationPhase: phases,
                destinationFrames: destinations),
              await run(stage, parameters)
        else { return [] }
        return zip(buffers, phaseTimes).map { buffer, time in
            CVBufferPropagateAttachments(source, buffer)
            return previous.replacingPixels(buffer).retimed(by: time - start)
        }
        #endif
    }

    /// Two interpolation levels divide the interval into four phases.
    private static let phaseSteps: Float = 4

    // MARK: - Sessions

    /// The format a processor taking `supported` formats runs `format` in: the format
    /// itself, or for software-decoded planar 4:2:0, its biplanar equivalent.
    private static func workingFormat(for format: OSType, supported: [OSType]) -> OSType? {
        if supported.contains(format) { return format }
        let biplanar: OSType? = switch format {
        case kCVPixelFormatType_420YpCbCr8Planar: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        default: nil
        }
        return biplanar.flatMap { supported.contains($0) ? $0 : nil }
    }

    private var transferSession: VTPixelTransferSession?

    /// Supplies the configured source format and padding, copying only when needed.
    private func sourcePixels(_ buffer: CVPixelBuffer, for stage: Stage) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let attributes = stage.sourceAttributes
        guard width == (attributes[kCVPixelBufferWidthKey as String] as? Int ?? width),
              height == (attributes[kCVPixelBufferHeightKey as String] as? Int ?? height)
        else { return nil }
        var left = 0, right = 0, top = 0, bottom = 0
        CVPixelBufferGetExtendedPixels(buffer, &left, &right, &top, &bottom)
        if CVPixelBufferGetPixelFormatType(buffer) == stage.format, CVPixelBufferGetIOSurface(buffer) != nil,
           left >= (attributes[kCVPixelBufferExtendedPixelsLeftKey as String] as? Int ?? 0),
           right >= (attributes[kCVPixelBufferExtendedPixelsRightKey as String] as? Int ?? 0),
           top >= (attributes[kCVPixelBufferExtendedPixelsTopKey as String] as? Int ?? 0),
           bottom >= (attributes[kCVPixelBufferExtendedPixelsBottomKey as String] as? Int ?? 0) {
            return buffer
        }
        if transferSession == nil {
            var session: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr
            else { return nil }
            transferSession = session
        }
        if stage.sourcePool == nil {
            stage.sourcePool = Self.makePool(
                attributes: attributes, width: width, height: height, format: stage.format)
        }
        var output: CVPixelBuffer?
        guard let session = transferSession, let pool = stage.sourcePool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output
        else { return nil }
        if VTPixelTransferSessionTransferImage(session, from: buffer, to: output) != noErr {
            // iOS can invalidate the session while the app is in the background; try a new one.
            transferSession = nil
            var replacement: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &replacement) == noErr,
                  let replacement,
                  VTPixelTransferSessionTransferImage(replacement, from: buffer, to: output) == noErr
            else { return nil }
            transferSession = replacement
        }
        guard CVPixelBufferFillExtendedPixels(output) == kCVReturnSuccess else { return nil }
        CVBufferPropagateAttachments(buffer, output)
        return output
    }

    /// Remembers that `key` can't run, so it isn't retried every frame, and says why.
    private func reportUnavailable(_ key: String, supported formats: [OSType]?, factors: [Float]? = nil) {
        unavailable.insert(key)
        var detail = ""
        if let formats { detail += " Supported formats: \(formats.map(Self.fourCC).joined(separator: ", "))." }
        if let factors { detail += " Supported scale factors: \(factors)." }
        Self.logger.notice("\(key, privacy: .public) is unavailable.\(detail, privacy: .public)")
        RenderFallbacks.shared.record(key, reason: detail.isEmpty ? "not supported here" : String(detail.dropFirst()))
    }

    private static func fourCC(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
        return bytes.allSatisfy { (32...126).contains($0) } ? String(decoding: bytes, as: UTF8.self) : String(code)
    }

    private func makeStage(
        _ configuration: any VTFrameProcessorConfiguration, key: String, attributes: [String: Any],
        sourceAttributes: [String: Any],
        width: Int, height: Int, format: OSType, previousFrameCount: Int = 0, scaleFactor: Float = 1
    ) -> Stage? {
        let processor = VTFrameProcessor()
        do {
            try processor.startSession(configuration: configuration)
        } catch {
            Self.logger.error("Could not start \(key, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let pool = Self.makePool(attributes: attributes, width: width, height: height, format: format) else {
            processor.endSession()
            return nil
        }
        Self.logger.notice("Started \(key, privacy: .public)")
        return Stage(processor: processor, key: key, pool: pool, format: format,
                     previousFrameCount: previousFrameCount, scaleFactor: scaleFactor, sourceAttributes: sourceAttributes)
    }

    private static func makePool(
        attributes: [String: Any], width: Int, height: Int, format: OSType
    ) -> CVPixelBufferPool? {
        var pixelAttributes = attributes
        pixelAttributes[kCVPixelBufferWidthKey as String] = width
        pixelAttributes[kCVPixelBufferHeightKey as String] = height
        pixelAttributes[kCVPixelBufferPixelFormatTypeKey as String] = format
        if pixelAttributes[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            pixelAttributes[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        }
        pixelAttributes[kCVPixelBufferMetalCompatibilityKey as String] = true
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, pixelAttributes as CFDictionary, &pool) == kCVReturnSuccess
        else { return nil }
        return pool
    }

    private func run(_ stage: Stage, _ parameters: any VTFrameProcessorParameters) async -> Bool {
        let processor = stage.processor
        let error: Error? = await withCheckedContinuation { continuation in
            processor.process(parameters: parameters) { _, error in
                continuation.resume(returning: error)
            }
        }
        if let error {
            Self.logger.error("\(stage.key, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        return true
    }
}

@available(macOS 26.0, *)
private extension VideoEnhancer.Stage {
    func makeBuffer() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }
}

/// Turns a per-frame stage off while it exceeds its share of each frame interval, retrying
/// later and waiting longer each time. Shares are measured, not assumed from hardware.
private struct StageGovernor {
    private static let logger = Logger(subsystem: "VidCore", category: "Enhancement")
    /// The share of a frame interval one stage may take on average.
    private static let limit = 0.4

    let name: String
    private var load = 0.0
    private var samples = 0
    private var pausedFrames = 0
    private var pauseLength = 0

    init(name: String) { self.name = name }

    mutating func admits() -> Bool {
        guard pausedFrames > 0 else { return true }
        pausedFrames -= 1
        if pausedFrames == 0 {
            samples = 0
            let name = name
            Self.logger.notice("\(name, privacy: .public) resuming")
        }
        return false
    }

    mutating func record(_ elapsed: Double, interval: Double) {
        // Ignore sub-4ms PTS jitter so tiny intervals neither overflow Int nor pause for millions of frames.
        guard interval >= 1.0 / 240.0, interval < 0.25 else { return }
        let share = elapsed / interval
        // The first frames after a start include the model warming up.
        load = samples <= 4 ? share : 0.9 * load + 0.1 * share
        samples += 1
        guard samples >= 16, load > Self.limit else { return }
        samples = 0
        pauseLength = pauseLength == 0 ? Int(30 / interval) : min(pauseLength * 2, Int(600 / interval))
        pausedFrames = pauseLength
        let name = name
        let percent = Int(load * 100)
        Self.logger.notice("\(name, privacy: .public) paused: it takes \(percent)% of each frame interval")
    }
}

private extension VideoFrame {
    var time: CMTime { CMTime(seconds: presentationTime, preferredTimescale: 90_000) }
}
