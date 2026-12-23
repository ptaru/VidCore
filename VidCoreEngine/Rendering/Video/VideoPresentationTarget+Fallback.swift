import AVFoundation
import Foundation
import OSLog

extension VideoPresentationTarget {
    public func flush() {
        // Stream-set refusals hold after a seek; retrying would fail again and flip visibility on every seek or scrub.
        if nativeFailure?.persistsAcrossSeeks != true { nativeFailure = nil }
        failedOrientation = nil
        inlineFailureDuringPictureInPicture = nil
        resetNative(removingImage: false)
        metal.flush()
    }

    /// The system layer cannot take a sample: inline Metal takes over, but as the hidden PiP standby the
    /// sample is dropped (and a stuck renderer flushed) so automatic PiP stays available.
    func refuseNative(_ reason: DolbyVisionFallbackReason = .systemUnavailable) {
        guard feedsPictureInPictureStandby else { return fallBackToMetal(reason: reason) }
        let renderer = sampleBufferDisplayLayer.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
            renderer.flush(removingDisplayedImage: false)
        }
    }

    func fallBackToMetal(reason: DolbyVisionFallbackReason = .systemUnavailable) {
        if usesDirectVideo {
            logger.notice("System video falling back to Metal. \(String(describing: reason), privacy: .public)")
        } else {
            logger.notice("Falling back to Metal. \(reason.explanation, privacy: .public)")
        }
        nativeFailure = reason
        failedOrientation = geometry.pixelOrientation.flatMap { $0.isIdentity ? nil : $0 }
        resetNative(removingImage: true)
        // A stream-level refusal moves the system layer to the standby under Metal.
        if feedsPictureInPictureStandby { resumeNative() }
    }

    /// Stops feeding the system layer while settings need Metal, and resumes from the on-screen frame afterwards.
    func settingsChanged(fedNative: Bool) {
        let allowsNative = allowsNativeFeed
        if fedNative && !allowsNative {
            resetNative(removingImage: true)
        } else if !fedNative && allowsNative {
            nativeFailure = nil
            failedOrientation = nil
            resumeNative()
        }
        updateVisibility()
    }
}
