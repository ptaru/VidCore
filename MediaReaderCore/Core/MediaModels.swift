import Foundation
import MediaCore
import CoreMedia

public struct MediaContainerMetadata: Sendable {
    public var formatLongName: String?
    public var durationSeconds: Double?

    public init(formatLongName: String? = nil, durationSeconds: Double? = nil) {
        self.formatLongName = formatLongName
        self.durationSeconds = durationSeconds
    }
}

public struct MediaTrackMetadata: Sendable {
    public static let empty = MediaTrackMetadata()
    public var profile: String?
    public var pixFmt: String?
    public var language: String?
    public var title: String?

    public init(profile: String? = nil, pixFmt: String? = nil, language: String? = nil, title: String? = nil) {
        self.profile = profile
        self.pixFmt = pixFmt
        self.language = language
        self.title = title
    }
}

public enum MediaMetadataConfidence: String, Sendable {
    case definitive
    case fallback
}

public enum MediaCodecConfigSource: String, Sendable {
    case containerOnly
    case mixed
    case bitstreamHydrated
}

public struct MediaVideoBitstreamMetadata: Sendable {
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
    /// Bitstream (VUI) chroma location, H.273 0...5; Matroska siting wins.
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
    public var projectionPose: MediaProjectionPose?
    public var confidence: MediaMetadataConfidence

    public init(
        bitDepthLuma: Int? = nil,
        bitDepthChroma: Int? = nil,
        colorPrimariesCode: Int? = nil,
        transferCharacteristicsCode: Int? = nil,
        matrixCoefficientsCode: Int? = nil,
        fullRange: Bool? = nil,
        interlaced: Bool? = nil,
        topFieldFirst: Bool? = nil,
        chromaSitingHorz: Int? = nil,
        chromaSitingVert: Int? = nil,
        bitstreamChromaLocationTop: Int? = nil,
        bitstreamChromaLocationBottom: Int? = nil,
        chromaFormat: Int? = nil,
        profileIDC: Int? = nil,
        levelIDC: Int? = nil,
        encodedWidth: Int32? = nil,
        encodedHeight: Int32? = nil,
        codedWidth: Int32? = nil,
        codedHeight: Int32? = nil,
        cleanApertureWidth: Int32? = nil,
        cleanApertureHeight: Int32? = nil,
        cleanApertureHorizontalOffset: Double? = nil,
        cleanApertureVerticalOffset: Double? = nil,
        sampleAspectRatioNum: Int? = nil,
        sampleAspectRatioDen: Int? = nil,
        masteringDisplay: MasteringDisplayColorVolume? = nil,
        contentLight: ContentLightLevel? = nil,
        projectionPose: MediaProjectionPose? = nil,
        confidence: MediaMetadataConfidence
    ) {
        self.bitDepthLuma = bitDepthLuma
        self.bitDepthChroma = bitDepthChroma
        self.colorPrimariesCode = colorPrimariesCode
        self.transferCharacteristicsCode = transferCharacteristicsCode
        self.matrixCoefficientsCode = matrixCoefficientsCode
        self.fullRange = fullRange
        self.interlaced = interlaced
        self.topFieldFirst = topFieldFirst
        self.chromaSitingHorz = chromaSitingHorz
        self.chromaSitingVert = chromaSitingVert
        self.bitstreamChromaLocationTop = bitstreamChromaLocationTop
        self.bitstreamChromaLocationBottom = bitstreamChromaLocationBottom
        self.chromaFormat = chromaFormat
        self.profileIDC = profileIDC
        self.levelIDC = levelIDC
        self.encodedWidth = encodedWidth
        self.encodedHeight = encodedHeight
        self.codedWidth = codedWidth
        self.codedHeight = codedHeight
        self.cleanApertureWidth = cleanApertureWidth
        self.cleanApertureHeight = cleanApertureHeight
        self.cleanApertureHorizontalOffset = cleanApertureHorizontalOffset
        self.cleanApertureVerticalOffset = cleanApertureVerticalOffset
        self.sampleAspectRatioNum = sampleAspectRatioNum
        self.sampleAspectRatioDen = sampleAspectRatioDen
        self.masteringDisplay = masteringDisplay
        self.contentLight = contentLight
        self.projectionPose = projectionPose
        self.confidence = confidence
    }
}

public struct MediaProjectionPose: Sendable, Equatable {
    public var yaw: Double
    public var pitch: Double
    public var roll: Double

    public init(yaw: Double = 0.0, pitch: Double = 0.0, roll: Double = 0.0) {
        self.yaw = yaw
        self.pitch = pitch
        self.roll = roll
    }
}

public enum MediaTrackType: String, Sendable {
    case video
    case audio
    case subtitle
    case other
}

public struct MediaSample: Sendable, Equatable {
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
    /// Sample-table position (ISO BMFF); table orders because samples may be out of file order, present before
    /// decode or have zero duration. Nil when file order is decode order (Matroska).
    public var decodeOrdinal: Int64? = nil
    public var hasCanonicalTiming: Bool = false
    /// When false, dependency metadata is reported as unknown rather than inferred from keyframe status.
    public var indicatesDependsOnOthers: Bool = true
    /// Explicit depends-on-others value when `indicatesDependsOnOthers` is true; nil derives from `!keyframe`.
    public var dependsOnOthersOverride: Bool? = nil
    public var indicatesHasDependentSamples: Bool = false
    public var hasDependentSamplesOverride: Bool? = nil
    public var indicatesHasRedundantCoding: Bool = false
    public var hasRedundantCodingOverride: Bool? = nil
    public var isDroppable: Bool = false
    /// Presentation-order duration for `AVSampleCursor.currentSampleDuration` when differing from decode
    /// delta (e.g. B-frames).
    public var presentationDurationSeconds: Double? = nil

    private var ptsNanos: Int64
    private var dtsNanos: Int64
    private var nextDTSNanos: Int64 = Self.missingTimeValue
    private var durationNanos: Int64
    private var offsetBytes: Int64
    private var sizeBytes: Int
    private var flags: UInt8

    public init(pts: Double, dts: Double?, duration: Double?, offset: Int64, size: Int, keyframe: Bool, isInvisible: Bool = false) {
        self.ptsNanos = MediaSample.toNanos(pts)
        self.dtsNanos = dts.map(MediaSample.toNanos) ?? MediaSample.missingTimeValue
        self.durationNanos = duration.map(MediaSample.toNanos) ?? MediaSample.missingTimeValue
        self.offsetBytes = offset
        self.sizeBytes = size
        self.flags = keyframe ? Self.keyframeFlag : 0
        if isInvisible { self.flags |= Self.invisibleFlag }
    }

    public var isInvisible: Bool {
        (flags & Self.invisibleFlag) != 0
    }

    /// This keyframe is followed in decode order by pictures with earlier PTS.
    public var hasLeadingPictures: Bool {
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
        get { MediaSample.fromNanos(ptsNanos) }
        set { ptsNanos = MediaSample.toNanos(newValue) }
    }

    public var dts: Double? {
        get { dtsNanos == MediaSample.missingTimeValue ? nil : MediaSample.fromNanos(dtsNanos) }
        set { dtsNanos = newValue.map(MediaSample.toNanos) ?? MediaSample.missingTimeValue }
    }

    /// DTS of the exact successor, captured even when that sample is outside a cursor view.
    public var nextDecodeTimestamp: Double? {
        get { nextDTSNanos == Self.missingTimeValue ? nil : Self.fromNanos(nextDTSNanos) }
        set { nextDTSNanos = newValue.map(Self.toNanos) ?? Self.missingTimeValue }
    }

    /// Codec/container packet duration, also used as the terminal decode duration.
    public var duration: Double? {
        get { durationNanos == MediaSample.missingTimeValue ? nil : MediaSample.fromNanos(durationNanos) }
        set { durationNanos = newValue.map(MediaSample.toNanos) ?? MediaSample.missingTimeValue }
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
        get { (flags & MediaSample.keyframeFlag) != 0 }
        set {
            if newValue {
                flags |= MediaSample.keyframeFlag
            } else {
                flags &= ~MediaSample.keyframeFlag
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

public struct MediaTrackModel: Sendable {
    public var index: Int
    public var type: MediaTrackType
    public var codec: String
    public var width: Int32
    public var height: Int32
    public var extradata: Data?
    /// Bytes prepended to each frame when Matroska header-strips.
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
    public var videoMetadata: MediaVideoBitstreamMetadata?
    public var containerVideoMetadata: MediaVideoBitstreamMetadata?
    public var observedFrameReordering: Bool = false
    public var maxReorderFrames: Int?
    public var isEnabledTrack: Bool
    public var isDefaultTrack: Bool
    /// Subtitle roles when container states them.
    public var isForcedTrack = false
    public var isHearingImpairedTrack = false
    public var metadata: MediaTrackMetadata
    public var samples: [MediaSample]
    public var additionalSampleDescriptionAtoms: [String: Data]
    public var verbatimISOSampleEntry: Data?

    public init(index: Int, type: MediaTrackType, codec: String, width: Int32, height: Int32, extradata: Data?, effectiveExtradata: Data?, codecConfigSource: String?, dolbyVisionConfigurationData: Data?, fourcc: String?, timescale: Int, nominalFPS: Double?, frameDuration: Int64?, sampleRate: Double?, channels: UInt32?, audioBitDepth: UInt32?, samplesPerFrame: Int?, codecDelay: Double?, seekPreRoll: Double?, videoMetadata: MediaVideoBitstreamMetadata?, containerVideoMetadata: MediaVideoBitstreamMetadata?, maxReorderFrames: Int?, isEnabledTrack: Bool, isDefaultTrack: Bool, metadata: MediaTrackMetadata, samples: [MediaSample]) {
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
        self.additionalSampleDescriptionAtoms = [:]
        self.verbatimISOSampleEntry = nil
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



import Foundation

public struct MediaParsedCoverage: Sendable {
    public var range: Range<Int64>
    public var reachesTrackHead: Bool
    public var reachesTrackTail: Bool

    public init(range: Range<Int64>, reachesTrackHead: Bool, reachesTrackTail: Bool) {
        self.range = range
        self.reachesTrackHead = reachesTrackHead
        self.reachesTrackTail = reachesTrackTail
    }
}

extension MediaTrackModel {
    /// Codecs whose packet times are whole samples a coarser container timescale would round.
    public var audioSampleClock: Int? {
        switch codec {
        case "A_OPUS": return 48_000
        case "A_FLAC", "A_ALAC", "A_PCM/INT/LIT", "A_PCM/INT/BIG", "A_PCM/FLOAT/IEEE":
            return sampleRate.flatMap { Int(exactly: $0) }.flatMap { $0 > 0 ? $0 : nil }
        default: return nil
        }
    }
}
