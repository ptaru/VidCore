import Foundation

/// Stage timings of one discrete seek, measured from the request.
public struct SeekTiming: Sendable, Equatable, Encodable {
    public enum Path: String, Sendable, Encodable {
        /// Decoded forward through packets already queued, without a demuxer seek.
        case buffered
        /// Demuxer seek, keyframe search and decode up to the target.
        case decoded
    }

    public var target: Double
    public var path: Path
    /// Waiting for an earlier seek, scrub preparation or reverse playback to finish.
    public var waitMilliseconds: Double = 0
    /// Quiescing the worker and resetting queues; clock pause and audio flush run beside the decoder seek.
    public var quiesceMilliseconds: Double = 0
    /// The decoder's seek as a whole: the stages below plus their overhead.
    public var decoderMilliseconds: Double = 0
    /// Subtitle cue recovery before the keyframe.
    public var subtitlePrerollMilliseconds: Double?
    /// Demuxer seek and search for the video keyframe.
    public var anchorMilliseconds: Double?
    /// Search for a keyframe that also starts the Dolby Vision enhancement layer.
    public var enhancementAnchorMilliseconds: Double?
    /// Decoding from the keyframe up to the picture at the target.
    public var decodeMilliseconds: Double?
    public var decodedFrames: Int?
    /// Pictures before the target that nothing references, skipped without decoding.
    public var skippedFrames: Int?
    /// Seconds between the keyframe and the target.
    public var anchorDistance: Double?
    public var subtitleRebuildMilliseconds: Double = 0
    /// After the target picture is up, waiting for the parallel audio stop before moving the clock.
    public var audioStopWaitMilliseconds: Double?
    /// Putting the target picture on screen.
    public var displayMilliseconds: Double = 0
    /// Request until the target picture is on screen.
    public var firstFrameMilliseconds: Double = 0
    /// Restarting the worker and waiting for it to prime; nil when the seek ends paused.
    public var resumeMilliseconds: Double?
    /// Request until the clock runs again, or until the seek ends paused.
    public var totalMilliseconds: Double = 0
}

/// The decoder's share of a seek, recorded by `MediaDecoder.seek` under its state lock.
struct SeekDecoderBreakdown: Sendable {
    var subtitlePrerollMilliseconds: Double?
    var anchorMilliseconds: Double?
    var enhancementAnchorMilliseconds: Double?
    var decodeMilliseconds: Double?
    var decodedFrames: Int?
    var skippedFrames: Int?
    var anchorDistance: Double?
}

extension ContinuousClock.Instant {
    var millisecondsElapsed: Double {
        let (seconds, attoseconds) = (ContinuousClock.now - self).components
        return Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    }
}
