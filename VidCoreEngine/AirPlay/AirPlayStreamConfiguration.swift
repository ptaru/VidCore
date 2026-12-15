// What the caller asks AirPlay to send: source, selection and processing. HLS offers every variant and leaves choice to the receiver.

import Foundation

public struct AirPlayStreamConfiguration: Sendable {
    public let sourceURL: URL
    public let duration: Double
    public let editRange: ClosedRange<Double>?
    public let videoStreamIndex: Int
    public let audioStreamIndex: Int
    public let picture: VideoPictureAdjustments
    public let geometry: VideoGeometryOverrides
    /// Target segment length (6 s per authoring spec); copied video segments span keyframe to keyframe, at least this long.
    public let segmentDuration: Double
    /// Defaults to playback's choices: receiver-paced, so faster-than-real-time software VP9 only costs CPU and memory.
    public let hardware: HardwareCodecs
    /// Disables stream-copy even when eligible (useful for testing render+encode).
    public let forceReencode: Bool
    /// Text subtitle tracks for WebVTT renditions; unindexed embedded tracks are left out since reading them reads the file.
    public let subtitleTracks: [AirPlaySubtitleTrack]
    /// Beside a stream copy, builds the first re-encoded variant's first segment without waiting, for receivers rejecting the copy.
    public let warmsEncodedFallback: Bool
    /// Video variants to offer; only `.standard` is validated against Apple's tools.
    public let ladder: AirPlayLadder

    public init(
        sourceURL: URL,
        duration: Double,
        editRange: ClosedRange<Double>? = nil,
        videoStreamIndex: Int = -1,
        audioStreamIndex: Int = -1,
        picture: VideoPictureAdjustments = VideoPictureAdjustments(),
        geometry: VideoGeometryOverrides = VideoGeometryOverrides(),
        segmentDuration: Double = 6.0,
        hardware: HardwareCodecs = HardwareCodecs(),
        forceReencode: Bool = false,
        subtitleTracks: [AirPlaySubtitleTrack] = [],
        warmsEncodedFallback: Bool = true,
        ladder: AirPlayLadder = .standard
    ) {
        self.ladder = ladder
        self.warmsEncodedFallback = warmsEncodedFallback
        self.subtitleTracks = subtitleTracks
        self.sourceURL = sourceURL
        self.duration = duration
        self.editRange = editRange
        self.videoStreamIndex = videoStreamIndex
        self.audioStreamIndex = audioStreamIndex
        self.picture = picture
        self.geometry = geometry
        self.segmentDuration = segmentDuration
        self.hardware = hardware
        self.forceReencode = forceReencode
    }
}
