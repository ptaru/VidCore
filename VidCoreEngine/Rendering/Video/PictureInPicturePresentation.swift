import CoreGraphics
import CoreVideo
import Foundation
import os

/// Marks PiP-composited buffers so `VideoPresentationTarget` treats them as direct BGRA samples, not Dolby
/// Vision needing native RPU presentation.
enum PictureInPictureComposition {
    static var markerKey: CFString { "uk.tarun.vidcore.pictureInPictureComposed" as CFString }
}

extension VideoFrame {
    var isComposedForPictureInPicture: Bool {
        CVBufferHasAttachment(pixelBuffer, PictureInPictureComposition.markerKey)
    }
}

/// Per-frame compositor input collected on the main actor, then handed to the compositor off it.
struct PictureInPictureSnapshot: Sendable {
    let geometry: VideoDisplayGeometry
    let picture: VideoPictureAdjustments
    let hints: VideoColorHints
    let info: VideoInfo
    let outputSize: SIMD2<Int>
    let frameBudget: Double
    let toneMapsToSDR: Bool
    let subtitleRequest: SubtitleRenderRequest?
}

@MainActor
func pictureInPictureSubtitleRequest(
    for player: MediaPlayer, at time: Double, size: CGSize
) -> SubtitleRenderRequest? {
    guard player.selectedSubtitleTrackIndex >= 0 || player.selectedSecondarySubtitleTrackIndex >= 0 else {
        return nil
    }
    // Keep the composed BGRA path for the whole time a subtitle track is selected, even between cues, so the
    // layer never alternates formats.
    let layers = player.subtitleLayers(at: time)
    return SubtitleRenderRequest(layers: layers, time: time, size: size, scale: 1, info: player.videoInfo)
}

@MainActor
final class PictureInPicturePresentation {
    private weak var player: MediaPlayer?
    let compositor: PictureInPictureCompositor
    /// Crop aspect reported by the compositor engine, used by the next frame's canvas and subtitle layout.
    private let cropAspect: OSAllocatedUnfairLock<Double>
    private var lastLayoutCropAspect = 1.0
    private var lastLayoutComposed = false
    /// Kept until PiP closes or a new file loads once a frame needs composing (interlaced or already
    /// deinterlaced); alternating raw/composed samples flickers on soft telecine.
    private var composesEveryFrame = false
    /// Cadence history for composed frames, so deinterlacing holds across a mixed stream.
    private var deinterlacer = DeinterlaceSequencer()

    init() {
        let cropAspect = OSAllocatedUnfairLock(initialState: 1.0)
        self.cropAspect = cropAspect
        compositor = PictureInPictureCompositor(cropAspect: cropAspect)
    }

    func attach(player: MediaPlayer) {
        self.player = player
    }

    /// A new file may have a different cadence.
    func resetStream() {
        composesEveryFrame = false
        deinterlacer.resetStream()
    }

    func didChangeActive(_ active: Bool) {
        resetStream()
        if active {
            cropAspect.withLock { $0 = 1.0 }
            lastLayoutCropAspect = 1.0
        } else {
            Task { await compositor.releaseResources() }
        }
    }

    /// Whether PiP frames use the composed full-canvas sample rather than the raw layer's geometry and cropping.
    func usesComposedCanvas(_ picture: VideoPictureAdjustments, _ geometry: VideoDisplayGeometry) -> Bool {
        !Self.isRawGeometry(geometry) || !Self.isRawPicture(picture)
    }

    var cropAspectValue: Double { cropAspect.withLock { $0 } }

    /// Returns true once after crop aspect or raw/composed path changes, so the target can refit before
    /// sizing the next frame.
    func consumeLayoutChange(
        _ picture: VideoPictureAdjustments, _ geometry: VideoDisplayGeometry
    ) -> Bool {
        let composing = usesComposedCanvas(picture, geometry)
        let current = cropAspect.withLock { $0 }
        guard composing != lastLayoutComposed
                || abs(current - lastLayoutCropAspect) > 0.005 else { return false }
        lastLayoutComposed = composing
        lastLayoutCropAspect = current
        return true
    }

    private static func isRawGeometry(_ geometry: VideoDisplayGeometry) -> Bool {
        geometry.pixelOrientation?.isIdentity == true
            && geometry.vertexTransform == SIMD4<Float>(1, 0, 0, 1)
            && geometry.vertexOffset == .zero
    }

    private static func isRawPicture(_ picture: VideoPictureAdjustments) -> Bool {
        var baseline = VideoPictureAdjustments()
        baseline.deinterlace = picture.deinterlace
        baseline.processing.matchDisplayRefreshRate = picture.processing.matchDisplayRefreshRate
        baseline.processing.adaptiveQuality = picture.processing.adaptiveQuality
        return picture == baseline && picture.deinterlace.mode != .forced
    }

    /// Returns nil when the raw system sample path suffices, keeping neutral PiP playback free of extra GPU work.
    func snapshot(
        for frame: VideoFrame,
        geometry: VideoDisplayGeometry,
        picture: VideoPictureAdjustments
    ) -> PictureInPictureSnapshot? {
        guard let player, let info = player.videoInfo else { return nil }

        let rawGeometry = Self.isRawGeometry(geometry)
        let rawPicture = Self.isRawPicture(picture)
        if info.isInterlaced || frame.fieldOrder != .progressive || frame.deinterlace != nil {
            composesEveryFrame = true
        }
        let rawFrame = !composesEveryFrame
        let needsRender = !rawGeometry || !rawPicture || !rawFrame

        let baseAspect = geometry.aspectRatio
        let crop = (rawGeometry && rawPicture) ? 1.0 : cropAspect.withLock { $0 }
        let aspect = baseAspect.isFinite && baseAspect > 0 && crop.isFinite && crop > 0
            ? baseAspect * crop : 16.0 / 9.0
        let outputSize = Self.outputSize(aspect: aspect, info: info)
        // `subtitleLayers(at:)` expects playback clock time and applies audioDelay itself; a frame's source
        // PTS shows when the clock reaches PTS - audioDelay.
        let subtitleRequest = pictureInPictureSubtitleRequest(
            for: player, at: frame.sourcePresentationTime - player.audioDelay,
            size: CGSize(width: outputSize.x, height: outputSize.y)
        )
        guard needsRender || subtitleRequest != nil else { return nil }

        let fps = info.frameRate
        let frameBudget = fps.isFinite && fps > 0 ? 1 / fps : 1.0 / 30
        let toneMapsToSDR = info.isHDR || info.isDolbyVision
            || info.doviProfile != nil || frame.doviProfile != 0
        return PictureInPictureSnapshot(
            geometry: geometry,
            picture: picture,
            hints: VideoColorHints(info),
            info: info,
            outputSize: outputSize,
            frameBudget: frameBudget,
            toneMapsToSDR: toneMapsToSDR,
            subtitleRequest: subtitleRequest
        )
    }

    /// Decides how a composed frame is deinterlaced, once per frame in presentation order.
    func deinterlaced(_ frame: VideoFrame, snapshot: PictureInPictureSnapshot) -> VideoFrame {
        guard frame.deinterlace == nil else { return frame }
        deinterlacer.settings = snapshot.picture.deinterlace
        return deinterlacer.spatialPicture(for: frame, frameRate: snapshot.info.frameRate)
    }

    /// Longest side of a composed PiP sample, above any PiP window size, so the system scaler performs the
    /// final reduction.
    static let maximumOutputDimension = 1920.0

    /// Composed sample at source resolution bounded by `maximumOutputDimension` in the displayed aspect;
    /// follows source, not window size (which softened resizes).
    private static func outputSize(aspect: Double, info: VideoInfo) -> SIMD2<Int> {
        let sourceMaximum = Double(max(info.width, info.height))
        let maximum = sourceMaximum.isFinite && sourceMaximum > 0
            ? min(sourceMaximum, maximumOutputDimension) : maximumOutputDimension
        let width = aspect >= 1 ? maximum : maximum * aspect
        let height = aspect >= 1 ? maximum / aspect : maximum
        return SIMD2(even(width), even(height))
    }

    private static func even(_ value: Double) -> Int {
        let clamped = min(max(value.isFinite ? value : 2, 2), maximumOutputDimension)
        return max(2, Int((clamped / 2).rounded()) * 2)
    }
}
