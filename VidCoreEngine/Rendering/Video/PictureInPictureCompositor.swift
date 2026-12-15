import CoreGraphics
import CoreVideo
import Foundation
@preconcurrency import Metal
import os

/// Renders processed pictures with burned-in subtitles into SDR BGRA sample buffers for
/// Picture in Picture only (inline playback never touches this actor). PiP cannot apply
/// HDR/Dolby Vision, VideoToolbox pre-queue enhancements, smooth-motion blending or temporal
/// deinterlacing (spatial still rule only); on failure the caller falls back to the raw or
/// native-prepared sample so playback never blanks.
actor PictureInPictureCompositor {
    private struct OverlayCache {
        let frames: [SubtitleFrame?]
        let appearances: [SubtitleAppearance]
        let size: SIMD2<Int>
        let image: CGImage?
    }

    private let cropAspect: OSAllocatedUnfairLock<Double>
    private var engine: RenderingEngine?
    private var pool: CVPixelBufferPool?
    private var poolSize = SIMD2<Int>.zero
    private var overlayCache: OverlayCache?
    private var inFlight = 0
    private var releasePending = false

    init(cropAspect: OSAllocatedUnfairLock<Double>) {
        self.cropAspect = cropAspect
    }

    /// Frees renderer caches and the output pool when PiP closes; the next activation recreates
    /// them. A release arriving while a frame renders waits for it to finish.
    func releaseResources() {
        if inFlight > 0 {
            releasePending = true
            return
        }
        releaseResourcesNow()
    }

    private func releaseResourcesNow() {
        engine?.flush()
        engine = nil
        pool = nil
        poolSize = .zero
        overlayCache = nil
        releasePending = false
    }

    func prepare(
        _ source: VideoFrame, snapshot: PictureInPictureSnapshot,
        reconstructor: DolbyVisionReconstructor, request: VideoPictureRequest
    ) async -> VideoFrame? {
        inFlight += 1
        defer {
            inFlight -= 1
            if releasePending && inFlight == 0 { releaseResourcesNow() }
        }
        guard !Task.isCancelled, !request.isCancelled else { return nil }
        let frame: VideoFrame
        if source.reconstruction != nil {
            frame = await reconstructor.picture(for: source, request: request)
        } else {
            frame = source
        }
        guard !Task.isCancelled, !request.isCancelled else { return nil }

        let overlay = await subtitleOverlay(for: snapshot, request: request)
        guard !Task.isCancelled, !request.isCancelled else { return nil }
        guard let engine = makeEngine(),
              let output = makeOutputBuffer(size: snapshot.outputSize) else { return nil }
        let colorSpace = outputColorSpace(for: snapshot)
        // Frames from the decoding worker have no deinterlace decision yet; apply the spatial
        // still rule here (temporal history is unavailable in PiP).
        let renderFrame = frame.deinterlace == nil
            ? DeinterlaceSequencer.still(frame, settings: snapshot.picture.deinterlace)
            : frame
        guard let command = engine.renderPictureInPicture(
            renderFrame, into: output, size: snapshot.outputSize, geometry: snapshot.geometry,
            hints: snapshot.hints, picture: snapshot.picture, colorSpace: colorSpace,
            toneMapsToSDR: snapshot.toneMapsToSDR, frameBudget: snapshot.frameBudget
        ) else { return nil }
        guard await completion(of: command) else { return nil }
        guard !Task.isCancelled, !request.isCancelled else { return nil }

        if let overlay,
           !composite(overlay: overlay, into: output, size: snapshot.outputSize, colorSpace: colorSpace) {
            return nil
        }
        CVBufferRemoveAllAttachments(output)
        CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        CVBufferSetAttachment(
            output, PictureInPictureComposition.markerKey, kCFBooleanTrue, .shouldPropagate)
        return VideoFrame(
            pixelBuffer: output,
            presentationTime: source.presentationTime,
            isHDR: false,
            colorTransfer: 1,
            doviProfile: 0,
            ambientLightMetadata: nil,
            sourcePresentationTime: source.sourcePresentationTime,
            fieldOrder: .progressive,
            dolbyVisionRPU: nil,
            sourceDuration: source.sourceDuration
        )
    }

    private func makeEngine() -> RenderingEngine? {
        if let engine { return engine }
        guard let engine = RenderingEngine() else { return nil }
        let cropAspect = self.cropAspect
        engine.onCropAspectChanged = { aspect in
            cropAspect.withLock { $0 = aspect }
        }
        self.engine = engine
        return engine
    }

    private func outputColorSpace(for snapshot: PictureInPictureSnapshot) -> CGColorSpace {
        if snapshot.toneMapsToSDR {
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
        return MetalVideoPresenter.sdrColorSpace(for: snapshot.info)
            ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private func makeOutputBuffer(size: SIMD2<Int>) -> CVPixelBuffer? {
        if pool == nil || poolSize != size {
            pool = nil
            poolSize = size
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: size.x,
                kCVPixelBufferHeightKey: size.y,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ] as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let output = buffer else { return nil }
        CVBufferRemoveAllAttachments(output)
        return output
    }

    private func subtitleOverlay(
        for snapshot: PictureInPictureSnapshot, request: VideoPictureRequest
    ) async -> CGImage? {
        guard let subtitleRequest = snapshot.subtitleRequest else { return nil }
        let frames = await subtitleRequest.render()
        guard !Task.isCancelled, !request.isCancelled else { return nil }
        let appearances = subtitleRequest.layers.map(\.appearance)
        let size = snapshot.outputSize
        if let cache = overlayCache, cache.frames == frames,
           cache.appearances == appearances, cache.size == size {
            return cache.image
        }
        let subtitles = zip(frames, appearances).compactMap { frame, appearance in
            frame.map { ($0, appearance) }
        }
        let image = SubtitleOverlayRenderer.render(
            subtitles: subtitles, width: Int(size.x), height: Int(size.y))
        overlayCache = OverlayCache(
            frames: frames, appearances: appearances, size: size, image: image)
        return image
    }

    private func composite(
        overlay: CGImage, into buffer: CVPixelBuffer, size: SIMD2<Int>, colorSpace: CGColorSpace
    ) -> Bool {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                data: base, width: size.x, height: size.y, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return false }
        context.draw(overlay, in: CGRect(x: 0, y: 0, width: size.x, height: size.y))
        return true
    }

    private func completion(of command: MTLCommandBuffer) async -> Bool {
        await withCheckedContinuation { continuation in
            command.addCompletedHandler { command in
                continuation.resume(returning: command.status == .completed)
            }
            command.commit()
        }
    }
}

extension RenderingEngine {
    /// Encodes a processed picture into an IOSurface-backed BGRA output for sample-buffer PiP;
    /// the caller commits the command buffer.
    func renderPictureInPicture(
        _ frame: VideoFrame, into output: CVPixelBuffer, size: SIMD2<Int>,
        geometry: VideoDisplayGeometry, hints: VideoColorHints, picture: VideoPictureAdjustments,
        colorSpace: CGColorSpace, toneMapsToSDR: Bool, frameBudget: Double
    ) -> MTLCommandBuffer? {
        let attributes = [kCVMetalTextureUsage: MTLTextureUsage.renderTarget.rawValue] as CFDictionary
        var cvTexture: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, output, attributes, .bgra8Unorm,
            size.x, size.y, 0, &cvTexture
        ) == kCVReturnSuccess, let cvTexture,
              let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        let target = RenderTarget(
            texture: texture,
            displayPeakNits: ToneMapping.sdrPeakNits,
            colorSpace: colorSpace,
            pointScale: 1,
            fillsViewport: false,
            frameBudget: frameBudget,
            outputMode: .sdr,
            gamut: toneMapsToSDR ? .bt709 : .displayP3
        )
        guard let command = render(
            frame, to: target, geometry: geometry, hints: hints, picture: picture
        ) else { return nil }
        command.retain(untilCompleted: cvTexture, output)
        return command
    }
}
