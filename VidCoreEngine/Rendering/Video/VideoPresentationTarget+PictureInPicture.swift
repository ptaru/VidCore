import CoreGraphics
import QuartzCore
import CoreVideo
import Foundation

extension VideoPresentationTarget {
    /// Switches the system layer between inline and PiP samples. An inline failure is set aside
    /// while PiP feeds its own samples and restored on return, so leaving PiP does not retry a
    /// Dolby Vision path that refused this file; drops on a new file or flush.
    public func setPictureInPictureActive(_ active: Bool) {
        guard isPictureInPictureActive != active else { return }
        isPictureInPictureActive = active
        pictureInPicture.didChangeActive(active)
        layout(in: bounds)
        updateTimebase()
        let nowAllowed = allowsNativeFeed && (allowsDirectVideo || compatibilityID != nil)
        // Composed PiP samples and inline samples differ, so the queue is replaced either way.
        resetNative(removingImage: !nowAllowed)
        if active {
            if let nativeFailure {
                inlineFailureDuringPictureInPicture = (nativeFailure, failedOrientation)
            }
            nativeFailure = nil
            failedOrientation = nil
        } else if let saved = inlineFailureDuringPictureInPicture {
            inlineFailureDuringPictureInPicture = nil
            // A rotation made while in PiP clears an orientation-specific failure, as setGeometry does.
            if saved.orientation == nil || saved.orientation == geometry.pixelOrientation {
                nativeFailure = saved.reason
                failedOrientation = saved.orientation
            }
        }
        if nowAllowed && !nativeFailed { resumeNative() }
        updateVisibility()
    }

    /// Keeps the system layer playing raw frames under Metal while inline playback needs Metal,
    /// so the system can auto-start PiP (it only does from a visible playing layer). Metal covers
    /// it; formats the system layer cannot show are skipped rather than failed.
    public func setPictureInPictureStandby(_ enabled: Bool) {
        guard keepsPictureInPictureStandby != enabled else { return }
        let fedNative = allowsNativeFeed
        keepsPictureInPictureStandby = enabled
        settingsChanged(fedNative: fedNative)
    }

    /// Raw frames go to the hidden-behind system layer during inline Metal playback.
    var feedsPictureInPictureStandby: Bool {
        keepsPictureInPictureStandby && !isPictureInPictureActive && !settingsAllowNative
    }

    /// Whether frames go to the system layer, shown or as the PiP standby.
    var allowsNativeFeed: Bool { settingsAllowNative || feedsPictureInPictureStandby }

    /// The system layer sits above Metal except while it is the standby and Metal's picture is
    /// current, so neither switch shows a stale picture.
    func updateStandbyLayerOrder() {
        let position: CGFloat = feedsPictureInPictureStandby && metalIsCurrent ? -1 : 0
        guard nativeViewport.zPosition != position else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nativeViewport.zPosition = position
        CATransaction.commit()
    }

    /// Connects the iOS PiP controller's player so processed frames can include subtitles; safe
    /// before a file loads because the presentation reads current player state.
    public func attachPictureInPicture(_ player: MediaPlayer) {
        pictureInPicture.attach(player: player)
    }

    func pictureInPictureSnapshot(for frame: VideoFrame) -> PictureInPictureSnapshot? {
        guard isPictureInPictureActive else { return nil }
        if pictureInPicture.consumeLayoutChange(picture, geometry) { layout(in: bounds) }
        return pictureInPicture.snapshot(for: frame, geometry: geometry, picture: picture)
    }

    /// Prepares a composed PiP sample; if GPU composition cannot run (unsupported format,
    /// memory pressure or cancellation), falls back to the native prepared/raw picture.
    func pictureInPicturePreparationTask(
        for frame: VideoFrame, snapshot: PictureInPictureSnapshot, request: VideoPictureRequest
    ) -> Task<VideoFrame?, Never> {
        let reconstructor = metal.reconstructor
        let needsDolbyVisionFallback = showsDolbyVision
        let orientation = geometry.pixelOrientation
        let pictureValues = picture.shaderValues
        let processing = picture.processing
        let compositor = pictureInPicture.compositor
        return Task { @MainActor in
            if let composed = await compositor.prepare(
                frame, snapshot: snapshot, reconstructor: reconstructor, request: request
            ) {
                return composed
            }
            guard !Task.isCancelled, !request.isCancelled else { return nil }
            if needsDolbyVisionFallback {
                guard let orientation else { return nil }
                return await DolbyVisionSample.prepare(
                    frame, orientation: orientation, pictureValues: pictureValues,
                    processing: processing, using: reconstructor, request: request
                )
            }
            // The system layer can't show every decoded format; a picture it would refuse
            // must not replace the one on screen.
            guard !VideoDisplaySample.requiresMetal(frame.pixelBuffer) else { return nil }
            return frame
        }
    }
}
