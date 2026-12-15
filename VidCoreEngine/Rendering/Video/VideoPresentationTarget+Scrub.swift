import Foundation
import OSLog

extension VideoPresentationTarget {
    /// Setting that forces surface scrubs onto Metal, for comparing the two paths.
    static let surfaceScrubPresentationKey = "SurfaceScrubPresentation"

    static let sliderScrubPresentationKey = "SliderScrubPresentation"

    /// Sliders deliver immediate frames (including prepared Dolby Vision samples); surface gestures
    /// use the display link to choose decoded pictures. Use native only when the system layer
    /// already owns the screen.
    func beginScrubPresentation(window: SurfaceWindow? = nil, slider: Bool = false) {
        guard !isScrubbingPresentation else { return }
        isScrubbingPresentation = true
        if slider, systemLayerShowsVideo, !isPictureInPictureActive,
            UserDefaults.standard.string(forKey: Self.sliderScrubPresentationKey) != "metal" {
            // Slider previews arrive via display(_:); keep the native picture visible while
            // dropping queued timed playback samples.
            resetNative(removingImage: false)
            isSystemScrub = true
            return
        }
        if let window, canPresentScrubOnSystemLayer {
            beginSystemScrub(window: window)
            return
        }
        // Stop consuming playback frames before uncovering the Metal layer.
        metal.beginScrubPresentation(window: window)
        if usesDirectVideo || showsDolbyVision { resetNative(removingImage: true) }
    }

    func endScrubPresentation() {
        endSystemScrub()
        isScrubbingPresentation = false
        metal.endScrubPresentation()
    }

    private var canPresentScrubOnSystemLayer: Bool {
        UserDefaults.standard.string(forKey: Self.surfaceScrubPresentationKey) != "metal"
            && systemLayerShowsVideo
    }

    // MARK: - Surface scrub on the system layer

    /// The system layer is visible and ready for samples in its current format.
    var systemLayerShowsVideo: Bool {
        !sampleBufferDisplayLayer.isHidden && hasNativeFrame && metalIsCovered && !nativeFailed && settingsAllowNative
            && videoTimebase != nil && (allowsDirectVideo || compatibilityID != nil)
    }

    /// Keeps the system picture up and hands it each picture Metal's covered display
    /// link chooses from `window`. Queued playback samples are dropped.
    func beginSystemScrub(window: SurfaceWindow) {
        resetNative(removingImage: false)
        isSystemScrub = true
        metal.beginScrubPresentation(window: window)
        metal.setSystemScrubSink { [weak self] frame in self?.presentScrubPicture(frame) }
        logger.debug("Surface scrub on the system layer")
    }

    /// Stops the hand-off. With `uncoveringMetal`, Metal takes over the rest of the scrub:
    /// it keeps the window and draws the current picture before the system layer hides.
    func endSystemScrub(uncoveringMetal: Bool = false) {
        guard isSystemScrub else { return }
        isSystemScrub = false
        metal.setSystemScrubSink(nil)
        if uncoveringMetal {
            metal.beginScrubPresentation(window: nil)
            logger.notice("Scrub moved to Metal")
        }
    }

    /// The display link already selected this picture. Queue it directly without
    /// calling display(_:), which would discard the gesture window.
    private func presentScrubPicture(_ decoded: VideoFrame) {
        guard isSystemScrub, isScrubbingPresentation, let orientation = geometry.pixelOrientation else { return }
        let frame = decoded.maskingActiveArea(picture.processing.maskBlackBars)
        let eligible: Bool
        if allowsDirectVideo {
            eligible = !usesDirectVideo || frame.doviProfile == 0
        } else if frame.doviProfile != profile {
            eligible = false
        } else if frame.doviProfile == 7, frame.enhancement != nil {
            // Preserve the full-size pair and prepare the reconstructed signal with its
            // matching RPU, as for an immediate slider sample.
            eligible = !isPictureInPictureActive
        } else if frame.doviProfile == 5 {
            eligible = DolbyVisionSample.presentsProfile5Natively(
                frame, orientation: orientation, pictureValues: picture.shaderValues, processing: picture.processing)
        } else {
            eligible = frame.enhancement == nil && !DolbyVisionSample.needsPixelPreparation(
                frame, orientation: orientation, pictureValues: picture.shaderValues, processing: picture.processing)
        }
        let renderer = sampleBufferDisplayLayer.sampleBufferRenderer
        guard eligible, !VideoDisplaySample.requiresMetal(frame.pixelBuffer),
              !renderer.requiresFlushToResumeDecoding, renderer.status != .failed
        else {
            // Not a system failure: playback can still use the system layer afterwards.
            resetNative(removingImage: true)
            return
        }
        submitNative(decoded, immediately: true)
    }
}
