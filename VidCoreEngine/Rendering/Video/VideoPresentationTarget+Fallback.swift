import AVFoundation
import Foundation
import OSLog

extension VideoPresentationTarget {
    public func flush() {
        // A refusal set by the stream holds after a seek: retrying the system layer would
        // only fail again and flip visibility on every seek or scrub release.
        if nativeFailure?.persistsAcrossSeeks != true { nativeFailure = nil }
        failedOrientation = nil
        inlineFailureDuringPictureInPicture = nil
        resetNative(removingImage: false)
        metal.flush()
    }

    /// The system layer cannot take a sample. Inline, Metal takes over; while the PiP standby
    /// feeds the layer under Metal the sample is dropped instead (and a stuck renderer flushed),
    /// so the layer keeps playing for automatic PiP rather than failing over again.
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

    /// Stops feeding the system layer while settings need Metal and resumes from the frame
    /// on screen once they no longer do.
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
