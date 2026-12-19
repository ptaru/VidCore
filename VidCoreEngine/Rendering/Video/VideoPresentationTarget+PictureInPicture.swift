import CoreGraphics
import QuartzCore
import CoreVideo
import Foundation

extension VideoPresentationTarget {
    /// Switches the system layer between inline and PiP samples. An inline failure is set aside
    /// while PiP feeds its own samples and restored on return, so leaving PiP does not retry a
    /// Dolby Vision path that refused this file; drops on a new file or flush.
    public func setPictureInPictureActive(_ active: Bool) {
        restoreRevealTask?.cancel()
        restoreRevealTask = nil
        restoreFinishTask?.cancel()
        restoreFinishTask = nil
        let wasRestoring = isRestoringFromPictureInPicture
        isRestoringFromPictureInPicture = false
        isMetalRestoreRevealed = false
        isFinishingPictureInPictureRestore = false
        if !active { drainMetalCurrentWaiters() }
        guard isPictureInPictureActive != active else { return }
        if !active && keepsPictureInPictureStandby && !inlineUsesMetalAfterPictureInPicture
            && (wasRestoring || metalIsCurrent) {
            isFinishingPictureInPictureRestore = true
            restoreFinishTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self, self.isFinishingPictureInPictureRestore else { return }
                self.isFinishingPictureInPictureRestore = false
                self.restoreFinishTask = nil
                self.updateVisibility()
            }
        }
        isPictureInPictureActive = active
        pictureInPicture.didChangeActive(active)
        layout(in: bounds)
        updateTimebase()
        let nowAllowed = allowsNativeFeed && (allowsDirectVideo || compatibilityID != nil || standbyTakesRawFrames)
        let restoresFailure = !active && inlineFailureDuringPictureInPicture != nil
        // Composed PiP samples and inline samples differ, so the queue is replaced either way.
        // A restored inline failure feeds the layer nothing more, so its PiP picture must go
        // (once Metal has drawn) rather than stay on top as a frozen frame.
        resetNative(removingImage: !nowAllowed || restoresFailure)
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
        if nowAllowed && (!nativeFailed || feedsPictureInPictureStandby) { resumeNative() }
        updateVisibility()
    }

    /// Keeps the system layer playing raw frames under Metal while inline playback needs Metal,
    /// so the system can auto-start PiP (it only does from a visible playing layer). Metal covers
    /// it; formats the system layer cannot show are skipped rather than failed.
    public func setPictureInPictureStandby(_ enabled: Bool) {
        guard keepsPictureInPictureStandby != enabled else { return }
        let fedNative = allowsNativeFeed
        keepsPictureInPictureStandby = enabled
        updateTimebase()
        settingsChanged(fedNative: fedNative)
    }

    /// Raw frames go to the hidden-behind system layer during inline Metal playback: when
    /// settings need Metal, or when the stream itself was refused (an interlaced stream would
    /// otherwise leave the layer idle and automatic PiP unavailable).
    var feedsPictureInPictureStandby: Bool {
        keepsPictureInPictureStandby && !isPictureInPictureActive
            && (!settingsAllowNative || nativeFailed || (!usesDirectVideo && !showsDolbyVision))
    }

    /// The standby takes decoded frames as they are unless it is the healthy system Dolby
    /// Vision path held under Metal by settings; the layer is never seen, so raw frames need
    /// no preparation and cannot fail it.
    var standbyTakesRawFrames: Bool { feedsPictureInPictureStandby && (!showsDolbyVision || nativeFailed) }

    /// Whether the standby's pictures could stand in for Metal's for a moment (only those the
    /// system path would itself present).
    private var standbyPicturesAreDisplayable: Bool { !standbyTakesRawFrames && !nativeFailed }

    /// The standby needs one picture after each reset (load, seek, settings change, PiP exit,
    /// fallback): with its timebase running, iOS treats the layer as playing and offers
    /// automatic PiP, and PiP feeds composed frames itself once active. Later frames would only
    /// cost decode coupling and power under Metal. Until a sample is enqueued, frames keep coming
    /// one at a time, so a refused or skipped one does not leave the layer empty.
    var standbyWantsFrame: Bool {
        !feedsPictureInPictureStandby || (!standbyHasFrame && nativeQueue.isEmpty)
    }

    /// Whether frames go to the system layer, shown or as the PiP standby.
    var allowsNativeFeed: Bool { settingsAllowNative || feedsPictureInPictureStandby }

    /// Non-orthogonal orientation and forced deinterlacing need the Metal draw path.
    var settingsAllowNative: Bool {
        isPictureInPictureActive || inlineSettingsAllowNative
    }

    var inlineSettingsAllowNative: Bool {
        guard let orientation = geometry.pixelOrientation, picture.deinterlace.mode != .forced else { return false }
        guard usesDirectVideo else { return true }
        var defaults = VideoPictureAdjustments()
        defaults.deinterlace = picture.deinterlace
        defaults.processing.matchDisplayRefreshRate = picture.processing.matchDisplayRefreshRate
        defaults.processing.adaptiveQuality = picture.processing.adaptiveQuality
        return orientation.isIdentity && picture == defaults
    }

    func addMetalCurrentWaiter(_ ready: @escaping @MainActor () -> Void) {
        metalCurrentWaiters.append(ready)
    }

    func drainMetalCurrentWaiters() {
        guard !metalCurrentWaiters.isEmpty else { return }
        let waiters = metalCurrentWaiters
        metalCurrentWaiters.removeAll()
        waiters.forEach { $0() }
    }

    var restoresInlineFailureOnPictureInPictureExit: Bool {
        guard let saved = inlineFailureDuringPictureInPicture else { return false }
        return saved.orientation == nil || saved.orientation == geometry.pixelOrientation
    }

    var inlineUsesMetalAfterPictureInPicture: Bool {
        !inlineSettingsAllowNative || restoresInlineFailureOnPictureInPictureExit || (!usesDirectVideo && !showsDolbyVision)
    }

    /// Pre-warms Metal and updates inline framing before AVKit's PiP zoom-back animation starts.
    /// Invokes `ready` once Metal has drawn the current frame (or immediately if inline stays native
    /// without standby bridging).
    public func prepareForPictureInPictureRestore(_ ready: (@MainActor () -> Void)? = nil) {
        guard isPictureInPictureActive else {
            ready?()
            return
        }
        restoreFinishTask?.cancel()
        restoreFinishTask = nil
        isFinishingPictureInPictureRestore = false
        if !isRestoringFromPictureInPicture {
            isRestoringFromPictureInPicture = true
            isMetalRestoreRevealed = false
            restoreRevealTask?.cancel()
            restoreRevealTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(300))
                } catch {
                    return
                }
                guard let self, self.isRestoringFromPictureInPicture else { return }
                self.isMetalRestoreRevealed = true
                self.restoreRevealTask = nil
                self.updateStandbyLayerOrder()
            }
        }
        layout(in: bounds)
        updateVisibility()
        if metalIsCurrent || (!keepsPictureInPictureStandby && !inlineUsesMetalAfterPictureInPicture) {
            ready?()
        } else if let ready {
            addMetalCurrentWaiter(ready)
        }
    }

    /// The system layer sits above Metal except while it is the standby (or restoring with
    /// Metal once the PiP window has landed) and Metal's picture is current, so neither switch
    /// shows a stale picture or AVKit's fading indicator view.
    func updateStandbyLayerOrder() {
        let bridgeWithMetal = (isRestoringFromPictureInPicture && isMetalRestoreRevealed)
            || isFinishingPictureInPictureRestore
        let behindMetal = (feedsPictureInPictureStandby && (metalIsCurrent || !standbyPicturesAreDisplayable))
            || (bridgeWithMetal && metalIsCurrent)
        let position: CGFloat = behindMetal ? -1 : 0
        let layer = nativeOrderLayer ?? nativeViewport
        guard layer.zPosition != position else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.zPosition = position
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
