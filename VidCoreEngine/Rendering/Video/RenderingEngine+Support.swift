import CoreImage
import CoreVideo
import IOSurface
@preconcurrency import Metal
import QuartzCore
import simd

extension RenderingEngine {
    // MARK: - Helpers

    static func renderPass(clearing texture: MTLTexture) -> MTLRenderPassDescriptor {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        descriptor.colorAttachments[0].storeAction = .store
        return descriptor
    }

    /// Largest rect of the given aspect ratio centered in the target, on whole points.
    @discardableResult
    static func setFraming(
        _ geometry: VideoDisplayGeometry, aspect: Double,
        target: RenderTarget, crop: SIMD4<Float> = BlackBarDetector.uncropped,
        scissorXRange: Range<Int>? = nil, fillsBounds: Bool = false, encoder: MTLRenderCommandEncoder
    ) -> Bool {
        var uniforms = VideoVertexUniforms(
            transform: geometry.vertexTransform, offset: geometry.vertexOffset, padding: .zero,
            sourceRect: crop)
        let baseScissor: MTLScissorRect
        if target.fillsViewport || fillsBounds {
            let targetAspect = Double(target.texture.width) / Double(target.texture.height)
            let x = Float(max(1, aspect / targetAspect))
            let y = Float(max(1, targetAspect / aspect))
            uniforms.transform *= SIMD4(x, x, y, y)
            uniforms.offset *= SIMD2(x, y)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.stride, index: 0)
            guard let scissorXRange else { return true }
            baseScissor = MTLScissorRect(
                x: 0, y: 0, width: target.texture.width, height: target.texture.height)
            let minX = max(baseScissor.x, scissorXRange.lowerBound)
            let maxX = min(baseScissor.x + baseScissor.width, scissorXRange.upperBound)
            guard maxX > minX else { return false }
            encoder.setScissorRect(MTLScissorRect(
                x: minX, y: baseScissor.y, width: maxX - minX, height: baseScissor.height))
            return true
        }
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoVertexUniforms>.stride, index: 0)
        let viewport = Self.aspectFitViewport(
            aspect: aspect, width: target.texture.width, height: target.texture.height,
            pointScale: target.pointScale, framing: target.framing)
        encoder.setViewport(viewport)
        // Keep a zoomed quad from drawing into the letterbox bars, clamped to target bounds.
        let scissorX = max(0, Int(viewport.originX))
        let scissorY = max(0, Int(viewport.originY))
        let scissorMaxX = min(target.texture.width, Int(viewport.originX + viewport.width))
        let scissorMaxY = min(target.texture.height, Int(viewport.originY + viewport.height))
        baseScissor = MTLScissorRect(
            x: scissorX, y: scissorY,
            width: max(0, scissorMaxX - scissorX), height: max(0, scissorMaxY - scissorY))
        if let scissorXRange {
            let minX = max(baseScissor.x, scissorXRange.lowerBound)
            let maxX = min(baseScissor.x + baseScissor.width, scissorXRange.upperBound)
            guard maxX > minX else { return false }
            encoder.setScissorRect(MTLScissorRect(
                x: minX, y: baseScissor.y, width: maxX - minX, height: baseScissor.height))
        } else {
            encoder.setScissorRect(baseScissor)
        }
        return true
    }

    /// Pixels the whole source picture covers when drawn: the quad's two texture axes
    /// through the vertex transform and viewport. Rotation swaps them; zoom grows them.
    static func drawnSize(
        _ geometry: VideoDisplayGeometry, aspect: Double, target: RenderTarget,
        crop: SIMD4<Float> = BlackBarDetector.uncropped
    ) -> SIMD2<Int> {
        var transform = geometry.vertexTransform
        let viewport: SIMD2<Double>
        if target.fillsViewport {
            let targetAspect = Double(target.texture.width) / Double(target.texture.height)
            let x = Float(max(1, aspect / targetAspect))
            let y = Float(max(1, targetAspect / aspect))
            transform *= SIMD4(x, x, y, y)
            viewport = SIMD2(Double(target.texture.width), Double(target.texture.height))
        } else {
            let fitted = aspectFitViewport(
                aspect: aspect, width: target.texture.width, height: target.texture.height,
                pointScale: target.pointScale, framing: target.framing)
            viewport = SIMD2(fitted.width, fitted.height)
        }
        // A unit step along a quad axis moves (W·a, H·c) pixels for the texture's width.
        // A crop shows part of the source across the quad, so the whole source is larger.
        let width = hypot(viewport.x * Double(transform.x), viewport.y * Double(transform.z)) / Double(crop.z)
        let height = hypot(viewport.x * Double(transform.y), viewport.y * Double(transform.w)) / Double(crop.w)
        guard width.isFinite, height.isFinite else { return .zero }
        return SIMD2(Int(width.rounded()), Int(height.rounded()))
    }

    /// Code levels of the drawable's encoding, which output dithering targets.
    static func ditherLevels(for format: MTLPixelFormat) -> Float {
        switch format {
        case .bgra8Unorm, .bgra8Unorm_srgb, .rgba8Unorm, .rgba8Unorm_srgb: 255
        case .bgr10a2Unorm, .rgb10a2Unorm, .bgr10_xr, .bgr10_xr_srgb: 1023
        default: 0
        }
    }

    static func ditherMode(_ mode: VideoDitherMode) -> UInt32 {
        switch mode {
        case .off: UInt32(VIDEO_DITHER_OFF)
        case .ordered: UInt32(VIDEO_DITHER_ORDERED)
        case .noise: UInt32(VIDEO_DITHER_NOISE)
        case .blueNoise: UInt32(VIDEO_DITHER_BLUE_NOISE)
        case .errorDiffusion: UInt32(VIDEO_DITHER_BLUE_NOISE) // Fallback when offscreen/blended
        }
    }

    func ensureErrorDiffusionTexture(width: Int, height: Int) -> MTLTexture? {
        if let existing = errorDiffusionTexture,
           existing.width == width, existing.height == height {
            return existing
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead, .shaderWrite]
        desc.storageMode = .private
        errorDiffusionTexture = device.makeTexture(descriptor: desc)
        return errorDiffusionTexture
    }

    func copyPipeline(for format: MTLPixelFormat) -> MTLRenderPipelineState? {
        if let cached = copyPipelines[format] { return cached }
        guard let vertex = library.makeFunction(name: "copyVertex"),
              let fragment = library.makeFunction(name: "copyFragment")
        else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertex
        desc.fragmentFunction = fragment
        desc.colorAttachments[0].pixelFormat = format
        guard let state = device.renderPipeline(desc, stage: "videoFragment") else { return nil }
        copyPipelines[format] = state
        return state
    }

    /// Generates a deterministic 64×64 tileable high-pass blue-noise texture (ranked onto
    /// [0, 1]) for visually uniform dithering.
    static func makeBlueNoiseTexture(device: MTLDevice) -> MTLTexture? {
        let size = 64
        let count = size * size
        // Start with a pseudo-random field, then apply 3 iterations of toroidal Gaussian
        // high-pass ranking to push energy into high frequencies.
        var field = [Float](repeating: 0, count: count)
        var state: UInt64 = 0x9E3779B97F4A7C15
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            field[i] = Float((state >> 33) & 0x7FFFFFFF) / Float(0x7FFFFFFF)
        }
        var blurred = [Float](repeating: 0, count: count)
        let weights: [Float] = [0.0625, 0.25, 0.375, 0.25, 0.0625]
        for _ in 0..<3 {
            // 5-tap toroidal Gaussian blur; the vertical pass subtracts the low-frequency component.
            for y in 0..<size {
                let row = y * size
                for x in 0..<size {
                    var sum: Float = 0
                    for k in -2...2 {
                        sum += field[row + ((x + k + size) & 63)] * weights[k + 2]
                    }
                    blurred[row + x] = sum
                }
            }
            for y in 0..<size {
                for x in 0..<size {
                    var sum: Float = 0
                    for k in -2...2 {
                        sum += blurred[((y + k + size) & 63) * size + x] * weights[k + 2]
                    }
                    field[y * size + x] -= sum
                }
            }
        }
        // Rank values uniformly into [0.5/count, (count-0.5)/count] so the PDF is flat.
        var indices = Array(0..<count)
        indices.sort { field[$0] < field[$1] }
        var texels = [UInt16](repeating: 0, count: count)
        for (rank, idx) in indices.enumerated() {
            let v = (Float(rank) + 0.5) / Float(count)
            texels[idx] = UInt16(min(max(v * 65535.0, 0), 65535))
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Unorm, width: size, height: size, mipmapped: false)
        desc.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        texels.withUnsafeBytes { bytes in
            texture.replace(
                region: MTLRegionMake2D(0, 0, size, size),
                mipmapLevel: 0,
                withBytes: bytes.baseAddress!,
                bytesPerRow: size * MemoryLayout<UInt16>.size)
        }
        return texture
    }

    static func aspectFitViewport(
        aspect: Double, width: Int, height: Int, pointScale: Double, fillsBounds: Bool = false,
        framing: VideoViewFraming = .fit
    ) -> MTLViewport {
        let scale = pointScale.isFinite && pointScale > 0 ? pointScale : 1
        let points = CGSize(width: Double(width) / scale, height: Double(height) / scale)
        // A framed picture may overflow the target; the scissor clips it.
        let overflows = fillsBounds || !framing.isFit
        let rect = fillsBounds
            ? VideoDisplayGeometry.filledRect(aspect: aspect, in: points)
            : VideoDisplayGeometry.framedRect(aspect: aspect, in: points, framing: framing)
        // Metal viewports have a top-left origin; the fitted rect has a lower-left one.
        let originX = (rect.minX * scale).rounded()
        let originY = ((points.height - rect.maxY) * scale).rounded()
        let vpWidth = (rect.width * scale).rounded()
        let vpHeight = (rect.height * scale).rounded()
        return MTLViewport(
            originX: originX, originY: originY,
            width: overflows ? vpWidth : min(Double(width) - originX, vpWidth),
            height: overflows ? vpHeight : min(Double(height) - originY, vpHeight),
            znear: 0, zfar: 1
        )
    }

    static func toDisplayP3(signal: Signal, hints: VideoColorHints) -> simd_float3x3 {
        if signal != .sdr || hints.primaries == 9 {  // BT.2020
            return bt2020ToDisplayP3
        }
        if hints.primaries == 11 || hints.primaries == 12 {  // DCI-P3, Display P3
            return matrix_identity_float3x3
        }
        return bt709ToDisplayP3
    }

    static func inputPeakNits(for frame: VideoFrame, signal: Signal, hints: VideoColorHints) -> Float {
        switch signal {
        case .sdr:
            return ToneMapping.sdrPeakNits
        case .hlg:
            return ToneMapping.hlgReferencePeakNits
        case .pq, .doVi:
            if frame.hdr10PlusPeakNits > 0 { return frame.hdr10PlusPeakNits }
            guard let luminance = frame.luminance else { return hints.contentPeakNits }
            return ToneMapping.pqToNits(luminance.sceneMaxPQ ?? luminance.sourceMaxPQ)
        }
    }

    static func fourCC(_ format: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: format >> $0) }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "\(format)" }
        return String(decoding: bytes, as: UTF8.self)
    }

    // Linear BT.2020 to linear Display P3 (column-major).
    static let bt2020ToDisplayP3 = simd_float3x3(columns: (
        SIMD3(1.34357825, -0.06529745, 0.00282179),
        SIMD3(-0.28217967, 1.07578792, -0.01959849),
        SIMD3(-0.06139858, -0.01049046, 1.01677671)
    ))
    static let bt709ToDisplayP3 = simd_float3x3(columns: (
        SIMD3(0.822462, 0.033194, 0.017083),
        SIMD3(0.177538, 0.966806, 0.072397),
        SIMD3(0.0, 0.0, 0.910520)
    ))
}
