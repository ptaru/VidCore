import CoreImage
import CoreVideo
import IOSurface
@preconcurrency import Metal
import QuartzCore
import simd

extension RenderingEngine {
    /// Renders `frame` offscreen (extended linear Display P3 float16 for HDR, plus a BT.2390 SDR
    /// render for gain-map/fallback formats) into a `CapturedScreenshot`.
    public func captureScreenshot(
        _ frame: VideoFrame,
        geometry: VideoDisplayGeometry,
        hints: VideoColorHints,
        isHDR: Bool,
        colorSpace: CGColorSpace?,
        picture: VideoPictureAdjustments = .init(),
        maximumSize: CGSize = CGSize(width: 8192, height: 8192)
    ) -> CapturedScreenshot? {
        // A frame from outside the presenter, such as a thumbnail, has no field yet.
        let frame = frame.deinterlace == nil
            ? DeinterlaceSequencer.still(frame, settings: picture.deinterlace) : frame
        guard let (outW, outH) = captureSize(frame, geometry: geometry, maximumSize: maximumSize) else { return nil }

        if isHDR {
            guard let hdrImage = renderOffscreen(
                frame, width: outW, height: outH, geometry: geometry, hints: hints, picture: picture,
                hdr: true, colorSpace: nil
            ) else { return nil }
            let sdrImage = renderOffscreen(
                frame, width: outW, height: outH, geometry: geometry, hints: hints, picture: picture,
                hdr: false, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
            )
            return CapturedScreenshot(image: hdrImage, isHDR: true, sdrImage: sdrImage)
        } else {
            guard let sdrImage = renderOffscreen(
                frame, width: outW, height: outH, geometry: geometry, hints: hints, picture: picture,
                hdr: false, colorSpace: colorSpace
            ) else { return nil }
            return CapturedScreenshot(image: sdrImage, isHDR: false, sdrImage: nil)
        }
    }

    /// Renders the preview, paying for an SDR render only when not HDR or HDR fails.
    public func captureThumbnail(
        _ frame: VideoFrame, geometry: VideoDisplayGeometry, hints: VideoColorHints,
        isHDR: Bool, maximumSize: CGSize
    ) -> CGImage? {
        let picture = VideoPictureAdjustments()
        let frame = frame.deinterlace == nil
            ? DeinterlaceSequencer.still(frame, settings: picture.deinterlace) : frame
        guard let (width, height) = captureSize(frame, geometry: geometry, maximumSize: maximumSize) else { return nil }
        func render(hdr: Bool) -> CGImage? {
            renderOffscreen(frame, width: width, height: height, geometry: geometry, hints: hints,
                            picture: picture, hdr: hdr, colorSpace: nil)
        }
        if isHDR, let image = render(hdr: true) { return image }
        return render(hdr: false)
    }

    private func captureSize(
        _ frame: VideoFrame, geometry: VideoDisplayGeometry, maximumSize: CGSize
    ) -> (Int, Int)? {
        let pixelBuffer = frame.pixelBuffer
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0 else { return nil }

        let aspect = (geometry.aspectRatio.isFinite && geometry.aspectRatio > 0)
            ? geometry.aspectRatio : Double(srcW) / Double(srcH)
        let nativeHeight = max(1, geometry.screenshotHeight(width: srcW, height: srcH))
        let cappedHeight = min(nativeHeight, 8192, 8192 / aspect, maximumSize.height, maximumSize.width / aspect)
        let outH = max(1, Int(cappedHeight.rounded()))
        let outW = max(1, Int((cappedHeight * aspect).rounded()))
        return (outW, outH)
    }

    func renderOffscreen(
        _ frame: VideoFrame,
        width: Int,
        height: Int,
        geometry: VideoDisplayGeometry,
        hints: VideoColorHints,
        picture: VideoPictureAdjustments,
        hdr: Bool,
        colorSpace: CGColorSpace?
    ) -> CGImage? {
        let pixelFormat: MTLPixelFormat = hdr ? .rgba16Float : .bgra8Unorm
        let targetColorSpace: CGColorSpace? = hdr
            ? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            : (colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB))
        guard let targetColorSpace else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

        // 10,000 nits skips BT.2390 compression in VideoShaders.metal for full HDR range.
        let peakNits: Float = hdr ? 10000.0 : ToneMapping.sdrPeakNits
        let target = RenderTarget(
            texture: texture,
            displayPeakNits: peakNits,
            colorSpace: targetColorSpace
        )
        var picture = picture
        picture.processing.adaptiveQuality = false
        if hdr { picture.processing.hdrTargetPeakNits = 0 }
        guard let commandBuffer = render(
            frame, to: target, geometry: geometry, hints: hints, picture: picture, updatesAnalysis: false)
        else {
            return nil
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }

        let bytesPerPixel = hdr ? 8 : 4
        let bytesPerRow = width * bytesPerPixel
        var data = Data(count: bytesPerRow * height)
        data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            texture.getBytes(
                baseAddress,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }

        let bitsPerComponent = hdr ? 16 : 8
        let bitsPerPixel = bytesPerPixel * 8
        let bitmapInfo: CGBitmapInfo = hdr
            ? CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder16Little.rawValue
            )
            : CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            )

        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: bitsPerComponent,
            bitsPerPixel: bitsPerPixel,
            bytesPerRow: bytesPerRow,
            space: targetColorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Core Image Fallback

    /// Converts an unsupported pixel format into the target's colour space with Core Image,
    /// then draws it through the packed-RGB pipeline.
    func renderWithCoreImage(
        _ pixelBuffer: CVPixelBuffer, to target: RenderTarget, aspect: Double,
        geometry: VideoDisplayGeometry, picture: VideoPictureAdjustments
    ) -> MTLCommandBuffer? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if fallbackTexture?.width != width || fallbackTexture?.height != height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .private
            fallbackTexture = device.makeTexture(descriptor: descriptor)
        }
        let key = PipelineKey(
            layout: PlaneFormat.Layout.packed.rawValue, signal: Signal.sdr.rawValue,
            outputMode: OutputMode(target: target).rawValue,
            pixelFormat: target.texture.pixelFormat, dither: Self.ditherMode(picture.processing.dither),
            lut: false, blends: false
        )
        guard let texture = fallbackTexture,
            let pipeline = pipeline(for: key),
            let commandBuffer = commandQueue.makeCommandBuffer()
        else {
            return nil
        }

        let colorSpace = target.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commandBuffer)
        destination.colorSpace = colorSpace
        // Core Image's origin is bottom-left; Metal textures are sampled top-left first.
        destination.isFlipped = true
        do {
            try ciContext.startTask(toRender: CIImage(cvPixelBuffer: pixelBuffer), to: destination)
        } catch {
            return nil
        }

        guard
            let encoder = commandBuffer.makeRenderCommandEncoder(
                descriptor: Self.renderPass(clearing: target.texture))
        else {
            return nil
        }
        var uniforms = VideoUniforms()
        uniforms.picture = picture.shaderValues
        uniforms.activeArea = SIMD4(0, 0, 1, 1)
        drawIndex &+= 1
        uniforms.ditherLevels = Self.ditherLevels(for: target.texture.pixelFormat)
        uniforms.frameIndex = drawIndex
        encoder.setRenderPipelineState(pipeline)
        Self.setFraming(geometry, aspect: aspect, target: target, encoder: encoder)
        for index in 0..<3 {
            encoder.setFragmentTexture(texture, index: index)
        }
        if Self.ditherMode(picture.processing.dither) == UInt32(VIDEO_DITHER_BLUE_NOISE),
           let blueNoiseTexture {
            encoder.setFragmentTexture(blueNoiseTexture, index: 4)
        }
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VideoUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commandBuffer.retain(untilCompleted: pixelBuffer)

        renderMode = "Core Image · \(Self.fourCC(CVPixelBufferGetPixelFormatType(pixelBuffer)))"
        return commandBuffer
    }
}
