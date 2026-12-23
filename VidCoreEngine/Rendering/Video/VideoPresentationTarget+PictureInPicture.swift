import CoreGraphics
import QuartzCore
import CoreVideo
import Foundation

extension VideoPresentationTarget {
    /// Switches the system layer between inline and PiP samples; inline failures are set aside during PiP and
    /// restored on exit, so PiP does not retry a refused path. Clears on new file or flush.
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
        // Composed PiP and inline samples differ, so replace the queue either way; a restored inline failure
        // stops feeding the layer, so its PiP picture must go once Metal has drawn.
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

    /// Keeps the system layer playing raw frames under Metal during inline Metal playback so automatic PiP
    /// stays available (it needs a visible playing layer); unsupported formats are skipped, not failed.
    public func setPictureInPictureStandby(_ enabled: Bool) {
        guard keepsPictureInPictureStandby != enabled else { return }
        let fedNative = allowsNativeFeed
        keepsPictureInPictureStandby = enabled
        updateTimebase()
        settingsChanged(fedNative: fedNative)
    }

    /// Raw frames go to the hidden system layer during inline Metal playback when settings need Metal or the
    /// stream was refused (an interlaced stream would leave it idle and block automatic PiP).
    var feedsPictureInPictureStandby: Bool {
        keepsPictureInPictureStandby && !isPictureInPictureActive
            && (!settingsAllowNative || nativeFailed || (!usesDirectVideo && !showsDolbyVision))
    }

    /// The standby takes decoded frames as they are unless it is the healthy system Dolby Vision path held
    /// under Metal by settings; it is never seen, so raw frames need no preparation.
    var standbyTakesRawFrames: Bool { feedsPictureInPictureStandby && (!showsDolbyVision || nativeFailed) }

    /// Whether the standby's pictures could stand in for Metal's (only those the system path would present).
    private var standbyPicturesAreDisplayable: Bool { !standbyTakesRawFrames && !nativeFailed }

    /// The standby needs one picture after each reset (load, seek, settings, PiP exit, fallback) so iOS
    /// treats it as playing for automatic PiP; later frames would only cost decode coupling and power.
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

    /// Pre-warms Metal and updates inline framing before AVKit's PiP zoom-back animation; `ready` runs once
    /// Metal has drawn the current frame (or immediately if inline stays native).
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

    /// The system layer sits above Metal except while it is the standby (or restoring with Metal after the
    /// PiP window lands) and Metal's picture is current, avoiding stale pictures and AVKit's fading
    /// indicator.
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

    /// Connects the iOS PiP controller's player so processed frames can include subtitles; safe before a file loads.
    public func attachPictureInPicture(_ player: MediaPlayer) {
        pictureInPicture.attach(player: player)
    }

    func pictureInPictureSnapshot(for frame: VideoFrame) -> PictureInPictureSnapshot? {
        guard isPictureInPictureActive else { return nil }
        if pictureInPicture.consumeLayoutChange(picture, geometry) { layout(in: bounds) }
        return pictureInPicture.snapshot(for: frame, geometry: geometry, picture: picture)
    }

    /// Prepares a composed PiP sample, falling back to the native prepared/raw picture if GPU composition cannot run.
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
            // The system layer can't show every decoded format; a refused picture must not replace the one on screen.
            guard !VideoDisplaySample.requiresMetal(frame.pixelBuffer) else { return nil }
            return frame
        }
    }
}
