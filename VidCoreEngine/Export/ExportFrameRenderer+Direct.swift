import CoreVideo
import Foundation
@preconcurrency import Metal

/// Hands a decoded picture straight to the encoder when settings and each picture match
/// it exactly (no processing, crop, rotation/scaling, tone mapping or Dolby Vision; same
/// format/depth/siting). The first picture that fails turns the path off for the whole export.
extension ExportFrameRenderer {
    enum DirectPath {
        /// Settings allow it; pictures so far have qualified.
        case eligible
        case off
    }

    static func directPath(
        picture: VideoPictureAdjustments, geometry: VideoDisplayGeometry, hints: VideoColorHints,
        plan: ExportVideoPlan
    ) -> DirectPath {
        // With no stage requested there is nothing to adapt, so live streams qualify like offline exports.
        let processing = picture.processing
        let allowed = plan.color != .dolbyVision
            && !hints.isFullRange
            && picture.hasNeutralControls
            && picture.watermarkMatte == nil
            && processing.sharpen == .off && processing.deband == .off
            && processing.deblock == .off && processing.denoise == .off
            && !processing.superResolution && processing.neuralModel == nil
            && processing.userShaders.isEmpty
            && processing.sdrLUT == nil && processing.hdrLUT == nil
            && processing.blackBars == .off
            && geometry.vertexTransform == SIMD4(1, 0, 0, 1) && geometry.vertexOffset == .zero
        return allowed ? .eligible : .off
    }

    func qualifiesForDirectPath(_ frame: VideoFrame) -> Bool {
        let buffer = frame.pixelBuffer
        guard frame.doviProfile == 0, frame.enhancement == nil, !frame.reconstructedSignal,
              !frame.masksActiveArea, frame.deinterlace == nil, !picture.deinterlace.applies(to: frame),
              CVPixelBufferGetIOSurface(buffer) != nil,
              CVPixelBufferGetPixelFormatType(buffer) == plan.pixelFormat,
              CVPixelBufferGetWidth(buffer) == plan.width, CVPixelBufferGetHeight(buffer) == plan.height
        else { return false }
        func tag(_ key: CFString) -> String? {
            CVBufferCopyAttachment(buffer, key, nil) as? String
        }
        let chroma = tag(kCVImageBufferChromaLocationTopFieldKey)
        return tag(kCVImageBufferColorPrimariesKey) == plan.cvColorPrimaries as String
            && tag(kCVImageBufferTransferFunctionKey) == plan.cvTransferFunction as String
            && tag(kCVImageBufferYCbCrMatrixKey) == plan.cvYCbCrMatrix as String
            // Untagged pictures are taken as left sited, as HEVC and H.264 assume.
            && (chroma ?? kCVImageBufferChromaLocation_Left as String) == plan.cvChromaLocation as String
    }

    /// Hands over `frame`'s untouched pixel buffer, carrying any `existing` command-buffer work so callers wait on it like a draw.
    func directPicture(_ frame: VideoFrame, into existing: MTLCommandBuffer?) -> EncodedPicture? {
        guard let commandBuffer = existing ?? engine.commandQueue.makeCommandBuffer() else { return nil }
        commandBuffer.label = "Export Direct"
        lastStages = [Self.directStage]
        return EncodedPicture(pixelBuffer: frame.pixelBuffer, commandBuffer: commandBuffer)
    }

    static let directStage = "Direct"
}
