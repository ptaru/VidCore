import CoreMedia
import CoreVideo
import Foundation

/// Packages a picture and its matching RPU for system presentation.
enum DolbyVisionSample {
    // The attachment names are undocumented. Keep their use at the presentation boundary.
    private static var rpuKey: CFString { "DolbyVisionRPUData" as CFString }
    private static var compatibilityKey: CFString { "DolbyCompatibilityID" as CFString }

    /// Native presentation needs an RPU matched to the processed pixels, independent of
    /// whether the shared signal can be reconstructed.
    static func prepare(
        _ frame: VideoFrame, orientation: VideoPixelOrientation, pictureValues: SIMD4<Float>,
        processing: VideoProcessingSettings = VideoProcessingSettings(),
        using reconstructor: DolbyVisionReconstructor, request: VideoPictureRequest,
        allowBaseLayerFallback: Bool = true
    ) async -> VideoFrame? {
        guard !Task.isCancelled, !request.isCancelled else { return nil }
        let reconstructed = await reconstructor.picture(for: frame, request: request)
        guard !Task.isCancelled, !request.isCancelled else { return nil }

        guard let sourceRPU = profile81RPU(
            for: frame, reconstructed: reconstructed, allowBaseLayerFallback: allowBaseLayerFallback
        ) else { return nil }

        let outputRPU: Data
        if orientation.isIdentity {
            outputRPU = sourceRPU
        } else {
            let edges = orientation.sourceEdges
            guard let remapped = OrientDolbyVisionRPU(sourceRPU, edges.x, edges.y, edges.z, edges.w)
            else { return nil }
            outputRPU = remapped
        }

        let pixels: CVPixelBuffer
        if needsPixelPreparation(
            reconstructed, orientation: orientation, pictureValues: pictureValues, processing: processing
        ) {
            guard let prepared = await reconstructor.prepareNativePixels(
                reconstructed, orientation: orientation, pictureValues: pictureValues,
                processing: processing, request: request
            ) else { return nil }
            pixels = prepared
        } else {
            pixels = reconstructed.pixelBuffer
        }
        guard !Task.isCancelled, !request.isCancelled else { return nil }
        return reconstructed.preparedForNative(pixels: pixels, orientation: orientation, rpu: outputRPU)
    }

    /// The Profile 8.1 RPU describing `reconstructed`, resolved from the decoded `frame`.
    static func profile81RPU(
        for frame: VideoFrame, reconstructed: VideoFrame, allowBaseLayerFallback: Bool = true
    ) -> Data? {
        if frame.doviProfile == 5 {
            guard reconstructed.reconstructedSignal else { return nil }
            return payload(from: frame).flatMap { ConvertProfile5RPUToProfile81($0) }
        } else if reconstructed.reconstructedSignal {
            return reconstructed.nativeRPU
        } else if frame.enhancement != nil {
            guard allowBaseLayerFallback else { return nil }
            // Only the converted base-layer RPU describes the uncomposed pixels.
            return frame.dolbyVisionRPU
        }
        return payload(from: frame)
    }

    /// Whether the system renderer can show `frame` as decoded. VideoToolbox decodes Profile 5 as
    /// Dolby Vision HEVC with the source RPU and a PQ tag on the IPT picture, and the system
    /// reshapes it; pixel preparation works on R'G'B', so it needs the reconstructed picture.
    static func presentsProfile5Natively(
        _ frame: VideoFrame, orientation: VideoPixelOrientation, pictureValues: SIMD4<Float>,
        processing: VideoProcessingSettings = VideoProcessingSettings()
    ) -> Bool {
        frame.doviProfile == 5 && frame.fieldOrder == .progressive
            && CVPixelBufferGetPixelFormatType(frame.pixelBuffer) == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            && CVBufferHasAttachment(frame.pixelBuffer, rpuKey)
            && !needsPixelPreparation(frame, orientation: orientation, pictureValues: pictureValues, processing: processing)
    }

    static func needsPixelPreparation(
        _ frame: VideoFrame, orientation: VideoPixelOrientation, pictureValues: SIMD4<Float>,
        processing: VideoProcessingSettings = VideoProcessingSettings()
    ) -> Bool {
        !orientation.isIdentity || pictureValues != VideoPictureAdjustments.neutralShaderValues
            || processing.hasNativeCompatibleProcessing
            || (!frame.activeAreaMasked && frame.maskedActiveArea?.masks(
                width: CVPixelBufferGetWidth(frame.pixelBuffer),
                height: CVPixelBufferGetHeight(frame.pixelBuffer)
            ) == true)
    }

    static func payload(from frame: VideoFrame) -> Data? {
        if let rpu = frame.nativeRPU ?? frame.dolbyVisionRPU, rpu.first == 0x19 { return rpu }
        guard let attached = CVBufferCopyAttachment(frame.pixelBuffer, rpuKey, nil) as? Data,
              attached.first == 0x19 else { return nil }
        return attached
    }

    static func removeMetadata(from buffer: CVPixelBuffer) {
        CVBufferRemoveAttachment(buffer, rpuKey)
        CVBufferRemoveAttachment(buffer, compatibilityKey)
    }

    static func make(
        from frame: VideoFrame, compatibilityID: Int, duration: CMTime, immediately: Bool
    ) -> CMSampleBuffer? {
        let pixels = frame.pixelBuffer
        let format = CVPixelBufferGetPixelFormatType(pixels)
        guard format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            frame.fieldOrder == .progressive, frame.sourcePresentationTime.isFinite
        else { return nil }

        if frame.doviProfile == 5 && !frame.reconstructedSignal {
            // Decoded IPT keeps the source RPU and tags VideoToolbox attached.
            guard CVBufferHasAttachment(pixels, rpuKey) else { return nil }
        } else if let rpu = frame.nativeRPU ?? frame.dolbyVisionRPU, rpu.first == 0x19 {
            CVBufferSetAttachment(pixels, rpuKey, rpu as CFData, .shouldPropagate)
            CVBufferSetAttachment(pixels, compatibilityKey, String(compatibilityID) as CFString, .shouldPropagate)
        } else if !CVBufferHasAttachment(pixels, rpuKey) {
            return nil
        }

        return VideoDisplaySample.make(from: frame, duration: duration, immediately: immediately)
    }
}
