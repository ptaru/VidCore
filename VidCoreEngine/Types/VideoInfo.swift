import Foundation
import MediaCore

/// Available immediately after initializing a ``MediaDecoder``.
public struct VideoInfo: Sendable {
    public let width: Int
    public let height: Int
    public let frameRate: Double
    public let duration: Double
    public let containerName: String
    public let codecName: String
    /// Whether decoding is hardware accelerated. VideoToolbox's software MPEG-2 decoder is false.
    public let isHardwareAccelerated: Bool
    /// HDR content (PQ or HLG transfer function).
    public let isHDR: Bool

    public let sampleAspectRatioNum: Int
    public let sampleAspectRatioDen: Int

    /// Specific decoder used (e.g. "hevc_videotoolbox").
    public let decoderName: String?
    public let decoderDescription: String?

    /// Whether extradata was manually synthesized from the bitstream.
    public let didSynthesizeExtradata: Bool
    /// Which demuxer opened the file, and why native Matroska demuxing was turned down.
    public let demuxer: DemuxerSummary?
    /// Nominal bitrates in bits per second from container headers, nil when not declared.
    public let nominalVideoBitRate: Int?
    public let nominalAudioBitRate: Int?
    public let nominalContainerBitRate: Int?

    // MARK: - Color Metadata

    /// Color primaries (FFmpeg AVCOL_PRI_*: 1=BT.709, 9=BT.2020).
    public let colorPrimaries: Int
    /// Transfer characteristics (FFmpeg AVCOL_TRC_*: 1=BT.709, 16=PQ, 18=HLG).
    public let colorTransfer: Int
    /// Color space/matrix (FFmpeg AVCOL_SPC_*: 1=BT.709, 9=BT.2020nc).
    public let colorSpace: Int
    /// Color range (FFmpeg AVCOL_RANGE_*: 1=limited, 2=full).
    public let colorRange: Int
    /// Chroma sample location (FFmpeg AVCHROMA_LOC_*: 0=unspecified, 1=left, 3=top left).
    public let chromaLocation: Int
    /// Bits per color component (8, 10, 12).
    public let bitsPerComponent: Int
    public let isDolbyVision: Bool
    /// Dolby Vision Profile ID (e.g. 5, 7, 8), nil if not Dolby Vision.
    public let doviProfile: Int?
    public let doviCompatibilityID: Int?
    /// Stream declares interlaced coding; only first pictures are probed, so a stream that switches later can read as progressive.
    public let isInterlaced: Bool

    // MARK: - HDR Static Metadata

    /// MaxCLL in nits, nil if not present in metadata.
    public let maxContentLightLevel: UInt?
    /// MaxFALL in nits, nil if not present.
    public let maxFrameAverageLightLevel: UInt?
    /// Mastering display maximum luminance in nits, nil if not present.
    public let masteringDisplayMaxLuminance: Float?
    /// Mastering display minimum luminance in nits, nil if not present.
    public let masteringDisplayMinLuminance: Float?

    // MARK: - Audio Info

    /// Audio codec name (e.g., "aac", "opus", "flac"), nil if no audio.
    public let audioCodecName: String?
    /// Audio sample rate in Hz, nil if no audio.
    public let audioSampleRate: Int?
    /// Number of audio channels, nil if no audio.
    public let audioChannels: Int?
    public let audioTracks: [AudioTrackInfo]

    // MARK: - Subtitle Info

    public let subtitleTracks: [SubtitleTrackInfo]

    /// Container transform from encoded to display coordinates.
    public let displayTransform: CGAffineTransform

    /// All video tracks in the container, excluding attached artwork.
    public let videoTracks: [VideoTrackInfo]

    // MARK: - Computed Properties

    public var transferFunctionName: String { ColorDescription.transferName(colorTransfer) }

    public var colorPrimariesName: String { ColorDescription.primariesName(colorPrimaries) }

    public var colorSpaceName: String { ColorDescription.matrixName(colorSpace) }

    public var colorRangeName: String { ColorDescription.rangeName(colorRange) }

    /// Content peak nits for HDR tone mapping: MaxCLL, else mastering display max luminance, else 1000 nits (HDR10).
    public var contentPeakNits: Float {
        if let maxCLL = maxContentLightLevel, maxCLL > 0 {
            return Float(maxCLL)
        }
        if let mdMax = masteringDisplayMaxLuminance, mdMax > 0 {
            return mdMax
        }
        return 1000.0
    }

    var sampleAspectRatio: Double {
        guard sampleAspectRatioNum > 0, sampleAspectRatioDen > 0 else { return 1 }
        return Double(sampleAspectRatioNum) / Double(sampleAspectRatioDen)
    }

    public var displayGeometry: VideoDisplayGeometry {
        displayGeometry(overrides: .init())
    }

    public func displayGeometry(overrides: VideoGeometryOverrides) -> VideoDisplayGeometry {
        VideoDisplayGeometry(
            sourceAspect: height > 0 ? Double(width) / Double(height) * sampleAspectRatio : 0,
            transform: displayTransform,
            overrides: overrides
        )
    }

    var subtitleStorageSize: CGSize {
        // Subtitles stay upright and are laid out in the displayed picture's bounds.
        let bounds = CGRect(x: 0, y: 0, width: width, height: height).applying(displayTransform)
        return bounds.size
    }

    var subtitlePixelAspectRatio: Double {
        let storage = subtitleStorageSize
        guard storage.width > 0, storage.height > 0 else { return 1 }
        return displayAspectRatio / (storage.width / storage.height)
    }

    /// The intended display aspect ratio, including the container transform.
    public var displayAspectRatio: Double { displayGeometry.aspectRatio }

    public init(
        width: Int, height: Int, frameRate: Double, duration: Double, containerName: String,
        codecName: String,
        isHardwareAccelerated: Bool, isHDR: Bool = false,
        colorPrimaries: Int = 0, colorTransfer: Int = 0, colorSpace: Int = 0,
        colorRange: Int = 0, chromaLocation: Int = 0, bitsPerComponent: Int = 8, isDolbyVision: Bool = false,
        doviProfile: Int? = nil, doviCompatibilityID: Int? = nil, isInterlaced: Bool = false,
        maxContentLightLevel: UInt? = nil, maxFrameAverageLightLevel: UInt? = nil,
        masteringDisplayMaxLuminance: Float? = nil, masteringDisplayMinLuminance: Float? = nil,
        audioCodecName: String? = nil, audioSampleRate: Int? = nil, audioChannels: Int? = nil,
        audioTracks: [AudioTrackInfo] = [],
        subtitleTracks: [SubtitleTrackInfo] = [],
        sampleAspectRatioNum: Int = 1,
        sampleAspectRatioDen: Int = 1,
        decoderName: String? = nil,
        decoderDescription: String? = nil,
        didSynthesizeExtradata: Bool = false,
        nominalVideoBitRate: Int? = nil,
        nominalAudioBitRate: Int? = nil,
        nominalContainerBitRate: Int? = nil,
        displayTransform: CGAffineTransform = .identity,
        videoTracks: [VideoTrackInfo] = [],
        demuxer: DemuxerSummary? = nil
    ) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.duration = duration
        self.containerName = containerName
        self.codecName = codecName
        self.isHardwareAccelerated = isHardwareAccelerated
        self.isHDR = isHDR
        self.colorPrimaries = colorPrimaries
        self.colorTransfer = colorTransfer
        self.colorSpace = colorSpace
        self.colorRange = colorRange
        self.chromaLocation = chromaLocation
        self.bitsPerComponent = bitsPerComponent
        self.isDolbyVision = isDolbyVision
        self.doviProfile = doviProfile
        self.doviCompatibilityID = doviCompatibilityID
        self.isInterlaced = isInterlaced
        self.maxContentLightLevel = maxContentLightLevel
        self.maxFrameAverageLightLevel = maxFrameAverageLightLevel
        self.masteringDisplayMaxLuminance = masteringDisplayMaxLuminance
        self.masteringDisplayMinLuminance = masteringDisplayMinLuminance
        self.audioCodecName = audioCodecName
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.sampleAspectRatioNum = sampleAspectRatioNum
        self.sampleAspectRatioDen = sampleAspectRatioDen
        self.decoderName = decoderName
        self.decoderDescription = decoderDescription
        self.didSynthesizeExtradata = didSynthesizeExtradata
        self.nominalVideoBitRate = nominalVideoBitRate
        self.nominalAudioBitRate = nominalAudioBitRate
        self.nominalContainerBitRate = nominalContainerBitRate
        self.displayTransform = displayTransform
        self.videoTracks = videoTracks
        self.demuxer = demuxer
    }
}
