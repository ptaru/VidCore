import Foundation

public enum ExportContainer: String, CaseIterable, Codable, Sendable {
    case mp4, mov, mkv, gif

    public var label: String {
        switch self {
        case .mp4: "MPEG-4"
        case .mov: "QuickTime Movie"
        case .mkv: "Matroska"
        case .gif: "Animated GIF"
        }
    }

    public var fileExtension: String { rawValue }

    /// The FFmpeg muxer that writes it; nil for GIF, which VidCore writes itself.
    var muxerName: String? {
        switch self {
        case .mp4: "mp4"
        case .mov: "mov"
        case .mkv: "matroska"
        case .gif: nil
        }
    }
}

public enum ExportVideoCodec: String, CaseIterable, Codable, Sendable {
    /// The source's compressed video unchanged, cut at keyframes.
    case copy
    case hevc
    case h264
    case proRes422HQ

    public var label: String {
        switch self {
        case .copy: "Copy (No Re-encode)"
        case .hevc: "HEVC"
        case .h264: "H.264"
        case .proRes422HQ: "ProRes 422 HQ"
        }
    }

    var encodes: Bool { self != .copy }
}

/// Requested colour encoding; `ExportColor` is what it resolves to for a source.
public enum ExportDynamicRange: String, CaseIterable, Codable, Sendable {
    /// Dolby Vision 8.1 where codec/container allow, HDR10 or HLG for HDR sources, SDR otherwise.
    case automatic
    case dolbyVision
    case hdr10
    case sdr

    public var label: String {
        switch self {
        case .automatic: "Same as Source"
        case .dolbyVision: "Dolby Vision 8.1"
        case .hdr10: "HDR10"
        case .sdr: "SDR (Tone Mapped)"
        }
    }
}

public enum ExportColor: Equatable, Sendable {
    /// BT.709 transfer. Tone mapped from HDR into BT.709 primaries; an SDR source keeps its own.
    case sdr
    /// BT.2020 PQ.
    case pq
    /// BT.2020 HLG, from an HLG source.
    case hlg
    /// BT.2020 PQ with a Profile 8.1 RPU on every picture.
    case dolbyVision

    public var isHDR: Bool { self != .sdr }
}

    /// The picture keeps its displayed aspect ratio.
public enum ExportSize: Hashable, Codable, Sendable {
    /// The displayed picture at its decoded height.
    case source
    /// The source size times a factor, such as 2 for a neural 2x upscale.
    case scale(Double)
    case height(Int)
    case width(Int)
}

public enum ExportTrackSelection: Hashable, Codable, Sendable {
    case none
    case all
    /// Source stream indices.
    case streams([Int])
}

public struct ExportGIFOptions: Equatable, Codable, Sendable {
    /// Pictures per second. GIF delays are hundredths of a second, so rates dividing 100 play most evenly.
    public var frameRate: Double = 15
    public var loops = true
    /// Blue-noise dithering against the palette; off maps each pixel to its nearest colour.
    public var dithers = true

    public init() {}
}

/// A text subtitle track made for an export: from speech, or by recognising a bitmap track's text.
public struct ExportTextSubtitle: Equatable, Hashable, Sendable {
    public enum Source: Equatable, Hashable, Sendable {
        /// Transcribed from this audio stream's speech (macOS 26 / iOS 26 and later).
        case speech(audioStreamIndex: Int)
        /// Recognised from this bitmap (PGS, VobSub, DVB) subtitle stream.
        case recognised(subtitleStreamIndex: Int)
    }

    public var source: Source

    public init(_ source: Source) { self.source = source }
}

public struct ExportSettings: Equatable, Sendable {
    public var container = ExportContainer.mp4
    public var videoCodec = ExportVideoCodec.hevc
    public var dynamicRange = ExportDynamicRange.automatic
    public var size = ExportSize.source
    /// VideoToolbox quality, 0 (smallest) to 1 (best).
    public var quality = 0.75
    /// Source elapsed time to export; nil for the whole file.
    public var range: ClosedRange<Double>?
    public var audio = ExportTrackSelection.all
    public var subtitles = ExportTrackSelection.none
    /// Text subtitle tracks made for the export and stored as text (tx3g, or SubRip in Matroska).
    /// Earlier work is reused from the playback caches; only the exported range is transcribed.
    public var textSubtitles: [ExportTextSubtitle] = []
    /// How speech is transcribed for `.speech` tracks; schedule and range are the export's own.
    public var speech = SpeechSubtitleOptions(schedule: .wholeFile, jobs: SpeechSubtitleOptions.automaticJobs)
    public var picture = VideoPictureAdjustments()
    public var geometry = VideoGeometryOverrides()
    public var gif = ExportGIFOptions()
    /// The source video stream to export, as previewed; nil for the file's default.
    public var videoStreamIndex: Int?
    public var hardware = HardwareCodecs.export

    public init() {}
}

public struct ExportSource: Equatable, Sendable {
    public struct Track: Equatable, Sendable {
        public let streamIndex: Int
        public let codecName: String
        /// Picture-based subtitles (PGS, VobSub, DVB), whose text can only be recognised.
        public let isBitmapSubtitle: Bool

        public init(streamIndex: Int, codecName: String, isBitmapSubtitle: Bool = false) {
            self.streamIndex = streamIndex
            self.codecName = codecName
            self.isBitmapSubtitle = isBitmapSubtitle
        }
    }

    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var duration: Double
    /// AVCOL_* codes.
    public var colorPrimaries: Int
    public var colorTransfer: Int
    public var colorSpace: Int
    public var bitDepth: Int
    public var doviProfile: Int?
    /// The Dolby Vision base layer's compatibility ID, when `doviProfile` is set.
    public var doviCompatibilityID: Int?
    /// Whether pictures carry HDR10+ metadata: nil when unknown (only decoded pictures say);
    /// exports check every picture as they go.
    public var hasHDR10Plus: Bool?
    /// The stream declares interlaced coding; see `VideoInfo.isInterlaced`.
    public var isInterlaced = false
    /// AVCHROMA_LOC_* code (0 = unspecified, 1 = left, 3 = top left).
    public var chromaLocation = 0
    public var videoStreamIndex: Int
    public var videoCodecName: String
    public var audio: [Track] = []
    public var subtitles: [Track] = []
    public var masteringDisplayMaxLuminance: Double = 0
    public var masteringDisplayMinLuminance: Double = 0
    public var maxContentLightLevel: Int = 0
    public var maxFrameAverageLightLevel: Int = 0

    public init(
        width: Int,
        height: Int,
        frameRate: Double,
        duration: Double,
        colorPrimaries: Int,
        colorTransfer: Int,
        colorSpace: Int,
        bitDepth: Int = 8,
        doviProfile: Int? = nil,
        doviCompatibilityID: Int? = nil,
        hasHDR10Plus: Bool? = nil,
        videoStreamIndex: Int,
        videoCodecName: String,
        audio: [Track] = [],
        subtitles: [Track] = [],
        masteringDisplayMaxLuminance: Double = 0,
        masteringDisplayMinLuminance: Double = 0,
        maxContentLightLevel: Int = 0,
        maxFrameAverageLightLevel: Int = 0
    ) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.duration = duration
        self.colorPrimaries = colorPrimaries
        self.colorTransfer = colorTransfer
        self.colorSpace = colorSpace
        self.bitDepth = bitDepth
        self.doviProfile = doviProfile
        self.doviCompatibilityID = doviCompatibilityID
        self.hasHDR10Plus = hasHDR10Plus
        self.videoStreamIndex = videoStreamIndex
        self.videoCodecName = videoCodecName
        self.audio = audio
        self.subtitles = subtitles
        self.masteringDisplayMaxLuminance = masteringDisplayMaxLuminance
        self.masteringDisplayMinLuminance = masteringDisplayMinLuminance
        self.maxContentLightLevel = maxContentLightLevel
        self.maxFrameAverageLightLevel = maxFrameAverageLightLevel
    }

    public var isPQ: Bool { colorTransfer == 16 || doviProfile == 5 }
    public var isHLG: Bool { colorTransfer == 18 }
    public var isHDR: Bool { isPQ || isHLG || doviProfile != nil }
    public var isDolbyVision: Bool { doviProfile != nil }

    /// Profiles convertible to 8.1: 5 (reshaped IPT to PQ with its RPU), 7 (MEL base layer or
    /// FEL composed in), 8.1 (HDR10 base). 8.2/8.4 have SDR/HLG bases whose RPUs don't describe PQ.
    public var hasConvertibleDolbyVision: Bool {
        switch doviProfile {
        case 5?, 7?: true
        case 8?: doviCompatibilityID == 1
        default: false
        }
    }

    /// Whether every picture can get a Profile 8.1 RPU, from source Dolby Vision or HDR10+
    /// synthesis (plain HDR10/HLG have none). Unknown HDR10+ is allowed; export fails at the
    /// first picture lacking it.
    public var canExportDolbyVision: Bool {
        if isDolbyVision { return hasConvertibleDolbyVision }
        return colorTransfer == 16 && hasHDR10Plus != false
    }
}

enum ExportProblem: Equatable, Sendable {
    case emptyRange
    case gifNeedsEncoding
    case copyCannotProcess
    case codecNotInContainer(ExportVideoCodec, ExportContainer)
    case dolbyVisionNeedsHEVC
    case dolbyVisionNeedsMP4OrMatroska
    case dolbyVisionNeedsDolbyVisionOrHDR10PlusSource
    case dolbyVisionCannotCrop
    case dolbyVisionCannotApplyLUT
    case hdrNeedsHDRSource
    case h264IsSDROnly
    case trackNotInContainer(codecName: String, ExportContainer)
    case gifHasNoSubtitles
    case speechNeedsNewerSystem
    case noSuchAudioForSpeech(Int)
    case noBitmapSubtitleToRecognise(Int)

    var message: String {
        switch self {
        case .emptyRange: "The selected range is empty."
        case .gifNeedsEncoding: "GIF exports always re-encode the video."
        case .copyCannotProcess:
            "Copying the video can't resize, crop, process or change its colour. Choose a codec to re-encode."
        case .codecNotInContainer(let codec, let container): "\(container.label) files can't hold \(codec.label) video."
        case .dolbyVisionNeedsHEVC: "Dolby Vision 8.1 needs HEVC video."
        case .dolbyVisionNeedsMP4OrMatroska: "Dolby Vision 8.1 needs an MPEG-4 or Matroska file."
        case .dolbyVisionNeedsDolbyVisionOrHDR10PlusSource:
            "Dolby Vision 8.1 needs a Dolby Vision Profile 5, 7 or 8.1 source, or HDR10+."
        case .dolbyVisionCannotCrop: "Dolby Vision exports can rotate but not crop or zoom."
        case .dolbyVisionCannotApplyLUT:
            "Dolby Vision exports can't apply an HDR LUT: the source's metadata wouldn't describe the result. Choose HDR10."
        case .hdrNeedsHDRSource: "HDR exports need an HDR source."
        case .h264IsSDROnly: "H.264 exports are SDR. Choose HEVC or ProRes to keep HDR."
        case .gifHasNoSubtitles: "GIF files can't hold subtitles. Leave generated and recognised subtitles out."
        case .speechNeedsNewerSystem: "Generating subtitles from speech needs macOS 26 or iOS 26 or later."
        case .noSuchAudioForSpeech(let index): "There's no audio track \(index) to generate subtitles from."
        case .noBitmapSubtitleToRecognise(let index):
            "Track \(index) isn't a bitmap subtitle track, so there's no text to recognise."
        case .trackNotInContainer(let codec, let container):
            container == .mkv
                ? "Matroska files can't hold \(codec.uppercased()) tracks. Leave the track out."
                : "\(container.label) files can't hold \(codec.uppercased()) tracks. Leave the track out or choose Matroska."
        }
    }
}

extension ExportSettings {
    public func color(for source: ExportSource) -> ExportColor {
        if container == .gif { return .sdr }
        switch dynamicRange {
        case .sdr: return .sdr
        case .hdr10: return .pq
        case .dolbyVision: return .dolbyVision
        case .automatic:
            guard source.isHDR, videoCodec != .h264 else { return .sdr }
            if source.isDolbyVision, source.canExportDolbyVision, videoCodec == .hevc,
               container == .mp4 || container == .mkv {
                return .dolbyVision
            }
            return source.isHLG && !source.isDolbyVision ? .hlg : .pq
        }
    }

    /// Whether a Dolby Vision export at the source's oriented size can hand reconstructed
    /// Y'CbCr straight to the encoder, skipping the R'G'B' draw's clipping of saturated
    /// highlights. Only orientation, picture controls and `nativeCompatible` PQ filters qualify.
    func rendersDolbyVisionNatively(plan: ExportVideoPlan, orientedSize: SIMD2<Int>) -> Bool {
        guard plan.color == .dolbyVision, SIMD2(plan.width, plan.height) == orientedSize else { return false }
        return Self.nativeDolbyVisionHonours(picture)
    }

    static func nativeDolbyVisionHonours(_ picture: VideoPictureAdjustments) -> Bool {
        picture.deinterlace.mode != .forced
            && picture.processing.chromaUpscaler == .bilinear
            && picture.processing.denoise == .off
            && picture.processing.userShaders.isEmpty
            && picture.processing.neuralModel == nil
            && picture.processing.hdrLUT == nil
            && picture.watermarkMatte == nil
    }

    /// Whether settings change pictures beyond rotation/flips (written as the display matrix), so stream copy is impossible.
    var processesPicturesIgnoringOrientation: Bool {
        size != .source || dynamicRange != .automatic || geometry != geometry.orientation
            || picture.shaderValues != VideoPictureAdjustments.neutralShaderValues
            || picture.processing != VideoProcessingSettings()
            || picture.watermarkMatte != nil
            || picture.deinterlace.mode == .forced
    }

    static var canTranscribeSpeech: Bool {
        if #available(macOS 26, iOS 26, *) { return true }
        return false
    }

    static func selected(_ selection: ExportTrackSelection, from tracks: [ExportSource.Track]) -> [ExportSource.Track] {
        switch selection {
        case .none: []
        case .all: tracks
        case .streams(let indices): tracks.filter { indices.contains($0.streamIndex) }
        }
    }

    /// Everything stopping these settings exporting `source`, in display order; `containerHolds` checks FFmpeg codec names.
    func problems(
        for source: ExportSource, containerHolds: (ExportContainer, String) -> Bool
    ) -> [ExportProblem] {
        var problems: [ExportProblem] = []
        if let range, range.upperBound - range.lowerBound <= 0 { problems.append(.emptyRange) }

        if container == .gif {
            if videoCodec == .copy { problems.append(.gifNeedsEncoding) }
            if !textSubtitles.isEmpty { problems.append(.gifHasNoSubtitles) }
            return problems
        }
        for text in textSubtitles {
            switch text.source {
            case .speech(let index):
                if !Self.canTranscribeSpeech { problems.append(.speechNeedsNewerSystem) }
                if !source.audio.contains(where: { $0.streamIndex == index }) {
                    problems.append(.noSuchAudioForSpeech(index))
                }
            case .recognised(let index):
                if !source.subtitles.contains(where: { $0.streamIndex == index && $0.isBitmapSubtitle }) {
                    problems.append(.noBitmapSubtitleToRecognise(index))
                }
            }
        }

        switch (videoCodec, container) {
        case (.proRes422HQ, .mp4): problems.append(.codecNotInContainer(videoCodec, container))
        case (.copy, _):
            if processesPicturesIgnoringOrientation { problems.append(.copyCannotProcess) }
            if !containerHolds(container, source.videoCodecName) {
                problems.append(.trackNotInContainer(codecName: source.videoCodecName, container))
            }
        default: break
        }

        if videoCodec.encodes {
            let color = color(for: source)
            if color == .dolbyVision {
                if videoCodec != .hevc { problems.append(.dolbyVisionNeedsHEVC) }
                if container != .mp4 && container != .mkv { problems.append(.dolbyVisionNeedsMP4OrMatroska) }
                // HDR10+ sources carry an RPU synthesised per frame; plain HDR10 has none.
                if !source.canExportDolbyVision { problems.append(.dolbyVisionNeedsDolbyVisionOrHDR10PlusSource) }
                if picture.processing.hdrLUT != nil { problems.append(.dolbyVisionCannotApplyLUT) }
                if geometry.crop.value != nil || geometry.zoom != 1 || geometry.aspectRatio.value != nil {
                    problems.append(.dolbyVisionCannotCrop)
                }
            } else if color.isHDR {
                if !source.isHDR { problems.append(.hdrNeedsHDRSource) }
                if videoCodec == .h264 { problems.append(.h264IsSDROnly) }
            }
        }

        let tracks = Self.selected(audio, from: source.audio) + Self.selected(subtitles, from: source.subtitles)
        for track in tracks where !containerHolds(container, track.codecName) {
            problems.append(.trackNotInContainer(codecName: track.codecName, container))
        }
        return problems
    }
}
