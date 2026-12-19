import Foundation
import MediaCore
import CoreMedia

public struct MKVContainerMetadata: Sendable {
    public var formatLongName: String?
    public var durationSeconds: Double?
}

public struct MKVTrackMetadata: Sendable {
    public static let empty = MKVTrackMetadata()
    public var profile: String?
    public var pixFmt: String?
    public var language: String?
    public var title: String?
}

public enum MKVMetadataConfidence: String, Sendable {
    case definitive
    case fallback
}

public enum MKVCodecConfigSource: String, Sendable {
    case containerOnly
    case mixed
    case bitstreamHydrated
}

public struct MKVVideoBitstreamMetadata: Sendable {
    public var bitDepthLuma: Int?
    public var bitDepthChroma: Int?
    public var colorPrimariesCode: Int?
    public var transferCharacteristicsCode: Int?
    public var matrixCoefficientsCode: Int?
    public var fullRange: Bool?
    public var interlaced: Bool?
    public var topFieldFirst: Bool?
    public var chromaSitingHorz: Int?
    public var chromaSitingVert: Int?
    /// Bitstream (VUI) chroma location, H.273 codes 0...5; Matroska's siting elements win.
    public var bitstreamChromaLocationTop: Int?
    public var bitstreamChromaLocationBottom: Int?
    public var chromaFormat: Int?
    public var profileIDC: Int?
    public var levelIDC: Int?
    public var encodedWidth: Int32?
    public var encodedHeight: Int32?
    public var codedWidth: Int32?
    public var codedHeight: Int32?
    public var cleanApertureWidth: Int32?
    public var cleanApertureHeight: Int32?
    public var cleanApertureHorizontalOffset: Double?
    public var cleanApertureVerticalOffset: Double?
    public var sampleAspectRatioNum: Int?
    public var sampleAspectRatioDen: Int?
    public var masteringDisplay: MasteringDisplayColorVolume?
    public var contentLight: ContentLightLevel?
    /// Projection pose in degrees (yaw, pitch, roll); roll is counter-clockwise.
    public var projectionPose: MKVProjectionPose?
    public var confidence: MKVMetadataConfidence
}

public struct MKVProjectionPose: Sendable, Equatable {
    public var yaw = 0.0
    public var pitch = 0.0
    public var roll = 0.0
}

public enum MKVTrackType: String, Sendable {
    case video
    case audio
    case subtitle
    case other
}

public struct MKVSampleModel: Sendable, Equatable {
    private static let nanosecondsPerSecond: Double = 1_000_000_000.0
    private static let missingTimeValue: Int64 = Int64.min
    private static let invalidTimeValue: Int64 = Int64.max
    private static let keyframeFlag: UInt8 = 1 << 0
    private static let invisibleFlag: UInt8 = 1 << 1
    private static let leadingPicturesFlag: UInt8 = 1 << 2

    /// Decoded trim metadata; the compressed packet duration remains unchanged.
    public var trimStartNanoseconds: Int64 = 0
    public var trimEndNanoseconds: Int64 = 0
    public var nextDecodeOffset: Int64? = nil
    public var hasCanonicalTiming: Bool = false

    private var ptsNanos: Int64
    private var dtsNanos: Int64
    private var nextDTSNanos: Int64 = Self.missingTimeValue
    private var durationNanos: Int64
    private var offsetBytes: Int64
    private var sizeBytes: Int
    private var flags: UInt8

    public init(pts: Double, dts: Double?, duration: Double?, offset: Int64, size: Int, keyframe: Bool, isInvisible: Bool = false) {
        self.ptsNanos = MKVSampleModel.toNanos(pts)
        self.dtsNanos = dts.map(MKVSampleModel.toNanos) ?? MKVSampleModel.missingTimeValue
        self.durationNanos = duration.map(MKVSampleModel.toNanos) ?? MKVSampleModel.missingTimeValue
        self.offsetBytes = offset
        self.sizeBytes = size
        self.flags = keyframe ? Self.keyframeFlag : 0
        if isInvisible { self.flags |= Self.invisibleFlag }
    }

    public var isInvisible: Bool {
        (flags & Self.invisibleFlag) != 0
    }

    /// This keyframe is followed in decode order by pictures with earlier PTS.
    public internal(set) var hasLeadingPictures: Bool {
        get { (flags & Self.leadingPicturesFlag) != 0 }
        set {
            if newValue {
                flags |= Self.leadingPicturesFlag
            } else {
                flags &= ~Self.leadingPicturesFlag
            }
        }
    }

    public var pts: Double {
        get { MKVSampleModel.fromNanos(ptsNanos) }
        set { ptsNanos = MKVSampleModel.toNanos(newValue) }
    }

    public var dts: Double? {
        get { dtsNanos == MKVSampleModel.missingTimeValue ? nil : MKVSampleModel.fromNanos(dtsNanos) }
        set { dtsNanos = newValue.map(MKVSampleModel.toNanos) ?? MKVSampleModel.missingTimeValue }
    }

    /// DTS of the exact successor, captured even when that sample is outside a cursor view.
    public internal(set) var nextDecodeTimestamp: Double? {
        get { nextDTSNanos == Self.missingTimeValue ? nil : Self.fromNanos(nextDTSNanos) }
        set { nextDTSNanos = newValue.map(Self.toNanos) ?? Self.missingTimeValue }
    }

    /// Codec/container packet duration, also used as the terminal decode duration.
    public var duration: Double? {
        get { durationNanos == MKVSampleModel.missingTimeValue ? nil : MKVSampleModel.fromNanos(durationNanos) }
        set { durationNanos = newValue.map(MKVSampleModel.toNanos) ?? MKVSampleModel.missingTimeValue }
    }

    public var offset: Int64 {
        get { offsetBytes }
        set { offsetBytes = newValue }
    }

    public var size: Int {
        get { sizeBytes }
        set { sizeBytes = newValue }
    }

    public var keyframe: Bool {
        get { (flags & MKVSampleModel.keyframeFlag) != 0 }
        set {
            if newValue {
                flags |= MKVSampleModel.keyframeFlag
            } else {
                flags &= ~MKVSampleModel.keyframeFlag
            }
        }
    }

    private static func toNanos(_ seconds: Double) -> Int64 {
        // Keep invalid input as a sentinel for asynchronous validation instead of trapping or erasing evidence.
        guard let nanos = Int64(exactly: (seconds * nanosecondsPerSecond).rounded()),
              nanos != missingTimeValue, nanos != invalidTimeValue else { return invalidTimeValue }
        return nanos
    }

    private static func fromNanos(_ nanos: Int64) -> Double {
        nanos == invalidTimeValue || nanos == missingTimeValue ? .nan : Double(nanos) / nanosecondsPerSecond
    }
}

public struct MKVTrackModel: Sendable {
    public var index: Int
    public var type: MKVTrackType
    public var codec: String
    public var width: Int32
    public var height: Int32
    public var extradata: Data?
    /// Bytes prepended to each stored frame when Matroska uses header stripping.
    public var strippedHeader: Data? = nil
    public var effectiveExtradata: Data?
    public var codecConfigSource: String?
    public var dolbyVisionConfigurationData: Data?
    public var fourcc: String?
    public var timescale: Int
    public var nominalFPS: Double?
    public var frameDuration: Int64?
    public var sampleRate: Double?
    public var channels: UInt32?
    public var audioBitDepth: UInt32?
    public var samplesPerFrame: Int?
    public var codecDelay: Double?
    public var seekPreRoll: Double?
    public var videoMetadata: MKVVideoBitstreamMetadata?
    public var containerVideoMetadata: MKVVideoBitstreamMetadata?
    public var observedFrameReordering: Bool = false
    public var maxReorderFrames: Int?
    public var isEnabledTrack: Bool
    public var isDefaultTrack: Bool
    public var metadata: MKVTrackMetadata
    public var samples: [MKVSampleModel]

    public init(index: Int, type: MKVTrackType, codec: String, width: Int32, height: Int32, extradata: Data?, effectiveExtradata: Data?, codecConfigSource: String?, dolbyVisionConfigurationData: Data?, fourcc: String?, timescale: Int, nominalFPS: Double?, frameDuration: Int64?, sampleRate: Double?, channels: UInt32?, audioBitDepth: UInt32?, samplesPerFrame: Int?, codecDelay: Double?, seekPreRoll: Double?, videoMetadata: MKVVideoBitstreamMetadata?, containerVideoMetadata: MKVVideoBitstreamMetadata?, maxReorderFrames: Int?, isEnabledTrack: Bool, isDefaultTrack: Bool, metadata: MKVTrackMetadata, samples: [MKVSampleModel]) {
        self.index = index
        self.type = type
        self.codec = codec
        self.width = width
        self.height = height
        self.extradata = extradata
        self.effectiveExtradata = effectiveExtradata
        self.codecConfigSource = codecConfigSource
        self.dolbyVisionConfigurationData = dolbyVisionConfigurationData
        self.fourcc = fourcc
        self.timescale = timescale
        self.nominalFPS = nominalFPS
        self.frameDuration = frameDuration
        self.sampleRate = sampleRate
        self.channels = channels
        self.audioBitDepth = audioBitDepth
        self.samplesPerFrame = samplesPerFrame
        self.codecDelay = codecDelay
        self.seekPreRoll = seekPreRoll
        self.videoMetadata = videoMetadata
        self.containerVideoMetadata = containerVideoMetadata
        self.maxReorderFrames = maxReorderFrames
        self.isEnabledTrack = isEnabledTrack
        self.isDefaultTrack = isDefaultTrack
        self.metadata = metadata
        self.samples = samples
    }

    public var mediaType: CMMediaType {
        switch type {
        case .video:
            return kCMMediaType_Video
        case .audio:
            return kCMMediaType_Audio
        case .subtitle:
            return kCMMediaType_Subtitle
        case .other:
            return kCMMediaType_Metadata
        }
    }
}

public struct MKVCueSeekPoint: Sendable {
    public var timeSeconds: Double
    public var clusterOffset: Int64
    public var trackIndex: Int? = nil

    public init(timeSeconds: Double, clusterOffset: Int64, trackIndex: Int? = nil) {
        self.timeSeconds = timeSeconds
        self.clusterOffset = clusterOffset
        self.trackIndex = trackIndex
    }
}

public struct MKVIndexSnapshot: Sendable {
    public var fileName: String
    public var containerMetadata: MKVContainerMetadata
    public var tracks: [MKVTrackModel]
    public var cueSeekPoints: [MKVCueSeekPoint]
    /// Only populated by contiguous metadata scans, never inferred from sample extrema.
    public var parsedCoverage: MKVParsedCoverage? = nil
}

public struct MKVParsedCoverage: Sendable {
    public var range: Range<Int64>
    public var reachesTrackHead: Bool
    public var reachesTrackTail: Bool

    public init(range: Range<Int64>, reachesTrackHead: Bool, reachesTrackTail: Bool) {
        self.range = range
        self.reachesTrackHead = reachesTrackHead
        self.reachesTrackTail = reachesTrackTail
    }
}
