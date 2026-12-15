import CoreVideo
import Foundation

/// Pixel buffers are IOSurface-backed for copy-free GPU sampling; VideoToolbox yields NV12/P010 (and 4:2:2/4:4:4 variants),
/// software decode yields planar 4:2:0/4:2:2/4:4:4 (8/10/12-bit), P010 and NV12.
/// Sendable: IOSurface-backed buffers and immutable metadata; frames are not written after decode.
public struct VideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer

    /// Pre-enhancement buffer replaced by VideoToolbox enhancement, kept for A/B compare and bypass.
    private(set) var originalPixelBuffer: CVPixelBuffer?

    /// Presentation timestamp in seconds from the start of the video.
    public private(set) var presentationTime: Double

    /// Decoder timestamp before rounding to the playback frame grid.
    private(set) var sourcePresentationTime: Double
    let sourceDuration: Double

    /// HDR content (PQ or HLG transfer function).
    public let isHDR: Bool

    /// Color transfer characteristics (1=BT.709, 16=PQ, 18=HLG).
    public let colorTransfer: Int

    /// Dolby Vision Profile ID (e.g., 5, 8), 0 if not present.
    public let doviProfile: Int

    /// Dolby Vision Profile 5 reshaping metadata, if present.
    public let doviMetadata: DoViMetadata?
    let dolbyVisionRPU: Data?
    let dolbyVisionFEL: Bool?
    let enhancement: DolbyVisionEnhancement?
    let activeArea: DolbyVisionActiveArea?
    private(set) var reconstruction: DolbyVisionReconstruction?
    #if DEBUG
    var reconstructionRetention: DolbyVisionReconstructionStatistics.Retention?
    #endif
    private(set) var reconstructedSignal = false
    private(set) var activeAreaMasked = false
    /// Native preparation paints outside `activeArea` black for black-bar masking; Metal draws masks through its own uniforms.
    private(set) var masksActiveArea = false
    var maskedActiveArea: DolbyVisionActiveArea? { masksActiveArea ? activeArea : nil }
    private(set) var nativeRPU: Data?
    private(set) var originalRPU: Data?
    var inferredDolbyVisionCompatibilityID = 0
    var hdr10PlusPeakNits: Float = 0
    var isHDR10Plus = false
    private(set) var luminance: DolbyVisionLuminance?

    var needsIPTReshaping: Bool { doviMetadata != nil }

    /// Per-frame Ambient Viewing Environment metadata (AVAmbientViewingEnvironment).
    public let ambientLightMetadata: Data?

    public let fieldOrder: VideoFieldOrder

    /// Decoder flagged a repeat of the first field, as in soft-telecined film.
    var repeatsFirstField = false

    /// Combing measured before queueing, for automatic deinterlacing.
    var combing: CombMeasurement?

    /// The field this picture is reconstructed from, when it is deinterlaced at render time.
    var deinterlace: DeinterlaceField?

    public init(
        pixelBuffer: CVPixelBuffer,
        presentationTime: Double,
        isHDR: Bool = false,
        colorTransfer: Int? = nil,
        doviProfile: Int = 0,
        doviMetadata: DoViMetadata? = nil,
        ambientLightMetadata: Data? = nil,
        sourcePresentationTime: Double? = nil,
        fieldOrder: VideoFieldOrder = .progressive,
        dolbyVisionRPU: Data? = nil,
        sourceDuration: Double = 0,
        dolbyVisionFEL: Bool? = nil,
        enhancement: DolbyVisionEnhancement? = nil,
        activeArea: DolbyVisionActiveArea? = nil
    ) {
        self.pixelBuffer = pixelBuffer
        self.presentationTime = presentationTime
        self.sourcePresentationTime = sourcePresentationTime ?? presentationTime
        self.sourceDuration = sourceDuration
        self.isHDR = isHDR
        self.colorTransfer = colorTransfer ?? (isHDR ? 16 : 1)
        self.doviProfile = doviProfile
        self.doviMetadata = doviMetadata
        self.dolbyVisionRPU = dolbyVisionRPU
        self.dolbyVisionFEL = dolbyVisionFEL
        self.enhancement = enhancement
        self.activeArea = activeArea
        self.ambientLightMetadata = ambientLightMetadata
        self.fieldOrder = fieldOrder
        luminance = doviMetadata?.luminance
        if (doviProfile == 5 && doviMetadata != nil) || enhancement != nil {
            reconstruction = DolbyVisionReconstruction()
        }
    }

    /// The same frame with the Dolby Vision Level 5 active-area masking flag set.
    func maskingActiveArea(_ masks: Bool) -> VideoFrame {
        var frame = self
        frame.masksActiveArea = masks
        return frame
    }

    /// Same picture shown `offset` seconds later, such as a frame's second field.
    func retimed(by offset: Double) -> VideoFrame {
        var frame = self
        frame.presentationTime += offset
        frame.sourcePresentationTime += offset
        return frame
    }

    /// Same frame with processed pixels of the same signal (denoised, upscaled or interpolated).
    func replacingPixels(_ pixels: CVPixelBuffer, retainingOriginal: Bool = true) -> VideoFrame {
        let area = retainingOriginal ? activeArea : activeArea.map { area in
            let x = Double(CVPixelBufferGetWidth(pixels)) / Double(CVPixelBufferGetWidth(pixelBuffer))
            let y = Double(CVPixelBufferGetHeight(pixels)) / Double(CVPixelBufferGetHeight(pixelBuffer))
            return DolbyVisionActiveArea(
                left: Int((Double(area.left) * x).rounded()), right: Int((Double(area.right) * x).rounded()),
                top: Int((Double(area.top) * y).rounded()), bottom: Int((Double(area.bottom) * y).rounded())
            )
        }
        var frame = VideoFrame(
            pixelBuffer: pixels, presentationTime: presentationTime, isHDR: isHDR,
            colorTransfer: colorTransfer, doviProfile: doviProfile, doviMetadata: doviMetadata,
            ambientLightMetadata: ambientLightMetadata, sourcePresentationTime: sourcePresentationTime,
            fieldOrder: fieldOrder, dolbyVisionRPU: dolbyVisionRPU, sourceDuration: sourceDuration,
            dolbyVisionFEL: dolbyVisionFEL, enhancement: enhancement, activeArea: area
        )
        frame.repeatsFirstField = repeatsFirstField
        frame.combing = combing
        frame.deinterlace = deinterlace
        frame.reconstruction = reconstruction
        #if DEBUG
        frame.reconstructionRetention = reconstructionRetention
        #endif
        frame.reconstructedSignal = reconstructedSignal
        frame.activeAreaMasked = activeAreaMasked
        frame.masksActiveArea = masksActiveArea
        frame.nativeRPU = nativeRPU
        frame.originalRPU = originalRPU
        frame.inferredDolbyVisionCompatibilityID = inferredDolbyVisionCompatibilityID
        frame.hdr10PlusPeakNits = hdr10PlusPeakNits
        frame.isHDR10Plus = isHDR10Plus
        frame.luminance = luminance
        frame.originalPixelBuffer = retainingOriginal ? (originalPixelBuffer ?? pixelBuffer) : nil
        return frame
    }

    /// Frame with pre-enhancement pixels, when VideoToolbox enhancement replaced them.
    var unenhanced: VideoFrame {
        guard let originalPixelBuffer else { return self }
        var frame = replacingPixels(originalPixelBuffer)
        frame.originalPixelBuffer = nil
        return frame
    }

    func retainingOriginalRPU(_ rpu: Data?) -> VideoFrame {
        var frame = self
        frame.originalRPU = rpu
        return frame
    }

    func withReconstructedPixels(_ pixels: CVPixelBuffer) -> VideoFrame {
        var frame = VideoFrame(
            pixelBuffer: pixels, presentationTime: presentationTime, isHDR: true,
            colorTransfer: 16, doviProfile: doviProfile,
            ambientLightMetadata: ambientLightMetadata, sourcePresentationTime: sourcePresentationTime,
            fieldOrder: fieldOrder, dolbyVisionRPU: dolbyVisionRPU, sourceDuration: sourceDuration,
            dolbyVisionFEL: dolbyVisionFEL, activeArea: activeArea
        )
        frame.reconstruction = nil
        frame.reconstructedSignal = true
        frame.activeAreaMasked = true
        frame.masksActiveArea = masksActiveArea
        frame.nativeRPU = enhancement?.rpu
        frame.originalRPU = originalRPU
        frame.luminance = enhancement?.luminance ?? luminance
        return frame
    }

    func preparedForNative(
        pixels: CVPixelBuffer, orientation: VideoPixelOrientation, rpu: Data
    ) -> VideoFrame {
        var frame = VideoFrame(
            pixelBuffer: pixels, presentationTime: presentationTime, isHDR: isHDR,
            colorTransfer: colorTransfer, doviProfile: doviProfile,
            ambientLightMetadata: ambientLightMetadata, sourcePresentationTime: sourcePresentationTime,
            fieldOrder: fieldOrder, dolbyVisionRPU: dolbyVisionRPU, sourceDuration: sourceDuration,
            dolbyVisionFEL: dolbyVisionFEL, activeArea: orientation.activeArea(activeArea)
        )
        frame.reconstruction = nil
        frame.reconstructedSignal = reconstructedSignal
        frame.activeAreaMasked = true
        frame.masksActiveArea = masksActiveArea
        frame.nativeRPU = rpu
        frame.originalRPU = originalRPU
        frame.luminance = luminance
        frame.originalPixelBuffer = originalPixelBuffer
        return frame
    }
}

/// Dolby Vision Level 5 active-area offsets in pixels from each frame edge.
public struct DolbyVisionActiveArea: Sendable, Equatable {
    let left: Int
    let right: Int
    let top: Int
    let bottom: Int

    /// Normalized source rectangle (x, y, width, height), or nil when it leaves nothing out.
    func rect(width: Int, height: Int) -> SIMD4<Float>? {
        guard masks(width: width, height: height) else { return nil }
        let w = Float(width), h = Float(height)
        return SIMD4(
            Float(left) / w, Float(top) / h,
            Float(width - left - right) / w, Float(height - top - bottom) / h)
    }

    var isEmpty: Bool {
        left == 0 && right == 0 && top == 0 && bottom == 0
    }

    func masks(width: Int, height: Int) -> Bool {
        !isEmpty && left >= 0 && right >= 0 && top >= 0 && bottom >= 0
            && left + right < width && top + bottom < height
    }

    /// Half-open `[minX, minY, maxX, maxY)` bounds in pixels, falling back to full frame.
    func bounds(width: Int, height: Int) -> SIMD4<UInt32> {
        guard masks(width: width, height: height) else {
            return SIMD4(0, 0, UInt32(max(width, 0)), UInt32(max(height, 0)))
        }
        return SIMD4(
            UInt32(left),
            UInt32(top),
            UInt32(width - right),
            UInt32(height - bottom)
        )
    }
}

/// Dolby Vision Profile 5 (IPTPQc2) reshaping metadata for one frame, packed for the GPU.
public struct DoViMetadata: Sendable {
    /// One `DoViColorParams` (VideoShaderTypes.h).
    let colorParams: Data
    /// Three `DoViReshapeComponent`s, for I, P and T.
    let reshapeComponents: Data
    let luminance: DolbyVisionLuminance

    /// Source minimum luminance as a PQ value [0, 1].
    public var sourceMinPQ: Float { luminance.sourceMinPQ }
    /// Source maximum luminance as a PQ value [0, 1].
    public var sourceMaxPQ: Float { luminance.sourceMaxPQ }
    /// Level 1 scene maximum luminance as a PQ value, if present.
    public var sceneMaxPQ: Float? { luminance.sceneMaxPQ }

    init(_ metadata: FFmpegDoViMetadata) {
        luminance = DolbyVisionLuminance(metadata)
        colorParams = metadata.colorParams
        reshapeComponents = metadata.reshapeComponents
    }
}

struct DolbyVisionLuminance: Sendable {
    let sourceMinPQ: Float
    let sourceMaxPQ: Float
    let sceneMaxPQ: Float?

    init(sourceMinPQ: Float = 0, sourceMaxPQ: Float = 0, sceneMaxPQ: Float? = nil) {
        self.sourceMinPQ = sourceMinPQ
        self.sourceMaxPQ = sourceMaxPQ
        self.sceneMaxPQ = sceneMaxPQ
    }

    init(_ metadata: FFmpegDoViMetadata) {
        sourceMinPQ = metadata.sourceMinPQ
        sourceMaxPQ = metadata.sourceMaxPQ
        sceneMaxPQ = metadata.sceneMaxPQ >= 0 ? metadata.sceneMaxPQ : nil
    }
}

/// Decoded FEL pixels and frame-matched metadata for the reconstruction kernel.
/// Sendable: immutable once built by the decoder.
public struct DolbyVisionEnhancement: @unchecked Sendable {
    let pixels: CVPixelBuffer
    let reshapeComponents: Data
    let parameters: Data
    /// P8.1 RPU for the composed picture. The frame's own RPU describes its base layer.
    let rpu: Data?
    let luminance: DolbyVisionLuminance

    init(
        pixels: CVPixelBuffer,
        reshapeComponents: Data,
        parameters: Data,
        rpu: Data? = nil,
        luminance: DolbyVisionLuminance = DolbyVisionLuminance()
    ) {
        self.pixels = pixels
        self.reshapeComponents = reshapeComponents
        self.parameters = parameters
        self.rpu = rpu
        self.luminance = luminance
    }

    init?(_ frame: FFmpegVideoFrame) {
        guard let pixels = frame.enhancementPixelBuffer,
              let metadata = frame.enhancementMetadata,
              let parameters = metadata.enhancementParameters else { return nil }
        self.pixels = pixels
        self.reshapeComponents = metadata.reshapeComponents
        self.parameters = parameters
        rpu = frame.enhancementRPU
        luminance = DolbyVisionLuminance(metadata)
    }
}

extension VideoFrame {
    /// Standard code alignment for processors reading samples before the colour matrix; keeps the decoded picture if conversion is unavailable.
    var withStandardPlanes: VideoFrame {
        guard let standard = FFmpegVideoFrame.copyStandard(from: pixelBuffer) else { return self }
        var result = replacingPixels(standard)
        if var field = deinterlace {
            func compatible(_ pixels: CVPixelBuffer) -> CVPixelBuffer {
                FFmpegVideoFrame.copyStandard(from: pixels) ?? pixels
            }
            field.previous = field.previous.map(compatible)
            field.next = field.next.map(compatible)
            result.deinterlace = field
        }
        return result
    }
}
