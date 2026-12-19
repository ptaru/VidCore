import CoreImage
import CoreVideo
import IOSurface
@preconcurrency import Metal
import QuartzCore
import simd

/// Stream-level colour description, used where a pixel buffer carries no tags of its own.
public struct VideoColorHints: Sendable, Equatable {
    /// AVCOL_SPC_* matrix coefficients (2 = unspecified).
    public var matrix = 2
    /// AVCOL_PRI_* primaries (2 = unspecified).
    public var primaries = 2
    /// Whether samples use the full code range (AVCOL_RANGE_JPEG).
    public var isFullRange = false
    /// Coded height, to tell SD from HD when tags are missing.
    public var height = 0
    /// HDR10 content peak in nits (MaxCLL, mastering display peak, or 1000).
    public var contentPeakNits: Float = 1000

    public init() {}

    public init(_ info: VideoInfo) {
        matrix = info.colorSpace
        primaries = info.colorPrimaries
        isFullRange = info.colorRange == 2
        height = info.height
        contentPeakNits = info.contentPeakNits
    }
}

public struct RenderTarget {
    public let texture: MTLTexture
    /// Target peak in nits for tone mapping and Dolby Vision trim selection.
    public let displayPeakNits: Float
    /// Selects the shader output encoding and tags the Core Image fallback.
    public let colorSpace: CGColorSpace?
    /// Texture pixels per view point. The picture is placed on whole points.
    public var pointScale: Double = 1
    public var fillsViewport = false
    /// Where the picture sits in the target when it does not fill it; `.fit` letterboxes.
    public var framing = VideoViewFraming.fit
    /// Seconds available per drawn frame, for adaptive processing quality.
    var frameBudget: Double?
    /// Replaces the encoding `OutputMode(target:)` infers from colour space and pixel format,
    /// e.g. SDR written unquantised into a float texture for export.
    var outputMode: OutputMode?
    /// The primaries tone-mapped HDR is written in.
    var gamut = OutputGamut.displayP3

    public init(
        texture: MTLTexture,
        displayPeakNits: Float,
        colorSpace: CGColorSpace?,
        pointScale: Double = 1,
        fillsViewport: Bool = false
    ) {
        self.texture = texture
        self.displayPeakNits = displayPeakNits
        self.colorSpace = colorSpace
        self.pointScale = pointScale
        self.fillsViewport = fillsViewport
    }

    init(
        texture: MTLTexture,
        displayPeakNits: Float,
        colorSpace: CGColorSpace?,
        pointScale: Double = 1,
        fillsViewport: Bool = false,
        framing: VideoViewFraming = .fit,
        frameBudget: Double? = nil,
        outputMode: OutputMode? = nil,
        gamut: OutputGamut = .displayP3
    ) {
        self.texture = texture
        self.displayPeakNits = displayPeakNits
        self.colorSpace = colorSpace
        self.pointScale = pointScale
        self.fillsViewport = fillsViewport
        self.framing = framing
        self.frameBudget = frameBudget
        self.outputMode = outputMode
        self.gamut = gamut
    }
}

/// Primaries for tone-mapped HDR output: Display P3 for the screen, BT.709 for SDR video files.
enum OutputGamut: Sendable {
    case displayP3
    case bt709

    /// Linear Display P3 to linear output primaries.
    var fromDisplayP3: simd_float3x3 {
        switch self {
        case .displayP3: matrix_identity_float3x3
        case .bt709: RenderingEngine.bt709ToDisplayP3.inverse
        }
    }
}

/// A reconstructed picture whose GPU work is encoded but not committed; pixels are valid
/// once the command buffer completes.
struct EncodedPicture {
    let pixelBuffer: CVPixelBuffer
    let commandBuffer: MTLCommandBuffer
}

/// Samples decoded pixel buffers in place through `CVMetalTextureCache` and converts them in one
/// fragment pass specialised per layout, signal and output; optional processing (chroma
/// upscaling, scaling, debanding, user shaders, peak detection) runs ahead via ``PictureProcessor``.
/// Native formats are biplanar 4:2:0/4:2:2/4:4:4 at 8/10/16 bits (video or full range) and triplanar
/// 8-bit I420; anything else goes through Core Image. SDR writes R'G'B' into a layer tagged with the
/// content's colour space; HDR writes native 10-bit PQ/HLG with presenter EDR metadata, or Metal
/// Dolby Vision Profile 5 reshaping and trims before PQ; HDR screenshots use extended-linear
/// Display P3 float16 (1.0 = 100 nits) plus a BT.2390 SDR render. Not thread-safe: one rendering thread.
public final class RenderingEngine {
    // MARK: - Properties

    public let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let library: MTLLibrary
    let vertexFunction: MTLFunction
    let textureCache: CVMetalTextureCache
    lazy var ciContext = CIContext(
        mtlDevice: device, options: [.cacheIntermediates: false]
    )
    var pipelines: [PipelineKey: MTLRenderPipelineState] = [:]
    var fallbackTexture: MTLTexture?
    /// The `GPUResourceBudget.trimGeneration` last applied.
    var trimGeneration = 0
    var framesSinceCacheFlush = 0
    lazy var profile5Pipeline = device.computePipeline("reconstructProfile5", in: library)
    lazy var felPipeline = device.computePipeline("reconstructFEL", in: library)
    lazy var maskPQPipeline = device.computePipeline("maskPQ420", in: library)
    lazy var orientationPipeline = device.computePipeline("orientVideo420", in: library)
    lazy var rgbToVideo420Pipeline = device.computePipeline("encodeRGBToVideo420", in: library)
    lazy var bwdifPipeline = device.computePipeline("bwdifPlane", in: library)
    let processor: PictureProcessor
    let userShaders: UserShaderCache
    let luts: CalibrationLUTCache
    lazy var barDetector = BlackBarDetector(device: device, library: library)
    lazy var blueNoiseTexture: MTLTexture? = Self.makeBlueNoiseTexture(device: device)
    lazy var errorDiffusionPipeline: MTLComputePipelineState? = {
        device.computePipeline("errorDiffuseSierraLite", in: library)
    }()
    var copyPipelines: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    var errorDiffusionTexture: MTLTexture?
    /// Counts draws, for temporal dithering.
    var drawIndex: UInt32 = 0
    var lastReportedCropAspect: Double = 1.0
    var onCropAspectChanged: (@Sendable (Double) -> Void)?
    var onBlackBarsUpdated: (@Sendable () -> Void)?
    var isPaused = false
    var fillsBounds = false
    #if DEBUG
    let reconstructionStatistics: DolbyVisionReconstructionStatistics?
    #endif
    struct VideoOutputPool {
        #if DEBUG
        var surfaces: Set<UInt32> = []
        #endif
        var pool: CVPixelBufferPool?
        var size = SIMD2<Int>.zero
        var format: OSType = 0
    }
    var pqOutputPool = VideoOutputPool()
    var orientedOutputPool = VideoOutputPool()
    var deinterlacedOutputPool = VideoOutputPool()
    /// Alternates the FEL dither pattern between frames.
    var felDitherPhase: UInt32 = 0

    /// Description of the most recent render path, for diagnostics.
    var renderMode = "Idle"

    /// The processing chain's state. Safe to read from any thread.
    var processingStatistics: PictureProcessingStatistics { processor.statistics }

    // MARK: - Initialization

    /// Creates an engine on the default Metal device; `nil` if Metal or the shader library is unavailable.
    public convenience init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.init(
            device: device,
            reconstructionStatistics: nil,
            shaderDirectory: UserShaderLibrary.directory,
            lutDirectory: CalibrationLUTLibrary.directory
        )
    }

    init?(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        reconstructionStatistics: DolbyVisionReconstructionStatistics? = nil,
        shaderDirectory: URL = UserShaderLibrary.directory,
        lutDirectory: URL = CalibrationLUTLibrary.directory
    ) {
        #if DEBUG
        self.reconstructionStatistics = reconstructionStatistics
        #endif
        guard let device,
            let commandQueue = device.makeCommandQueue()
        else {
            return nil
        }
        let library: MTLLibrary
        do {
            library = try device.makeDefaultLibrary(bundle: Bundle(for: RenderingEngine.self))
        } catch {
            return nil
        }
        guard let vertexFunction = library.makeFunction(name: "videoVertex") else {
            return nil
        }

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
            == kCVReturnSuccess, let cache
        else {
            return nil
        }

        self.device = device
        self.commandQueue = commandQueue
        self.library = library
        self.vertexFunction = vertexFunction
        self.textureCache = cache
        userShaders = UserShaderCache(device: device, directory: shaderDirectory)
        processor = PictureProcessor(device: device, library: library, userShaders: userShaders)
        luts = CalibrationLUTCache(device: device, directory: lutDirectory)
        commandQueue.label = "VidCore.VideoRendering"
    }

    func setShaderCompilationHandler(_ handler: @escaping @Sendable (String) -> Void) {
        userShaders.setCompilationHandler(handler)
    }

    func setNeuralModelLoadHandler(_ handler: @escaping @Sendable (String) -> Void) {
        processor.neuralModels.setLoadHandler(handler)
    }

    func setLUTLoadHandler(_ handler: @escaping @Sendable (String) -> Void) {
        luts.setLoadHandler(handler)
    }

    // MARK: - Rendering

    /// Encodes `frame`, aspect-fit and letterboxed in black, into `target`. Invalid geometry
    /// aspect uses the buffer size; `hints` supply colour tags for untagged buffers; `upcoming`
    /// frames let a neural upscaler start ahead of time. Returns the caller-committed command buffer.
    public func render(
        _ frame: VideoFrame, to target: RenderTarget, geometry: VideoDisplayGeometry,
        hints: VideoColorHints, picture: VideoPictureAdjustments = .init()
    ) -> MTLCommandBuffer? {
        render(
            frame, to: target, geometry: geometry, hints: hints, picture: picture,
            blending: nil, upcoming: [], updatesAnalysis: true)
    }

    func render(
        _ frame: VideoFrame, to target: RenderTarget, geometry: VideoDisplayGeometry,
        hints: VideoColorHints, picture: VideoPictureAdjustments = .init(),
        blending next: (frame: VideoFrame, weight: Float)? = nil,
        upcoming: [(frame: VideoFrame, deadline: Double)] = [],
        updatesAnalysis: Bool = true,
        into existing: MTLCommandBuffer? = nil
    ) -> MTLCommandBuffer? {
        defer { prefetchNeural(upcoming) }
        applyResourceBudget()
        let blend = next.flatMap { $0.weight > 0.002 ? $0 : nil }
        switch picture.comparison {
        case .bypass:
            guard let commandBuffer = encode(
                frame.unenhanced, to: target, geometry: geometry, hints: hints,
                picture: picture.bypassed(preservingCrop: false), into: existing, updatesAnalysis: updatesAnalysis)
            else { return nil }
            renderMode += " · Bypassed"
            return commandBuffer

        case .split(let split):
            let clamped = min(max(split, 0), 1)
            let splitX = Int((clamped * Double(target.texture.width)).rounded())
            guard let commandBuffer = encode(
                frame, to: target, geometry: geometry, hints: hints, picture: picture,
                into: existing, updatesAnalysis: updatesAnalysis, allowsErrorDiffusion: blend == nil,
                scissorXRange: splitX..<target.texture.width)
            else { return nil }
            let mode = renderMode
            if let next = blend {
                _ = encode(
                    next.frame, to: target, geometry: geometry, hints: hints, picture: picture,
                    into: commandBuffer, loadsExisting: true, blendWeight: min(next.weight, 1),
                    scissorXRange: splitX..<target.texture.width)
            }
            if splitX > 0 {
                _ = encode(
                    frame.unenhanced, to: target, geometry: geometry, hints: hints,
                    picture: picture.bypassed(preservingCrop: true),
                    into: commandBuffer, loadsExisting: true, processPicture: false,
                    scissorXRange: 0..<splitX)
            }
            renderMode = mode + " · Split Compare"
            return commandBuffer

        case .off:
            guard let commandBuffer = encode(
                frame, to: target, geometry: geometry, hints: hints, picture: picture,
                into: existing, updatesAnalysis: updatesAnalysis, allowsErrorDiffusion: blend == nil)
            else { return nil }
            // Smooth motion: draw the next frame over this one, weighted by how much of
            // the refresh it covers.
            if let next = blend {
                let mode = renderMode
                if encode(next.frame, to: target, geometry: geometry, hints: hints, picture: picture,
                          into: commandBuffer, loadsExisting: true, blendWeight: min(next.weight, 1)) != nil {
                    renderMode = mode + String(format: " · Blend %.0f%%", next.weight * 100)
                } else {
                    renderMode = mode
                }
            }
            return commandBuffer
        }
    }

    /// Encodes one frame's draw. `loadsExisting` draws over existing content in `commandBuffer`;
    /// `blendWeight` mixes in at that weight.
    func encode(
        _ frame: VideoFrame, to target: RenderTarget, geometry: VideoDisplayGeometry,
        hints: VideoColorHints, picture: VideoPictureAdjustments,
        into existing: MTLCommandBuffer? = nil, loadsExisting: Bool = false,
        blendWeight: Float? = nil, processPicture: Bool = true, updatesAnalysis: Bool = true,
        allowsErrorDiffusion: Bool = true,
        scissorXRange: Range<Int>? = nil
    ) -> MTLCommandBuffer? {
        // Neural input expects a standard pixel buffer; plane hooks scale low-aligned planes on
        // the GPU (see encodePlaneHooks), while ordinary draws sample them directly.
        let processing = picture.processing
        let standard = processing.neuralModel != nil
        let frame = standard ? frame.withStandardPlanes : frame
        var pixelBuffer = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let aspect = geometry.aspectRatio.isFinite && geometry.aspectRatio > 0
            ? geometry.aspectRatio : Double(width) / Double(height)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)

        guard let planeFormat = PlaneFormat(pixelFormat),
            let commandBuffer = existing ?? commandQueue.makeCommandBuffer()
        else {
            guard existing == nil else { return nil }
            return renderWithCoreImage(
                pixelBuffer, to: target, aspect: aspect, geometry: geometry, picture: picture)
        }
        // Deinterlacing runs ahead of the draw in the same command buffer.
        var deinterlaceLabel = ""
        if let field = frame.deinterlace,
           let output = encodeDeinterlace(
               frame, field: field, interpolation: picture.deinterlace.interpolation,
               format: planeFormat, into: commandBuffer) {
            pixelBuffer = output
            deinterlaceLabel = field.weavesPrevious ? " · Field Match"
                : field.isSpatialOnly ? " · bwdif (spatial)"
                : picture.deinterlace.interpolation == .clean ? " · bwdif (clean motion)" : " · bwdif"
        }
        guard let planes = makeTextures(pixelBuffer, format: planeFormat) else {
            if FFmpegVideoFrame.privatePlanarDepth(pixelFormat) > 0 {
                let fallback = frame.withStandardPlanes
                guard fallback.pixelBuffer !== frame.pixelBuffer else { return nil }
                return encode(
                    fallback, to: target, geometry: geometry,
                    hints: hints, picture: picture, into: commandBuffer, loadsExisting: loadsExisting,
                    blendWeight: blendWeight, processPicture: processPicture, updatesAnalysis: updatesAnalysis,
                    allowsErrorDiffusion: allowsErrorDiffusion, scissorXRange: scissorXRange)
            }
            guard existing == nil else { return nil }
            return renderWithCoreImage(
                frame.pixelBuffer, to: target, aspect: aspect, geometry: geometry, picture: picture)
        }

        let signal = Signal(frame)
        let fullRange = planeFormat.isFullRange ?? hints.isFullRange
        let matrix = YCbCrMatrix(pixelBuffer, hints: hints, signal: signal)
        // BT.2020 SDR uses the BT.709-family curve. PQ and HLG use their own transfer pair.
        let constantLuminance = matrix == .bt2020Constant && !frame.reconstructedSignal
            && planeFormat.layout != .packed && signal != .doVi
            && (signal != .sdr || [0, 1, 2, 6, 14, 15].contains(frame.colorTransfer))
        var uniforms = VideoUniforms()
        if signal == .doVi {
            // IPT is consumed as raw full-range codes normalized to the base layer depth.
            let scale = planeFormat.codeScale / planeFormat.maxCode
            uniforms.yuvToRgb = simd_float3x3(diagonal: SIMD3(repeating: scale))
        } else {
            (uniforms.yuvToRgb, uniforms.yuvOffset) = planeFormat.conversion(
                matrix: matrix, fullRange: fullRange, constantLuminance: constantLuminance)
        }
        let primaryDraw = !loadsExisting && updatesAnalysis
        let outputMode = OutputMode(target: target)
        uniforms.toDisplayP3 = target.gamut.fromDisplayP3 * Self.toDisplayP3(signal: signal, hints: hints)
        uniforms.inputPeakNits = Self.inputPeakNits(for: frame, signal: signal, hints: hints)
        let outputPeak = processing.hdrTargetPeakNits > 0
            ? Float(min(max(processing.hdrTargetPeakNits, 80), 4000))
            : max(target.displayPeakNits, ToneMapping.sdrPeakNits)
        // SDR is encoded relative to 100 nits, so a higher target would clip the roll-off.
        uniforms.outputPeakNits = outputMode == .sdr ? min(outputPeak, ToneMapping.sdrPeakNits) : outputPeak
        uniforms.hdrContrastRecovery = Float(min(max(processing.hdrContrastRecovery, 0), 1))
        uniforms.hdrHighlightDesaturation = Float(min(max(processing.hdrHighlightDesaturation, 0), 1))
        uniforms.picture = picture.shaderValues
        if (planeFormat.layout == .biplanar || planeFormat.layout == .triplanar),
           CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 {
            let chromaW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let chromaH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            let subsampledX = chromaW * 2 == width
            let subsampledY = chromaH * 2 == height
            if (subsampledX || subsampledY), let shift = Self.centeredChromaShift(for: pixelBuffer) {
                let adjusted = SIMD2<Float>(subsampledX ? shift.x : 0, subsampledY ? shift.y : 0)
                uniforms.chromaOffset = adjusted / SIMD2(Float(chromaW), Float(chromaH))
            }
        }
        drawIndex &+= 1
        uniforms.ditherLevels = Self.ditherLevels(for: target.texture.pixelFormat)
        uniforms.frameIndex = drawIndex
        uniforms.gamutCompression = processing.gamutCompression ? 1 : 0

        // Black bars: Level 5 active area when chosen and present, else measured on luma;
        // cropped by the quad's source rect and masked in the fragment.
        var bars: BlackBarDetector.Crop?
        let transform = geometry.vertexTransform
        let wantsBars = processing.cropBlackBars || processing.maskBlackBars
        if wantsBars, processing.blackBarSource == .metadata,
           let area = frame.activeArea?.rect(width: width, height: height) {
            bars = area
            if primaryDraw { barDetector.reset() }
        } else if wantsBars, transform.y == 0, transform.z == 0, signal != .doVi,
           planeFormat.layout != .packed,
           let luma = planes.first.flatMap(CVMetalTextureGetTexture) {
            if primaryDraw {
                let blackLevel: Float = fullRange ? 0 : 16.0 / 255.0
                barDetector.observe(
                    luma: luma, frame: frame.pixelBuffer, blackLevel: blackLevel, sampleScale: planeFormat.sampleScale,
                    immediate: isPaused, onCropUpdated: onBlackBarsUpdated, into: commandBuffer
                )
            }
            bars = barDetector.crop
        } else if primaryDraw {
            barDetector.reset()
        }
        let crop = processing.cropBlackBars ? bars ?? BlackBarDetector.uncropped : BlackBarDetector.uncropped
        let mask = processing.maskBlackBars ? bars ?? BlackBarDetector.uncropped : BlackBarDetector.uncropped
        uniforms.activeArea = SIMD4(mask.x, mask.y, mask.x + mask.z, mask.y + mask.w)
        if primaryDraw {
            let cropAspect = Double(crop.z) / max(Double(crop.w), 0.01)
            if abs(cropAspect - lastReportedCropAspect) > 0.01 {
                lastReportedCropAspect = cropAspect
                onCropAspectChanged?(cropAspect)
            }
        }
        let drawAspect = aspect * Double(crop.z) / Double(crop.w)

        // The processing chain, when active, replaces the planes with an R'G'B' texture at drawn size.
        var textures = planes.map { CVMetalTextureGetTexture($0)! }
        var layout = planeFormat.layout.rawValue
        var drawSignal = signal.rawValue
        // A measured peak sets the tone-mapping input or, with native PQ output, the layer's
        // EDR metadata (see MetalVideoPresenter).
        let usesPeak = outputMode == .pq
            || (outputMode != .hlg && uniforms.outputPeakNits < uniforms.inputPeakNits)
        let processed = processPicture ? processor.encode(
            PictureProcessor.Input(
                pixelBuffer: frame.pixelBuffer,
                planes: textures,
                decodedLumaOwner: pixelBuffer === frame.pixelBuffer ? planes[0] : nil,
                frameDuration: frame.sourceDuration,
                layout: layout, signal: signal.rawValue, constantLuminance: constantLuminance,
                yuvToRgb: uniforms.yuvToRgb, yuvOffset: uniforms.yuvOffset,
                chromaOffset: uniforms.chromaOffset, sampleScale: planeFormat.sampleScale,
                doviColorParams: signal == .doVi ? frame.doviMetadata?.colorParams : nil,
                doviComponents: signal == .doVi ? frame.doviMetadata?.reshapeComponents : nil,
                drawnSize: Self.drawnSize(geometry, aspect: drawAspect, target: target, crop: crop),
                targetSize: SIMD2(target.texture.width, target.texture.height),
                usesPeak: usesPeak,
                watermarkMatte: picture.watermarkMatte),
            settings: processing, primaryDraw: primaryDraw, into: commandBuffer) : nil
        if let processed {
            textures = [processed.texture]
            layout = PlaneFormat.Layout.rgb.rawValue
            drawSignal = processed.signal
            uniforms.chromaOffset = .zero
            if usesPeak, processing.dynamicPeakDetection, signal == .pq || signal == .doVi,
               let measured = processor.measuredPeakNits {
                uniforms.inputPeakNits = min(max(measured, ToneMapping.sdrPeakNits), 10000)
            }
        }

        // A LUT applies to the SDR or PQ signal (HLG has none).
        let lutName: String? = switch Signal(rawValue: drawSignal) {
        case .sdr: processing.sdrLUT
        case .pq, .doVi: processing.hdrLUT
        default: nil
        }
        let lut = luts.lut(named: lutName)
        if let lutName, !lutName.isEmpty, lut == nil {
            processor.failOffline(luts.failure(for: lutName).map { "The LUT \(lutName) could not be loaded: \($0)" }
                ?? "The LUT \(lutName) is not loaded.")
        }
        uniforms.lutSize = Float(lut?.size ?? 0)

        // Use the same dithering method for both inputs to a smooth-motion blend.
        let diffusion: (texture: MTLTexture, compute: MTLComputePipelineState, copy: MTLRenderPipelineState)?
        if processing.dither == .errorDiffusion, outputMode != .extendedLinear,
           uniforms.ditherLevels > 0, allowsErrorDiffusion, blendWeight == nil,
           let compute = errorDiffusionPipeline,
           let copy = copyPipeline(for: target.texture.pixelFormat),
           let intermediate = ensureErrorDiffusionTexture(
               width: target.texture.width, height: target.texture.height) {
            diffusion = (intermediate, compute, copy)
        } else {
            diffusion = nil
        }
        let drawDither = diffusion == nil ? Self.ditherMode(processing.dither) : UInt32(VIDEO_DITHER_OFF)
        let drawTexture = diffusion?.texture ?? target.texture
        let drawTarget = RenderTarget(
            texture: drawTexture,
            displayPeakNits: target.displayPeakNits,
            colorSpace: target.colorSpace,
            pointScale: target.pointScale,
            fillsViewport: target.fillsViewport,
            framing: target.framing,
            frameBudget: target.frameBudget,
            outputMode: target.outputMode,
            gamut: target.gamut)

        let key = PipelineKey(
            layout: layout, signal: drawSignal, outputMode: outputMode.rawValue,
            pixelFormat: drawTexture.pixelFormat, dither: drawDither,
            lut: lut != nil, blends: blendWeight != nil, constantLuminance: constantLuminance
        )
        let pass = Self.renderPass(clearing: drawTexture)
        if loadsExisting && diffusion == nil { pass.colorAttachments[0].loadAction = .load }
        guard let pipeline = pipeline(for: key),
            let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass)
        else {
            return nil
        }

        encoder.setRenderPipelineState(pipeline)
        if let blendWeight {
            encoder.setBlendColor(red: 0, green: 0, blue: 0, alpha: blendWeight)
        }
        if Self.setFraming(
            geometry, aspect: drawAspect, target: drawTarget, crop: crop,
            scissorXRange: scissorXRange, fillsBounds: fillsBounds, encoder: encoder) {
            for index in 0..<3 {
                encoder.setFragmentTexture(textures[min(index, textures.count - 1)], index: index)
            }
            if let lut { encoder.setFragmentTexture(lut.texture, index: 3) }
            if drawDither == UInt32(VIDEO_DITHER_BLUE_NOISE), let blueNoiseTexture {
                encoder.setFragmentTexture(blueNoiseTexture, index: 4)
            }
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VideoUniforms>.stride, index: 0)
            if drawSignal == Signal.doVi.rawValue, let dovi = frame.doviMetadata {
                dovi.colorParams.withUnsafeBytes {
                    encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1)
                }
                dovi.reshapeComponents.withUnsafeBytes {
                    encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2)
                }
            }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()

        if let diffusion {
            if let compute = commandBuffer.makeComputeCommandEncoder() {
                compute.setComputePipelineState(diffusion.compute)
                compute.setTexture(drawTexture, index: 0)
                var levels = uniforms.ditherLevels
                var frameIndex = uniforms.frameIndex
                compute.setBytes(&levels, length: MemoryLayout<Float>.size, index: 0)
                compute.setBytes(&frameIndex, length: MemoryLayout<UInt32>.size, index: 1)
                let strips = (drawTexture.height + 15) / 16
                let w = min(diffusion.compute.threadExecutionWidth, max(strips, 1))
                compute.dispatchThreads(
                    MTLSize(width: strips, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: w, height: 1, depth: 1))
                compute.endEncoding()
            }
            let copyPass = Self.renderPass(clearing: target.texture)
            if loadsExisting { copyPass.colorAttachments[0].loadAction = .load }
            if let copyEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: copyPass) {
                copyEncoder.setRenderPipelineState(diffusion.copy)
                if let scissorXRange {
                    let minX = max(0, scissorXRange.lowerBound)
                    let maxX = min(target.texture.width, scissorXRange.upperBound)
                    if maxX > minX {
                        copyEncoder.setScissorRect(MTLScissorRect(
                            x: minX, y: 0, width: maxX - minX, height: target.texture.height))
                        copyEncoder.setFragmentTexture(drawTexture, index: 0)
                        copyEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    }
                } else {
                    copyEncoder.setFragmentTexture(drawTexture, index: 0)
                    copyEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
                copyEncoder.endEncoding()
            }
        }

        // Cache textures are only valid while their CVMetalTexture is retained.
        let budget = target.frameBudget
        let chainActive = processed != nil
        commandBuffer.retain(untilCompleted: planes, pixelBuffer, textureCache)
        commandBuffer.addCompletedHandler { [processor] buffer in
            guard primaryDraw, buffer.status == .completed else { return }
            processor.recordFrame(
                gpuTime: buffer.gpuEndTime - buffer.gpuStartTime, budget: budget,
                chainActive: chainActive, adaptive: processing.adaptiveQuality)
        }
        flushTextureCacheIfNeeded()

        let encoding = signal == .doVi ? "IPTPQc2" : matrix.label + (fullRange ? " Full" : "")
        renderMode = "\(signal.label) · \(Self.fourCC(pixelFormat)) · \(encoding)"
            + outputMode.labelSuffix + deinterlaceLabel
        if crop != BlackBarDetector.uncropped {
            renderMode += String(
                format: " · Cropped to %.0f×%.0f", Double(crop.z) * Double(width), Double(crop.w) * Double(height))
        }
        if let lutName, lut != nil { renderMode += " · LUT \(lutName)" }
        return commandBuffer
    }

    /// Encodes a bwdif pass rebuilding the field `field` drops into a pooled buffer of the frame's
    /// format; `nil` for unsupported layouts, which draw as decoded.
    func encodeDeinterlace(
        _ frame: VideoFrame, field: DeinterlaceField,
        interpolation: VideoDeinterlaceInterpolation, format: PlaneFormat,
        into commandBuffer: MTLCommandBuffer
    ) -> CVPixelBuffer? {
        let source = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let pixelFormat = CVPixelBufferGetPixelFormatType(source)
        guard format.layout != .packed, height >= 4, let bwdifPipeline,
              let current = makeTextures(source, format: format)
        else { return nil }

        func neighbour(_ buffer: CVPixelBuffer?) -> [CVMetalTexture]? {
            guard let buffer, CVPixelBufferGetWidth(buffer) == width,
                  CVPixelBufferGetHeight(buffer) == height,
                  CVPixelBufferGetPixelFormatType(buffer) == pixelFormat
            else { return nil }
            return makeTextures(buffer, format: format)
        }
        let previous = neighbour(field.previous)
        let next = neighbour(field.next)
        let weave = field.weavesPrevious && previous != nil
        let spatialOnly = !weave && (previous == nil || next == nil)

        guard let output = makeVideoOutput(
            width: width, height: height, pixelFormat: pixelFormat,
            attachmentsFrom: source, pool: &deinterlacedOutputPool
        ),
              let destination = makeTextures(output, format: format, usage: .shaderWrite),
              let encoder = commandBuffer.makeComputeCommandEncoder()
        else { return nil }
        CVBufferRemoveAttachment(output, kCVImageBufferFieldCountKey)
        CVBufferRemoveAttachment(output, kCVImageBufferFieldDetailKey)

        encoder.label = "bwdif"
        encoder.setComputePipelineState(bwdifPipeline)
        for plane in current.indices {
            let texture = { (textures: [CVMetalTexture]?) in
                CVMetalTextureGetTexture(textures?[plane] ?? current[plane])
            }
            encoder.setTexture(texture(previous), index: 0)
            encoder.setTexture(texture(current), index: 1)
            encoder.setTexture(texture(next), index: 2)
            encoder.setTexture(texture(destination), index: 3)
            var parameters = BwdifParameters(
                keptField: Int32(field.keptField),
                keepsFirstField: field.keepsFirstField ? 1 : 0,
                spatialOnly: spatialOnly ? 1 : 0,
                codeScale: format.codeScale,
                maxCode: Int32(format.maxCode),
                weave: weave ? 1 : 0,
                spatialInMotion: interpolation == .clean ? 1 : 0
            )
            encoder.setBytes(&parameters, length: MemoryLayout<BwdifParameters>.stride, index: 0)
            encoder.dispatchThreads(
                MTLSize(
                    width: CVPixelBufferGetWidthOfPlane(source, plane),
                    height: CVPixelBufferGetHeightOfPlane(source, plane), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1)
            )
        }
        encoder.endEncoding()
        let textures = (previous ?? []) + current + (next ?? []) + destination
        commandBuffer.retain(untilCompleted: textures, source, output, field, textureCache)
        return output
    }

    func clear(_ texture: MTLTexture) -> MTLCommandBuffer? {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
            let encoder = commandBuffer.makeRenderCommandEncoder(
                descriptor: Self.renderPass(clearing: texture))
        else {
            return nil
        }
        encoder.endEncoding()
        return commandBuffer
    }

    /// Starts the neural upscaler on decoded frames queued after the one just drawn.
    /// Deinterlaced frames are left out: their planes are written at draw time.
    func prefetchNeural(_ upcoming: [(frame: VideoFrame, deadline: Double)]) {
        guard processor.prefetchesNeural else { return }
        for (frame, deadline) in upcoming where frame.deinterlace == nil && frame.reconstruction == nil {
            let pixelBuffer = frame.withStandardPlanes.pixelBuffer
            guard let format = PlaneFormat(CVPixelBufferGetPixelFormatType(pixelBuffer)),
                  let planes = makeTextures(pixelBuffer, format: format)
            else { continue }
            let textures = planes.compactMap { CVMetalTextureGetTexture($0) }
            guard textures.count == planes.count else { continue }
            processor.prefetchNeural(pixelBuffer, planes: textures, owners: planes, deadline: deadline)
        }
    }

    /// Samples GPU memory and, when pressure has risen since the last draw, releases cached
    /// textures once (keeping the black-bar crop) so stages rebuild at reduced settings.
    func applyResourceBudget() {
        let budget = GPUResourceBudget.shared
        budget.sample()
        let generation = budget.trimGeneration
        guard generation != trimGeneration else { return }
        trimGeneration = generation
        // Offline rendering keeps its settings under pressure (see `PictureProcessor.offline`),
        // and a flush would reset a stateful neural model mid-export.
        guard !processor.offline else { return }
        CVMetalTextureCacheFlush(textureCache, 0)
        fallbackTexture = nil
        processor.flush()
        errorDiffusionTexture = nil
    }

    /// Releases cached textures, e.g. when playback is closed.
    func flush() {
        CVMetalTextureCacheFlush(textureCache, 0)
        fallbackTexture = nil
        processor.flush()
        barDetector.reset()
        errorDiffusionTexture = nil
    }

    /// Drops measurement history across a seek (peak/fade detection and neural timeline) while
    /// keeping size-matched GPU resources and the confirmed black-bar crop.
    func resetPictureAnalysis() {
        processor.resetMeasurements()
    }


    // MARK: - Textures & Pipelines

    func makeTextures(
        _ pixelBuffer: CVPixelBuffer, format: PlaneFormat, usage: MTLTextureUsage? = nil
    ) -> [CVMetalTexture]? {
        let planeFormats: [MTLPixelFormat]
        switch format.layout {
        case .biplanar:
            planeFormats = [format.componentFormat(channels: 1), format.componentFormat(channels: 2)]
        case .triplanar:
            planeFormats = Array(repeating: format.componentFormat(channels: 1), count: 3)
        case .packed, .rgb:
            return nil
        }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) == planeFormats.count else { return nil }

        let attributes = usage.map { [kCVMetalTextureUsage: $0.rawValue] as CFDictionary }
        var textures: [CVMetalTexture] = []
        textures.reserveCapacity(planeFormats.count)
        for (plane, pixelFormat) in planeFormats.enumerated() {
            var texture: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pixelBuffer, attributes, pixelFormat,
                CVPixelBufferGetWidthOfPlane(pixelBuffer, plane),
                CVPixelBufferGetHeightOfPlane(pixelBuffer, plane),
                plane, &texture
            )
            guard status == kCVReturnSuccess, let texture,
                CVMetalTextureGetTexture(texture) != nil
            else {
                return nil
            }
            textures.append(texture)
        }
        return textures
    }

    func pipeline(for key: PipelineKey) -> MTLRenderPipelineState? {
        if let pipeline = pipelines[key] {
            return pipeline
        }

        let constants = PictureProcessor.videoConstants(
            layout: key.layout, signal: key.signal, outputMode: key.outputMode, dither: key.dither,
            lut: key.lut, constantLuminance: key.constantLuminance)

        do {
            let fragment = try library.makeFunction(name: "videoFragment", constantValues: constants)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "Video layout \(key.layout) signal \(key.signal) output \(key.outputMode)"
            descriptor.vertexFunction = vertexFunction
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = key.pixelFormat
            if key.blends {
                let attachment = descriptor.colorAttachments[0]!
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = .blendAlpha
                attachment.destinationRGBBlendFactor = .oneMinusBlendAlpha
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationAlphaBlendFactor = .zero
            }
            let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            pipelines[key] = pipeline
            return pipeline
        } catch {
            return nil
        }
    }

    func flushTextureCacheIfNeeded() {
        framesSinceCacheFlush += 1
        if framesSinceCacheFlush >= 60 {
            CVMetalTextureCacheFlush(textureCache, 0)
            framesSinceCacheFlush = 0
        }
    }
}
