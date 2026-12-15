import Foundation

/// One video variant of an HLS stream, as advertised in the multivariant playlist.
public struct AirPlayHLSVideoVariant: Sendable, Equatable {
    /// The variant's path component, such as `v0`.
    public let id: String
    public let width: Int
    public let height: Int
    public let frameRate: Double
    /// Peak segment bit rate of the video alone, bits per second.
    public let bandwidth: Int
    /// Average bit rate of the video alone, bits per second.
    public let averageBandwidth: Int
    /// The video's `CODECS` entry.
    public let codec: String
    /// `SUPPLEMENTAL-CODECS`, for Dolby Vision over a backward-compatible base layer.
    public let supplementalCodecs: String?
    /// `SDR`, `PQ` or `HLG`.
    public let videoRange: String
    public let isStreamCopy: Bool

    public init(
        id: String, width: Int, height: Int, frameRate: Double, bandwidth: Int, averageBandwidth: Int,
        codec: String, supplementalCodecs: String?, videoRange: String, isStreamCopy: Bool
    ) {
        self.id = id
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.bandwidth = bandwidth
        self.averageBandwidth = averageBandwidth
        self.codec = codec
        self.supplementalCodecs = supplementalCodecs
        self.videoRange = videoRange
        self.isStreamCopy = isStreamCopy
    }
}

/// One audio rendition (`EXT-X-MEDIA:TYPE=AUDIO`), alone in its group.
public struct AirPlayHLSAudioRendition: Sendable, Equatable {
    /// The rendition's path component, such as `a0`.
    public let id: String
    public let groupID: String
    public let codec: String
    public let channels: Int
    /// `CHANNELS`: the count, or `16/JOC` for Dolby Atmos.
    public let channelsAttribute: String
    /// Bits per second, counted into each variant's `BANDWIDTH`.
    public let bitrate: Int
    public let isCopy: Bool
    /// RFC 5646 language tag, if the source names one.
    public let language: String?
    public let name: String
    /// The source track's FFmpeg codec name, such as `truehd`.
    public let sourceCodecName: String?

    public init(
        id: String, groupID: String, codec: String, channels: Int, channelsAttribute: String, bitrate: Int,
        isCopy: Bool, language: String?, name: String, sourceCodecName: String? = nil
    ) {
        self.sourceCodecName = sourceCodecName
        self.id = id
        self.groupID = groupID
        self.codec = codec
        self.channels = channels
        self.channelsAttribute = channelsAttribute
        self.bitrate = bitrate
        self.isCopy = isCopy
        self.language = language
        self.name = name
    }
}

/// One WebVTT subtitle rendition (`EXT-X-MEDIA:TYPE=SUBTITLES`); all share one group.
public struct AirPlayHLSSubtitleRendition: Sendable, Equatable {
    public static let groupID = "subs"

    /// The rendition's path component, such as `s0`.
    public let id: String
    /// The `SubtitleTrackInfo.id` it sends.
    public let trackID: Int
    /// RFC 5646 language tag, if the source names one.
    public let language: String?
    /// Unique within the group: shown in the receiver's subtitle menu.
    public let name: String
    /// The track playback shows; at most one is the default.
    public let isDefault: Bool
    /// Foreign dialogue only, shown even with subtitles off.
    public let isForced: Bool
    public let isHearingImpaired: Bool

    public init(
        id: String, trackID: Int, language: String?, name: String, isDefault: Bool, isForced: Bool,
        isHearingImpaired: Bool
    ) {
        self.id = id
        self.trackID = trackID
        self.language = language
        self.name = name
        self.isDefault = isDefault
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
    }
}

/// Multivariant HLS stream: video variants paired with every audio rendition on one segment timeline.
public struct AirPlayHLSStreamInfo: Sendable, Equatable {
    /// Best first; the first is where the client starts.
    public let videoVariants: [AirPlayHLSVideoVariant]
    /// Richest first; empty without audio.
    public let audioRenditions: [AirPlayHLSAudioRendition]
    /// Text subtitle tracks as WebVTT; empty without any.
    public let subtitleRenditions: [AirPlayHLSSubtitleRendition]

    public init(
        videoVariants: [AirPlayHLSVideoVariant], audioRenditions: [AirPlayHLSAudioRendition],
        subtitleRenditions: [AirPlayHLSSubtitleRendition] = []
    ) {
        precondition(!videoVariants.isEmpty, "An HLS stream needs a video variant")
        self.videoVariants = videoVariants
        self.audioRenditions = audioRenditions
        self.subtitleRenditions = subtitleRenditions
    }

    public var primary: AirPlayHLSVideoVariant { videoVariants[0] }

    public var isStreamCopy: Bool { videoVariants.contains(where: \.isStreamCopy) }

    /// One-line account of variants and renditions, for logs and the debug overlay.
    public var summary: String {
        let video = videoVariants.map {
            "\($0.isStreamCopy ? "copy" : "encode") \($0.width)x\($0.height) \($0.videoRange) \($0.codec)"
        }
        let audio = audioRenditions.map { "\($0.isCopy ? "copy" : "encode") \($0.codec) \($0.channelsAttribute)ch" }
        let subtitles = subtitleRenditions.isEmpty ? [] : ["\(subtitleRenditions.count) WebVTT"]
        return (video + audio + subtitles).joined(separator: " · ")
    }
}

public struct AirPlayDiagnostics: Sendable {
    public let stream: AirPlayHLSStreamInfo
    /// Segment production of the video variant the client last asked for.
    public let segments: AirPlaySegmentDiagnostics?
    /// Every HLS rendition the client has asked for, in playlist order.
    public var renditions: [AirPlayRenditionDiagnostics] = []
    /// The HLS video variant the client last asked for.
    public var activeVideoID: String?
    /// The HLS audio rendition the client last asked a media segment of.
    public var activeAudioID: String?
}

public struct AirPlayRenditionDiagnostics: Sendable {
    public enum Kind: String, Sendable {
        case video, audio, iFrames, subtitles
    }

    public let id: String
    public let kind: Kind
    /// Segments and init segments requested.
    public let requests: Int
    /// Whether its generator is running; idle renditions are shut down.
    public let isActive: Bool
    public let segments: AirPlaySegmentDiagnostics
    public var lastRequestedIndex: Int?
    /// Seconds of segments ready in the cache straight after `lastRequestedIndex`.
    public var readyAheadSeconds: Double = 0
    public var idleSeconds: Double = 0
    /// For a video encode, whether it runs on a hardware encoder; nil otherwise or before it starts.
    public var usesHardwareEncoder: Bool?
    /// Segments are made when asked for, with nothing built ahead.
    public var generatesOnDemand = false
    /// How long it may go unasked before its generator shuts down; longer while in use.
    public var idleShutdownSeconds: Double?
}

public struct AirPlaySegmentDiagnostics: Sendable {
    public let totalSegments: Int
    public let cachedSegments: Int
    public let cachedBytes: Int
    public let currentGeneratingIndex: Int?
    public let lastSegmentIndex: Int?
    public let lastSegmentDuration: Double
    public let lastSegmentGenMs: Double
    public let waitingRequests: Int
    public let seekCount: Int
    public let cacheHits: Int
    public let cacheMisses: Int
}
