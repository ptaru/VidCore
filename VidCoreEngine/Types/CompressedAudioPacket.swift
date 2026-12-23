import AudioToolbox
import CoreMedia
import Foundation

/// Compressed audio the system decodes (e.g. E-AC-3 with Atmos JOC), passed through so Core Audio renders
/// object metadata spatially rather than FFmpeg's channel-bed downmix. Sendable: payload immutable once demuxed.
public struct CompressedAudioPacket: @unchecked Sendable {
    public let packet: FFmpegDemuxerPacket
    /// Presentation time of the first sample.
    public let presentationTime: Double
    /// Samples the packet decodes to.
    public let frameCount: Int
    /// Leading samples to discard after a seek.
    public let trimFrames: Int
    /// Trailing samples to discard where the track's edit ends inside the packet.
    public var endTrimFrames = 0
}

/// Sendable: wraps an immutable CMFormatDescription.
public struct CompressedAudioFormat: @unchecked Sendable {
    public let description: CMAudioFormatDescription
    public let sampleRate: Double
    public let framesPerPacket: Int
    /// The `dec3` cookie signals JOC, so Core Audio can render the stream as Dolby Atmos.
    public let isAtmos: Bool

    func makeSampleBuffer(_ item: CompressedAudioPacket) -> CMSampleBuffer? {
        guard let block = item.packet.createCMBlockBuffer() else { return nil }
        return makeSampleBuffer(
            block, time: item.presentationTime, trim: item.trimFrames, endTrim: item.endTrimFrames)
    }

    func makeSampleBuffer(_ block: CMBlockBuffer, time: Double, trim: Int, endTrim: Int = 0) -> CMSampleBuffer? {
        let timescale = CMTimeScale(sampleRate.rounded())
        var packetDescription = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(CMBlockBufferGetDataLength(block)))
        let start = CMTimeValue((time * sampleRate).rounded())
        var sampleBuffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: description,
            sampleCount: 1,
            presentationTimeStamp: CMTime(value: start, timescale: timescale),
            packetDescriptions: &packetDescription,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return nil }
        if trim > 0 {
            let trim = CMTime(value: CMTimeValue(trim), timescale: timescale)
            CMSetAttachment(
                sampleBuffer, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                value: CMTimeCopyAsDictionary(trim, allocator: kCFAllocatorDefault),
                attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        if endTrim > 0 {
            let duration = CMTime(value: CMTimeValue(endTrim), timescale: timescale)
            CMSetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd,
                value: CMTimeCopyAsDictionary(duration, allocator: nil), attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        return sampleBuffer
    }
}
