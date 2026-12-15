import AVFoundation
import Foundation

public protocol AudioRendering: AnyObject, Sendable {
    var isEnabled: Bool { get }
    var isReadyForMoreMediaData: Bool { get async }
    func waitUntilReady() async -> Bool
    /// While `true`, `waitUntilReady()` returns `false` at once and ends any wait in
    /// progress without discarding audio. Set for a seek, when the paused clock would
    /// starve a waiting renderer.
    func setWaitsInterrupted(_ interrupted: Bool) async

    func setVolume(_ volume: Float)
    func enqueue(_ buffer: sending AVAudioPCMBuffer, pts: Double, volume: Float) async
    func enqueueBatch(_ frames: sending [(AVAudioPCMBuffer, Double)], volume: Float) async
    func flushPending() async
    func flush() async

    func setPlaybackState(isPlaying: Bool, rate: Double)

    func currentPlaybackPTS() async -> Double?

    /// Whether the backend accepts compressed packets that the system decodes.
    var supportsCompressedAudio: Bool { get }
    /// Returns `false` if the system rejected the stream.
    func enqueueCompressed(_ packets: [CompressedAudioPacket], format: CompressedAudioFormat) async -> Bool

    /// Takes an HDMI receiver for `source` if the user opted in and the device supports it.
    func prepareBitstream(_ source: BitstreamSource) async -> Bool
    /// Sends packets of the prepared source to the receiver untouched.
    func enqueueBitstream(_ packets: [FFmpegDemuxerPacket]) async
    func stopBitstream() async
    /// Whether the receiver was lost and the source must be routed again.
    func bitstreamNeedsReroute() async -> Bool
}

extension AudioRendering {
    public func setWaitsInterrupted(_ interrupted: Bool) async {}

    public func flushPending() async {}

    public var supportsCompressedAudio: Bool { false }
    public func enqueueCompressed(_ packets: [CompressedAudioPacket], format: CompressedAudioFormat) async -> Bool {
        false
    }

    public func prepareBitstream(_ source: BitstreamSource) async -> Bool { false }
    public func enqueueBitstream(_ packets: [FFmpegDemuxerPacket]) async {}
    public func stopBitstream() async {}
    public func bitstreamNeedsReroute() async -> Bool { false }
}
