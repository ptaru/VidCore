import CoreImage
import CoreVideo
import IOSurface
import MediaCore
@preconcurrency import Metal
import QuartzCore
import simd

extension RenderingEngine {

    /// Reconstructs a 4:2:0 P5 picture without display trims as the limited-range BT.2020/PQ
    /// signal described by a P8.1 RPU, reshaping and packing in one compute pass.
    func reconstructProfile5(_ frame: VideoFrame, into existing: MTLCommandBuffer? = nil) -> EncodedPicture? {
        let base = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(base)
        let height = CVPixelBufferGetHeight(base)
        guard frame.doviProfile == 5, let dovi = frame.doviMetadata, frame.fieldOrder == .progressive,
              width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
              dovi.colorParams.count == MemoryLayout<DoViColorParams>.stride,
              dovi.reshapeComponents.count == 3 * MemoryLayout<DoViReshapeComponent>.stride,
              let profile5Pipeline,
              let planes = PlaneFormat(CVPixelBufferGetPixelFormatType(base)), planes.layout == .biplanar,
              CVPixelBufferGetWidthOfPlane(base, 1) * 2 == width,
              CVPixelBufferGetHeightOfPlane(base, 1) * 2 == height,
              let baseTextures = makeTextures(base, format: planes),
              let output = makePQOutput(width: width, height: height, attachmentsFrom: base),
              let outputPlanes = PlaneFormat(CVPixelBufferGetPixelFormatType(output)),
              let outputTextures = makeTextures(output, format: outputPlanes, usage: .shaderWrite),
              let command = existing ?? commandQueue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder()
        else { return nil }

        let textures = baseTextures + outputTextures
        encoder.setComputePipelineState(profile5Pipeline)
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(CVMetalTextureGetTexture(texture), index: index)
        }
        // The stored parameters carry no trim; the converted RPU leaves trims to the display.
        dovi.colorParams.withUnsafeBytes {
            encoder.setBytes($0.baseAddress!, length: $0.count, index: 0)
        }
        dovi.reshapeComponents.withUnsafeBytes {
            encoder.setBytes($0.baseAddress!, length: $0.count, index: 1)
        }
        var activeArea = Self.activeAreaBounds(for: frame, width: width, height: height)
        encoder.setBytes(&activeArea, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 2)
        // IPT is consumed as raw full-range codes normalized to the base layer depth.
        var codeScale = planes.codeScale / planes.maxCode
        encoder.setBytes(&codeScale, length: MemoryLayout<Float>.size, index: 3)
        var chromaShift = Self.centeredChromaShift(for: base) ?? SIMD2(0.25, 0)
        encoder.setBytes(&chromaShift, length: MemoryLayout<SIMD2<Float>>.stride, index: 4)
        encoder.dispatchThreads(
            MTLSize(width: width / 2, height: height / 2, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1)
        )
        encoder.endEncoding()
        command.retain(untilCompleted: textures, base, output, textureCache)
        flushTextureCacheIfNeeded()

        CVBufferSetAttachment(output, kCVImageBufferChromaLocationTopFieldKey,
                              kCVImageBufferChromaLocation_Center, .shouldPropagate)
        return EncodedPicture(pixelBuffer: output, commandBuffer: command)
    }

    /// Encodes the composition of a Profile 7 FEL picture from its base and enhancement layers.
    func reconstructFEL(
        _ frame: VideoFrame, enhancement: DolbyVisionEnhancement, into existing: MTLCommandBuffer? = nil
    ) -> EncodedPicture? {
        let base = frame.pixelBuffer
        let el = enhancement.pixels
        let width = CVPixelBufferGetWidth(base)
        let height = CVPixelBufferGetHeight(base)
        let elWidth = CVPixelBufferGetWidth(el)
        let elHeight = CVPixelBufferGetHeight(el)
        let halfResolution = elWidth * 2 == width && elHeight * 2 == height
        let format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let fullRange = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard frame.fieldOrder == .progressive, width > 0, height > 0,
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              halfResolution || (elWidth == width && elHeight == height),
              [format, fullRange].contains(CVPixelBufferGetPixelFormatType(base)),
              [format, fullRange].contains(CVPixelBufferGetPixelFormatType(el)),
              enhancement.reshapeComponents.count == 3 * MemoryLayout<DoViReshapeComponent>.stride,
              enhancement.parameters.count == MemoryLayout<DoViFELParameters>.stride,
              let felPipeline, let planes = PlaneFormat(format),
              let baseTextures = makeTextures(base, format: planes),
              let elTextures = makeTextures(el, format: planes),
              let output = makePQOutput(width: width, height: height, attachmentsFrom: base),
              let outputTextures = makeTextures(output, format: planes, usage: .shaderWrite),
              let command = existing ?? commandQueue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder()
        else { return nil }

        let textures = baseTextures + elTextures + outputTextures
        encoder.setComputePipelineState(felPipeline)
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(CVMetalTextureGetTexture(texture), index: index)
        }
        enhancement.reshapeComponents.withUnsafeBytes {
            encoder.setBytes($0.baseAddress!, length: $0.count, index: 0)
        }
        enhancement.parameters.withUnsafeBytes {
            encoder.setBytes($0.baseAddress!, length: $0.count, index: 1)
        }
        var upsample: UInt32 = halfResolution ? 1 : 0
        encoder.setBytes(&upsample, length: MemoryLayout<UInt32>.size, index: 2)
        var ditherPhase = felDitherPhase
        felDitherPhase &+= 1
        encoder.setBytes(&ditherPhase, length: MemoryLayout<UInt32>.size, index: 3)
        var activeArea = Self.activeAreaBounds(for: frame, width: width, height: height)
        encoder.setBytes(&activeArea, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 4)
        encoder.dispatchThreads(
            MTLSize(width: width / 2, height: height / 2, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1)
        )
        encoder.endEncoding()
        command.retain(untilCompleted: textures, base, el, output, textureCache)
        flushTextureCacheIfNeeded()
        CVBufferSetAttachment(output, kCVImageBufferChromaLocationTopFieldKey,
                              kCVImageBufferChromaLocation_Left, .shouldPropagate)
        // Base-layer HDR10 mastering/CLL metadata does not describe the composed FEL master.
        CVBufferRemoveAttachment(output, kCVImageBufferMasteringDisplayColorVolumeKey)
        CVBufferRemoveAttachment(output, kCVImageBufferContentLightLevelInfoKey)
        return EncodedPicture(pixelBuffer: output, commandBuffer: command)
    }

    /// Encodes a copy of a PQ base layer with the Level 5 letterbox set to black.
    func maskActiveArea(_ frame: VideoFrame) -> EncodedPicture? {
        let base = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(base)
        let height = CVPixelBufferGetHeight(base)
        let format = CVPixelBufferGetPixelFormatType(base)
        let videoRange = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let fullRange = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard frame.fieldOrder == .progressive, width > 0, height > 0,
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              format == videoRange || format == fullRange,
              let active = frame.maskedActiveArea, active.masks(width: width, height: height),
              let maskPQPipeline, let planes = PlaneFormat(format),
              let srcTextures = makeTextures(base, format: planes),
              let output = makePQOutput(
                  width: width, height: height, pixelFormat: format,
                  overridePQColor: false, attachmentsFrom: base
              ),
              let dstTextures = makeTextures(output, format: planes, usage: .shaderWrite),
              let command = commandQueue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder()
        else { return nil }

        let textures = srcTextures + dstTextures
        encoder.setComputePipelineState(maskPQPipeline)
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(CVMetalTextureGetTexture(texture), index: index)
        }
        var activeArea = Self.activeAreaBounds(for: frame, width: width, height: height)
        encoder.setBytes(&activeArea, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
        var isFullRange: UInt32 = format == fullRange ? 1 : 0
        encoder.setBytes(&isFullRange, length: MemoryLayout<UInt32>.size, index: 1)
        encoder.dispatchThreads(
            MTLSize(width: width / 2, height: height / 2, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1)
        )
        encoder.endEncoding()
        command.retain(untilCompleted: textures, base, output, textureCache)
        flushTextureCacheIfNeeded()
        return EncodedPicture(pixelBuffer: output, commandBuffer: command)
    }

    /// Orients a progressive 10-bit 4:2:0 picture and applies optional colour controls.
    func orientPicture(
        _ frame: VideoFrame, orientation: VideoPixelOrientation,
        pictureValues: SIMD4<Float>
    ) -> EncodedPicture? {
        let base = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(base)
        let height = CVPixelBufferGetHeight(base)
        let format = CVPixelBufferGetPixelFormatType(base)
        let videoRange = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let fullRange = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard frame.fieldOrder == .progressive, width > 0, height > 0,
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              format == videoRange || format == fullRange,
              let orientationPipeline, let planes = PlaneFormat(format),
              let source = makeTextures(base, format: planes),
              var chromaShift = Self.centeredChromaShift(for: base)
        else { return nil }

        let outWidth = orientation.swapsAxes ? height : width
        let outHeight = orientation.swapsAxes ? width : height
        guard let output = makeVideoOutput(
            width: outWidth, height: outHeight, pixelFormat: format,
            attachmentsFrom: base, pool: &orientedOutputPool
        ),
              let destination = makeTextures(output, format: planes, usage: .shaderWrite),
              let command = commandQueue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder()
        else { return nil }

        if !orientation.isIdentity {
            CVBufferRemoveAttachment(output, kCVImageBufferCleanApertureKey)
            CVBufferRemoveAttachment(output, kCVImageBufferPreferredCleanApertureKey)
            CVBufferRemoveAttachment(output, kCVImageBufferPixelAspectRatioKey)
            CVBufferRemoveAttachment(output, kCVImageBufferDisplayDimensionsKey)
        }
        CVBufferRemoveAttachment(output, kCVImageBufferChromaLocationBottomFieldKey)
        DolbyVisionSample.removeMetadata(from: output)
        CVBufferSetAttachment(output, kCVImageBufferChromaLocationTopFieldKey,
                              kCVImageBufferChromaLocation_Center, .shouldPropagate)

        let textures = source + destination
        encoder.setComputePipelineState(orientationPipeline)
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(CVMetalTextureGetTexture(texture), index: index)
        }
        var inverse = orientation.inverse
        encoder.setBytes(&inverse, length: MemoryLayout<SIMD4<Int32>>.stride, index: 0)
        encoder.setBytes(&chromaShift, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
        var values = pictureValues
        let matrix = YCbCrMatrix(base, hints: VideoColorHints(), signal: Signal(frame))
        var (ycbcrToRGB, offset) = planes.conversion(matrix: matrix, fullRange: format == fullRange)
        var rgbToYCbCr = simd_inverse(ycbcrToRGB)
        var activeArea = Self.activeAreaBounds(for: frame, width: width, height: height)
        encoder.setBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
        encoder.setBytes(&ycbcrToRGB, length: MemoryLayout<simd_float3x3>.stride, index: 3)
        encoder.setBytes(&rgbToYCbCr, length: MemoryLayout<simd_float3x3>.stride, index: 4)
        encoder.setBytes(&offset, length: MemoryLayout<SIMD3<Float>>.stride, index: 5)
        encoder.setBytes(&activeArea, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 6)
        var needsMask: UInt32 = frame.activeAreaMasked ? 0 : 1
        encoder.setBytes(&needsMask, length: MemoryLayout<UInt32>.size, index: 7)
        encoder.dispatchThreads(
            MTLSize(width: outWidth / 2, height: outHeight / 2, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1)
        )
        encoder.endEncoding()
        command.retain(untilCompleted: textures, base, output, textureCache)
        flushTextureCacheIfNeeded()
        return EncodedPicture(pixelBuffer: output, commandBuffer: command)
    }

    /// Runs PQ-domain `PictureProcessor` stages at native resolution and repacks into a 10-bit
    /// 4:2:0 PQ `CVPixelBuffer` for system Dolby Vision presentation.
    func processNativePicture(
        _ frame: VideoFrame, orientation: VideoPixelOrientation,
        pictureValues: SIMD4<Float>, processing: VideoProcessingSettings
    ) -> EncodedPicture? {
        let base = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(base)
        let height = CVPixelBufferGetHeight(base)
        let format = CVPixelBufferGetPixelFormatType(base)
        let videoRange = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let fullRange = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard frame.fieldOrder == .progressive, width > 0, height > 0,
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              format == videoRange || format == fullRange,
              let rgbToVideo420Pipeline, let planes = PlaneFormat(format),
              let source = makeTextures(base, format: planes),
              let sourceTextures = source.map(CVMetalTextureGetTexture) as? [MTLTexture],
              let chromaShift = Self.centeredChromaShift(for: base)
        else { return nil }

        let outWidth = orientation.swapsAxes ? height : width
        let outHeight = orientation.swapsAxes ? width : height
        guard let output = makeVideoOutput(
            width: outWidth, height: outHeight, pixelFormat: format,
            attachmentsFrom: base, pool: &orientedOutputPool
        ),
              let destination = makeTextures(output, format: planes, usage: .shaderWrite),
              let command = commandQueue.makeCommandBuffer()
        else { return nil }

        let signal = Signal(frame)
        let matrix = YCbCrMatrix(base, hints: VideoColorHints(), signal: signal)
        let (ycbcrToRGB, yuvOffset) = planes.conversion(matrix: matrix, fullRange: format == fullRange)
        let chromaW = max(1, width / 2)
        let chromaH = max(1, height / 2)
        let chromaOffset = chromaShift / SIMD2(Float(chromaW), Float(chromaH))

        let processed = processor.encode(
            PictureProcessor.Input(
                pixelBuffer: base,
                planes: sourceTextures,
                decodedLumaOwner: source[0],
                frameDuration: frame.sourceDuration,
                layout: planes.layout.rawValue,
                signal: signal.rawValue,
                yuvToRgb: ycbcrToRGB,
                yuvOffset: yuvOffset,
                chromaOffset: chromaOffset,
                doviColorParams: nil,
                doviComponents: nil,
                drawnSize: SIMD2(width, height),
                targetSize: SIMD2(width, height),
                usesPeak: false
            ),
            settings: processing.nativeCompatible,
            primaryDraw: true,
            into: command
        )
        guard let processed else {
            if processor.offline {
                processor.failOffline("Native Dolby Vision picture processing failed.")
                return nil
            }
            return orientPicture(frame, orientation: orientation, pictureValues: pictureValues)
        }
        if processor.offline, processor.offlineFailure != nil {
            return nil
        }

        if !orientation.isIdentity {
            CVBufferRemoveAttachment(output, kCVImageBufferCleanApertureKey)
            CVBufferRemoveAttachment(output, kCVImageBufferPreferredCleanApertureKey)
            CVBufferRemoveAttachment(output, kCVImageBufferPixelAspectRatioKey)
            CVBufferRemoveAttachment(output, kCVImageBufferDisplayDimensionsKey)
        }
        CVBufferRemoveAttachment(output, kCVImageBufferChromaLocationBottomFieldKey)
        DolbyVisionSample.removeMetadata(from: output)
        CVBufferSetAttachment(output, kCVImageBufferChromaLocationTopFieldKey,
                              kCVImageBufferChromaLocation_Center, .shouldPropagate)

        guard let encoder = command.makeComputeCommandEncoder() else {
            if processor.offline {
                processor.failOffline("Native Dolby Vision picture repack could not be encoded.")
            }
            return nil
        }
        encoder.setComputePipelineState(rgbToVideo420Pipeline)
        encoder.setTexture(processed.texture, index: 0)
        for (index, texture) in destination.enumerated() {
            encoder.setTexture(CVMetalTextureGetTexture(texture), index: index + 1)
        }
        var inverse = orientation.inverse
        var values = pictureValues
        var rgbToYCbCr = simd_inverse(ycbcrToRGB)
        var offset = yuvOffset
        var activeArea = Self.activeAreaBounds(for: frame, width: width, height: height)
        var needsMask: UInt32 = frame.activeAreaMasked ? 0 : 1
        encoder.setBytes(&inverse, length: MemoryLayout<SIMD4<Int32>>.stride, index: 0)
        encoder.setBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        encoder.setBytes(&rgbToYCbCr, length: MemoryLayout<simd_float3x3>.stride, index: 2)
        encoder.setBytes(&offset, length: MemoryLayout<SIMD3<Float>>.stride, index: 3)
        encoder.setBytes(&activeArea, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 4)
        encoder.setBytes(&needsMask, length: MemoryLayout<UInt32>.size, index: 5)
        encoder.dispatchThreads(
            MTLSize(width: outWidth / 2, height: outHeight / 2, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1)
        )
        encoder.endEncoding()
        let textures = source + destination
        command.retain(untilCompleted: textures, processed.texture, base, output, textureCache)
        flushTextureCacheIfNeeded()
        return EncodedPicture(pixelBuffer: output, commandBuffer: command)
    }

    static func activeAreaBounds(for frame: VideoFrame, width: Int, height: Int) -> SIMD4<UInt32> {
        frame.maskedActiveArea?.bounds(width: width, height: height) ?? SIMD4(0, 0, UInt32(width), UInt32(height))
    }

    static func centeredChromaShift(for buffer: CVPixelBuffer) -> SIMD2<Float>? {
        guard let location = CVBufferCopyAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, nil)
        else { return SIMD2(0.25, 0) } // Default HEVC 4:2:0 siting.
        if CFEqual(location, kCVImageBufferChromaLocation_Center) { return .zero }
        if CFEqual(location, kCVImageBufferChromaLocation_Left) { return SIMD2(0.25, 0) }
        if CFEqual(location, kCVImageBufferChromaLocation_TopLeft) { return SIMD2(0.25, 0.25) }
        if CFEqual(location, kCVImageBufferChromaLocation_Top) { return SIMD2(0, 0.25) }
        if CFEqual(location, kCVImageBufferChromaLocation_BottomLeft) { return SIMD2(0.25, -0.25) }
        if CFEqual(location, kCVImageBufferChromaLocation_Bottom) { return SIMD2(0, -0.25) }
        return nil
    }

    /// A pooled BT.2020 PQ output carrying `source`'s attachments, so a composed sample
    /// keeps non-colour-space metadata such as ambient viewing environment.
    func makePQOutput(
        width: Int,
        height: Int,
        pixelFormat: OSType = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        overridePQColor: Bool = true,
        attachmentsFrom source: CVPixelBuffer
    ) -> CVPixelBuffer? {
        guard let output = makeVideoOutput(
            width: width, height: height, pixelFormat: pixelFormat,
            attachmentsFrom: source, pool: &pqOutputPool
        ) else { return nil }
        if overridePQColor {
            // The colour description below replaces the base layer's.
            CVBufferRemoveAttachment(output, kCVImageBufferCGColorSpaceKey)
            CVBufferRemoveAttachment(output, kCVImageBufferGammaLevelKey)
            CVBufferRemoveAttachment(output, ColorDescription.bt2020ConstantLuminanceKey)
            CVBufferRemoveAttachment(output, kCVImageBufferChromaLocationBottomFieldKey)
            DolbyVisionSample.removeMetadata(from: output)
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
        return output
    }

    func makeVideoOutput(
        width: Int, height: Int, pixelFormat: OSType,
        attachmentsFrom source: CVPixelBuffer, pool: inout VideoOutputPool
    ) -> CVPixelBuffer? {
        let size = SIMD2(width, height)
        if pool.size != size || pool.format != pixelFormat || pool.pool == nil {
            #if DEBUG
            pool.surfaces.removeAll(keepingCapacity: true)
            #endif
            pool.pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [
                kCVPixelBufferPixelFormatTypeKey: pixelFormat,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ] as CFDictionary, &pool.pool)
            pool.size = size
            pool.format = pixelFormat
        }
        var buffer: CVPixelBuffer?
        guard let pixelBufferPool = pool.pool,
              CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pixelBufferPool, &buffer) == kCVReturnSuccess,
              let output = buffer else { return nil }
        #if DEBUG
        if let reconstructionStatistics, let surface = CVPixelBufferGetIOSurface(output)?.takeUnretainedValue() {
            reconstructionStatistics.recordCheckout(reused: !pool.surfaces.insert(IOSurfaceGetID(surface)).inserted)
        }
        #endif
        // Pooled buffers keep the attachments of their previous use.
        CVBufferRemoveAllAttachments(output)
        CVBufferPropagateAttachments(source, output)
        return output
    }
}
