import CoreMedia
import CoreVideo
import Foundation
import MediaCore

/// Wraps a decoded or prepared picture for timed or immediate system presentation.
enum VideoDisplaySample {
    static func requiresMetal(_ pixels: CVPixelBuffer) -> Bool {
        FFmpegVideoFrame.privatePlanarDepth(CVPixelBufferGetPixelFormatType(pixels)) > 0
            || CVBufferHasAttachment(pixels, ColorDescription.bt2020ConstantLuminanceKey)
    }

    /// `acceptsFields` admits interlaced pictures, for a layer that is never seen (the PiP standby).
    static func make(
        from frame: VideoFrame, duration: CMTime, immediately: Bool, acceptsFields: Bool = false
    ) -> CMSampleBuffer? {
        guard !requiresMetal(frame.pixelBuffer), acceptsFields || frame.fieldOrder == .progressive,
              frame.sourcePresentationTime.isFinite else { return nil }
        let pixels = frame.pixelBuffer
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &description
        ) == noErr, let description else { return nil }

        var timing = CMSampleTimingInfo(
            duration: frame.sourceDuration.isFinite && frame.sourceDuration > 0
                ? CMTime(seconds: frame.sourceDuration, preferredTimescale: 600_000)
                : duration,
            presentationTimeStamp: CMTime(seconds: frame.sourcePresentationTime, preferredTimescale: 600_000),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescription: description,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        if immediately, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
