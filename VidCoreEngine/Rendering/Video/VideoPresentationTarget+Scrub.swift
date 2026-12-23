import Foundation
import OSLog

extension VideoPresentationTarget {
    static let sliderScrubPresentationKey = "SliderScrubPresentation"

    /// Slider and trackpad previews arrive via `display(_:)`; the system layer takes them only when it
    /// already owns the screen, otherwise Metal draws them.
    func beginScrubPresentation(allowsSystemLayer: Bool) {
        guard !isScrubbingPresentation else { return }
        isScrubbingPresentation = true
        if allowsSystemLayer, systemLayerShowsVideo, !isPictureInPictureActive,
            UserDefaults.standard.string(forKey: Self.sliderScrubPresentationKey) != "metal" {
            // Keep the native picture visible while dropping queued timed playback samples.
            resetNative(removingImage: false)
            isSystemScrub = true
            return
        }
        // Stop consuming playback frames before uncovering the Metal layer.
        metal.beginScrubPresentation()
        if usesDirectVideo || showsDolbyVision { resetNative(removingImage: true) }
    }

    func endScrubPresentation() {
        endSystemScrub()
        isScrubbingPresentation = false
        metal.endScrubPresentation()
    }

    /// The system layer is visible and ready for samples in its current format.
    var systemLayerShowsVideo: Bool {
        !sampleBufferDisplayLayer.isHidden && hasNativeFrame && metalIsCovered && !nativeFailed && settingsAllowNative
            && videoTimebase != nil && (allowsDirectVideo || compatibilityID != nil)
    }

    /// With `uncoveringMetal`, Metal takes over the rest of the scrub and draws before the system layer hides.
    func endSystemScrub(uncoveringMetal: Bool = false) {
        guard isSystemScrub else { return }
        isSystemScrub = false
        if uncoveringMetal {
            metal.beginScrubPresentation()
            logger.notice("Scrub moved to Metal")
        }
    }
}
