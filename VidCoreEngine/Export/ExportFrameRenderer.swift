import CoreVideo
import Foundation
@preconcurrency import Metal
import simd

/// Draws export frames through playback's renderer and processor chain into a float canvas,
/// then converts to the encoder's Y'CbCr. No display: fixed encoding, no adaptive quality,
/// and neural upscaling waits for every prediction. Not thread-safe; owned by one exporter actor.
final class ExportFrameRenderer {
    enum Failure: LocalizedError {
        case metalUnavailable
        case pipeline(String)

        var errorDescription: String? {
            switch self {
            case .metalUnavailable: "Metal is not available."
            case .pipeline(let name): "The \(name) shader could not be built."
            }
        }
    }

    let engine: RenderingEngine
    let plan: ExportVideoPlan
    let picture: VideoPictureAdjustments
    private let geometry: VideoDisplayGeometry
    private let hints: VideoColorHints
    private let target: RenderTarget
    private let convertPipeline: MTLComputePipelineState
    private var outputPool = RenderingEngine.VideoOutputPool()
    private var frameIndex: UInt32 = 0
    /// The processing stages the last draw applied, in order, as the chain labels them.
    var lastStages: [String] = []
    /// Whether pictures skip the canvas; see `ExportFrameRenderer+Direct`.
    private(set) var directPath = DirectPath.off

    init(
        plan: ExportVideoPlan, picture: VideoPictureAdjustments, geometry: VideoDisplayGeometry,
        hints: VideoColorHints, offline: Bool = true
    ) throws {
        guard let engine = RenderingEngine() else { throw Failure.metalUnavailable }
        guard let convertPipeline = engine.device.computePipeline("exportYCbCr", in: engine.library) else {
            throw Failure.pipeline("export conversion")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: plan.width, height: plan.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        guard let canvas = engine.device.makeTexture(descriptor: descriptor) else { throw Failure.metalUnavailable }
        canvas.label = "Export Canvas"

        self.engine = engine
        self.plan = plan
        self.geometry = geometry
        self.hints = hints
        self.convertPipeline = convertPipeline
        self.picture = Self.exportPicture(picture, plan: plan, offline: offline)
        directPath = Self.directPath(
            picture: self.picture, geometry: geometry, hints: hints, plan: plan)
        // Every requested stage is applied to every picture in offline exports; live streaming
        // allows adaptive quality under GPU load.
        engine.processor.offline = offline
        // HDR is written as signalled (10,000 nits skips tone mapping); SDR is tone mapped
        // to SDR reference white.
        target = RenderTarget(
            texture: canvas,
            displayPeakNits: plan.color.isHDR ? 10000 : ToneMapping.sdrPeakNits,
            colorSpace: plan.renderColorSpace,
            outputMode: plan.outputMode,
            gamut: plan.gamut)
    }

    /// Strips display-only playback settings (comparison view, adaptive quality, peak override)
    /// and, for Dolby Vision, black-bar cropping its RPU can't follow.
    static func exportPicture(
        _ picture: VideoPictureAdjustments, plan: ExportVideoPlan, offline: Bool = true
    ) -> VideoPictureAdjustments {
        var picture = picture
        picture.comparison = .off
        if offline {
            picture.processing.adaptiveQuality = false
        }
        picture.processing.hdrTargetPeakNits = 0
        if plan.color == .dolbyVision {
            // The RPU carries Level 5 for players to use, so the pictures keep every row.
            picture.processing.blackBars = .off
        }
        return picture
    }

    var canvas: MTLTexture { target.texture }

    /// Reconstructs a Profile 5 or FEL frame on `engine`'s queue, returning it with the
    /// uncommitted command buffer so `draw`/`encode` append without a CPU-GPU sync stall.
    func reconstruct(_ frame: VideoFrame) throws -> (frame: VideoFrame, commandBuffer: MTLCommandBuffer?) {
        if frame.reconstructedSignal { return (frame, nil) }
        if frame.doviProfile == 5 {
            guard let reconstructed = engine.reconstructProfile5(frame) else { return (frame, nil) }
            return (frame.withReconstructedPixels(reconstructed.pixelBuffer), reconstructed.commandBuffer)
        }
        if let enhancement = frame.enhancement {
            guard let reconstructed = engine.reconstructFEL(frame, enhancement: enhancement) else {
                throw ExportError.processingFailed(
                    time: frame.presentationTime, reason: "Dolby Vision FEL reconstruction failed.")
            }
            return (frame.withReconstructedPixels(reconstructed.pixelBuffer), reconstructed.commandBuffer)
        }
        return (frame, nil)
    }

    /// Draws `frame` into the canvas; `upcoming` frames start neural predictions meanwhile.
    /// Throws when a requested stage fails rather than drawing without it.
    func draw(
        _ frame: VideoFrame, upcoming: [VideoFrame], into existing: MTLCommandBuffer? = nil
    ) throws -> MTLCommandBuffer? {
        let time = frame.presentationTime
        let frame = frame.deinterlace == nil
            ? DeinterlaceSequencer.still(frame, settings: picture.deinterlace) : frame
        let commandBuffer = engine.render(
            frame, to: target, geometry: geometry, hints: hints, picture: picture,
            upcoming: upcoming.map { ($0, Double.infinity) }, into: existing)
        try Task.checkCancellation()
        if let failure = engine.processor.takeOfflineFailure() {
            throw ExportError.processingFailed(time: time, reason: failure)
        }
        let chain = engine.processor.statistics.chain
        lastStages = chain.isEmpty ? [] : chain.components(separatedBy: " · ")
        return commandBuffer
    }

    /// Draws `frame` and converts to a new colour-tagged buffer in the plan's format. The
    /// conversion dithers to the encoder's depth; pixels are valid once the command buffer completes.
    func encode(
        _ frame: VideoFrame, upcoming: [VideoFrame], into existing: MTLCommandBuffer? = nil
    ) throws -> EncodedPicture? {
        if directPath == .eligible {
            if qualifiesForDirectPath(frame) {
                try Task.checkCancellation()
                return directPicture(frame, into: existing)
            }
            directPath = .off
        }
        guard let commandBuffer = try draw(frame, upcoming: upcoming, into: existing),
              let output = engine.makeVideoOutput(
                  width: plan.width, height: plan.height, pixelFormat: plan.pixelFormat,
                  attachmentsFrom: frame.pixelBuffer, pool: &outputPool),
              let format = PlaneFormat(plan.pixelFormat),
              let planes = engine.makeTextures(output, format: format, usage: .shaderWrite),
              planes.count == 2,
              let encoder = commandBuffer.makeComputeCommandEncoder()
        else { return nil }
        Self.tag(output, plan: plan)

        frameIndex &+= 1
        var parameters = ExportConvertParameters()
        parameters.rgbToYCbCr = plan.rgbToYCbCr
        parameters.codeScale = Float(1 << (plan.bitDepth - 8))
        parameters.maxCode = Float((1 << plan.bitDepth) - 1)
        parameters.storageScale = plan.bitDepth == 8 ? 1 / 255 : 64 / 65535
        parameters.transferExponent = plan.transferExponent
        parameters.chroma422 = plan.chroma422 ? 1 : 0
        parameters.dither = picture.processing.dither == .off ? 0 : 1
        parameters.frameIndex = frameIndex
        parameters.chromaTopLeft = plan.chromaTopLeft ? 1 : 0

        encoder.label = "Export Y'CbCr"
        encoder.setComputePipelineState(convertPipeline)
        encoder.setTexture(canvas, index: 0)
        encoder.setTexture(CVMetalTextureGetTexture(planes[0]), index: 1)
        let chroma = CVMetalTextureGetTexture(planes[1])
        encoder.setTexture(chroma, index: 2)
        encoder.setBytes(&parameters, length: MemoryLayout<ExportConvertParameters>.stride, index: 0)
        let width = chroma?.width ?? plan.width / 2
        let height = chroma?.height ?? plan.height / 2
        encoder.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
        commandBuffer.retain(untilCompleted: planes, output)
        engine.flushTextureCacheIfNeeded()
        return EncodedPicture(pixelBuffer: output, commandBuffer: commandBuffer)
    }

    static func tag(_ buffer: CVPixelBuffer, plan: ExportVideoPlan) {
        CVBufferRemoveAllAttachments(buffer)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, plan.cvColorPrimaries, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, plan.cvTransferFunction, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, plan.cvYCbCrMatrix, .shouldPropagate)
        CVBufferSetAttachment(
            buffer, kCVImageBufferChromaLocationTopFieldKey, plan.cvChromaLocation, .shouldPropagate)
    }
}
