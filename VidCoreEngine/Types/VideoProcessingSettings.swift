import Foundation

/// How subsampled chroma is brought up to luma resolution.
public enum VideoChromaUpscaler: String, CaseIterable, Codable, Sendable {
    /// Hardware bilinear in the draw: no extra pass.
    case bilinear
    /// Catmull-Rom over 4×4 chroma samples.
    case bicubic
    /// Lanczos3 over 6×6 chroma samples, with anti-ringing.
    case lanczos
    /// Joint bilateral over 4×4 chroma samples, weighted by luma similarity so chroma edges follow luma edges.
    case guided

    public var label: String {
        switch self {
        case .bilinear: "Bilinear"
        case .bicubic: "Bicubic"
        case .lanczos: "Lanczos"
        case .guided: "Luma-Guided"
        }
    }
}

public enum BlackBarMode: String, CaseIterable, Codable, Sendable {
    case off
    /// Paints the bars black, hiding noise or stray picture in them.
    case mask
    case crop

    public var label: String {
        switch self {
        case .off: "Off"
        case .mask: "Mask"
        case .crop: "Crop"
        }
    }
}

public enum BlackBarSource: String, CaseIterable, Codable, Sendable {
    /// Measured on the picture.
    case autoDetect
    /// Dolby Vision Level 5 active area when present (what display management leaves out of analysis), measured otherwise.
    case metadata

    public var label: String {
        switch self {
        case .autoDetect: "Auto-Detect"
        case .metadata: "Metadata"
        }
    }
}

public enum VideoScaler: String, CaseIterable, Codable, Sendable {
    /// Hardware bilinear in the draw (a 4-tap box when downscaling): no extra pass.
    case bilinear
    case catmullRom
    case spline36
    case lanczos3
    /// 2D radial EWA Lanczos (Jinc): cleaner diagonals and less aliasing than separable filters.
    case jinc
    /// Apple's MetalFX spatial upscaler. Upscaling only; downscaling uses Catmull-Rom.
    case metalFX

    public var label: String {
        switch self {
        case .bilinear: "Bilinear"
        case .catmullRom: "Bicubic (Catmull-Rom)"
        case .spline36: "Spline36"
        case .lanczos3: "Lanczos3"
        case .jinc: "Jinc (EWA Lanczos)"
        case .metalFX: "MetalFX"
        }
    }

    public static let upscalers: [VideoScaler] = allCases
    public static let downscalers: [VideoScaler] = [.bilinear, .catmullRom, .spline36, .lanczos3]

    /// Whether the filter has negative lobes that can ring.
    var rings: Bool { self != .bilinear }

    /// Filter radius in source samples at 1:1; MetalFX falls back to Catmull-Rom where it cannot be used.
    var radius: Double {
        switch self {
        case .bilinear: 1
        case .catmullRom, .metalFX: 2
        case .spline36, .lanczos3, .jinc: 3
        }
    }

    /// Filter weight at distance `x` (in source samples at 1:1).
    func weight(_ x: Double) -> Double {
        let x = abs(x)
        switch self {
        case .bilinear:
            return max(0, 1 - x)
        case .catmullRom, .metalFX:
            if x < 1 { return 1.5 * x * x * x - 2.5 * x * x + 1 }
            if x < 2 { return -0.5 * x * x * x + 2.5 * x * x - 4 * x + 2 }
            return 0
        case .spline36:
            if x < 1 { return ((13.0 / 11 * x - 453.0 / 209) * x - 3.0 / 209) * x + 1 }
            if x < 2 {
                let t = x - 1
                return ((-6.0 / 11 * t + 270.0 / 209) * t - 156.0 / 209) * t
            }
            if x < 3 {
                let t = x - 2
                return ((1.0 / 11 * t - 45.0 / 209) * t + 26.0 / 209) * t
            }
            return 0
        case .lanczos3, .jinc:
            guard x < 3 else { return 0 }
            guard x > 1e-8 else { return 1 }
            let px = Double.pi * x
            return 3 * sin(px) * sin(px / 3) / (px * px)
        }
    }
}

public enum VideoFilterStrength: String, CaseIterable, Codable, Sendable {
    case off, low, medium, high

    public var label: String {
        switch self {
        case .off: "Off"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    /// Deband iterations, threshold and grain (normalized code values), radius (luma pixels).
    var debandParameters: (iterations: UInt32, threshold: Float, radius: Float, grain: Float) {
        switch self {
        case .off: (0, 0, 0, 0)
        case .low: (1, 0.0020, 16, 0.0025)
        case .medium: (2, 0.0030, 16, 0.0040)
        case .high: (4, 0.0045, 20, 0.0050)
        }
    }

    /// Contrast-adaptive sharpening amount (0 to 1).
    var sharpenAmount: Float {
        switch self {
        case .off: 0
        case .low: 0.3
        case .medium: 0.55
        case .high: 0.8
        }
    }

    /// Deblocking edge threshold and the most a boundary sample moves (normalized code values).
    var deblockParameters: (threshold: Float, limit: Float) {
        switch self {
        case .off: (0, 0)
        case .low: (0.025, 0.010)
        case .medium: (0.040, 0.018)
        case .high: (0.060, 0.028)
        }
    }

    /// VideoToolbox temporal noise filter strength (0 to 1).
    var denoiseStrength: Float {
        switch self {
        case .off: 0
        case .low: 0.25
        case .medium: 0.5
        case .high: 0.85
        }
    }
}

/// Debanding strength (run on the decoded planes).
public typealias VideoDebandStrength = VideoFilterStrength

/// Dithering of the final draw to the drawable's bit depth.
public enum VideoDitherMode: String, CaseIterable, Codable, Sendable {
    case off
    /// A static ordered pattern.
    case ordered
    /// Noise that changes every frame, averaging out over time.
    case noise
    /// Tileable 64×64 blue noise shifted each frame; visually cleaner than Bayer or IGN.
    case blueNoise
    /// Serpentine Sierra Lite error diffusion on the final quantized output.
    case errorDiffusion

    public var label: String {
        switch self {
        case .off: "Off"
        case .ordered: "Ordered"
        case .noise: "Temporal Noise"
        case .blueNoise: "Blue Noise"
        case .errorDiffusion: "Error Diffusion"
        }
    }
}

/// Sharpening algorithm applied at the drawn size.
public enum VideoSharpenMode: String, CaseIterable, Codable, Sendable {
    /// AMD FidelityFX Contrast-Adaptive Sharpening.
    case cas
    /// Edge-aware luma-guided sharpening with overshoot/undershoot clamping.
    case adaptive

    public var label: String {
        switch self {
        case .cas: "Contrast-Adaptive (CAS)"
        case .adaptive: "AdaptiveSharpen"
        }
    }
}

public enum VideoHDRToneMapping: String, CaseIterable, Codable, Sendable {
    /// Native PQ/HLG output with HDR metadata; macOS maps it to the display.
    case system
    /// VidCore BT.2390 tone mapping into current EDR headroom, drawn as extended linear Display P3.
    case vidcore

    public var label: String {
        switch self {
        #if os(iOS)
        case .system: "iOS"
        #else
        case .system: "macOS"
        #endif
        case .vidcore: "VidCore (BT.2390)"
        }
    }
}

public struct VideoProcessingSettings: Equatable, Codable, Sendable {
    public var chromaUpscaler = VideoChromaUpscaler.bilinear
    public var upscaler = VideoScaler.bilinear
    public var downscaler = VideoScaler.bilinear
    /// Downscales in linear light, which keeps highlights and fine contrast from darkening.
    public var linearLightDownscaling = true
    /// Clamps upscaling filters with negative lobes to their nearest samples to stop halos.
    public var antiRinging = true
    /// VideoToolbox ML super resolution for SD/HD sources, queued only when drawn at least 1.5× larger.
    public var superResolution = false
    /// Sharpening strength at the drawn size.
    public var sharpen = VideoFilterStrength.off
    public var sharpenMode = VideoSharpenMode.cas

    public var deband = VideoFilterStrength.off
    /// Boosts debanding during smooth fade-in and fade-out transitions.
    public var debandFadeBoost = true
    /// Smooths 8×8 block edges in the luma of heavily compressed sources.
    public var deblock = VideoFilterStrength.off
    /// VideoToolbox's temporal noise filter, before frames are queued.
    public var denoise = VideoFilterStrength.off

    public var dither = VideoDitherMode.ordered
    /// Measures each HDR frame's brightness and tone maps to it rather than to the stream's peak.
    public var dynamicPeakDetection = false
    public var toneMapping = VideoHDRToneMapping.system
    /// Desaturates colors outside the display's gamut toward their luminance instead of clipping them.
    public var gamutCompression = true
    /// Manual target peak in nits for VidCore BT.2390 tone mapping (0 = automatic display headroom).
    public var hdrTargetPeakNits: Double = 0
    /// Restores midtone/highlight contrast punch when compressing high-nit HDR (0 to 1).
    public var hdrContrastRecovery: Double = 0
    /// Rolls off saturation smoothly near peak luminance to avoid clipped neon highlights (0 to 1).
    public var hdrHighlightDesaturation: Double = 0.25
    /// 3D LUT file names in the LUTs folder, applied to the SDR or HDR (PQ) signal.
    public var sdrLUT: String?
    public var hdrLUT: String?

    /// Blends the two frames around each refresh where the frame rate does not divide it.
    public var smoothMotion = false
    /// Interpolates frames up to the display's refresh rate with VideoToolbox.
    public var frameInterpolation = false
    public var blackBars = BlackBarMode.off
    public var blackBarSource = BlackBarSource.metadata
    public var cropBlackBars: Bool { blackBars == .crop }
    public var maskBlackBars: Bool { blackBars == .mask }
    /// Switches external displays to an integer multiple of the video frame rate during playback, restoring the mode on pause or exit.
    public var matchDisplayRefreshRate = false

    /// Lowers scaler and filter quality while the GPU cannot keep up with the display.
    public var adaptiveQuality = true
    /// File names of enabled user shaders, in the order they run.
    public var userShaders: [String] = []
    /// Optional CoreML neural luma 2x upscaler model name (e.g. `"ArtCNN/ArtCNN_C4F32.mlmodelc"`).
    public var neuralModel: String?

    public init() {}

    /// Whether any PQ-domain stage can run before system Dolby Vision presentation (`AVSampleBufferDisplayLayer`).
    public var hasNativeCompatibleProcessing: Bool {
        deblock != .off || deband != .off || sharpen != .off || !userShaders.isEmpty
    }

    /// Copy restricted to PQ-domain stages that run ahead of system Dolby Vision presentation.
    var nativeCompatible: VideoProcessingSettings {
        var copy = VideoProcessingSettings()
        copy.deblock = deblock
        copy.deband = deband
        copy.debandFadeBoost = debandFadeBoost
        copy.sharpen = sharpen
        copy.sharpenMode = sharpenMode
        copy.userShaders = userShaders
        copy.adaptiveQuality = adaptiveQuality
        return copy
    }

    private enum LegacyKeys: String, CodingKey { case cropBlackBars }

    public init(from decoder: Decoder) throws {
        // Missing keys keep their defaults, so stored profiles survive new options.
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func decode<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        let defaults = VideoProcessingSettings()
        chromaUpscaler = decode(.chromaUpscaler, defaults.chromaUpscaler)
        upscaler = decode(.upscaler, defaults.upscaler)
        downscaler = decode(.downscaler, defaults.downscaler)
        linearLightDownscaling = decode(.linearLightDownscaling, defaults.linearLightDownscaling)
        antiRinging = decode(.antiRinging, defaults.antiRinging)
        superResolution = decode(.superResolution, defaults.superResolution)
        sharpen = decode(.sharpen, defaults.sharpen)
        sharpenMode = decode(.sharpenMode, defaults.sharpenMode)
        deband = decode(.deband, defaults.deband)
        debandFadeBoost = decode(.debandFadeBoost, defaults.debandFadeBoost)
        deblock = decode(.deblock, defaults.deblock)
        denoise = decode(.denoise, defaults.denoise)
        dither = decode(.dither, defaults.dither)
        dynamicPeakDetection = decode(.dynamicPeakDetection, defaults.dynamicPeakDetection)
        toneMapping = decode(.toneMapping, defaults.toneMapping)
        gamutCompression = decode(.gamutCompression, defaults.gamutCompression)
        hdrTargetPeakNits = decode(.hdrTargetPeakNits, defaults.hdrTargetPeakNits)
        hdrContrastRecovery = decode(.hdrContrastRecovery, defaults.hdrContrastRecovery)
        hdrHighlightDesaturation = decode(.hdrHighlightDesaturation, defaults.hdrHighlightDesaturation)
        sdrLUT = decode(.sdrLUT, defaults.sdrLUT)
        hdrLUT = decode(.hdrLUT, defaults.hdrLUT)
        smoothMotion = decode(.smoothMotion, defaults.smoothMotion)
        frameInterpolation = decode(.frameInterpolation, defaults.frameInterpolation)
        // Profiles from before the mode stored a crop flag.
        let legacyCrop = (try? decoder.container(keyedBy: LegacyKeys.self)
            .decodeIfPresent(Bool.self, forKey: .cropBlackBars)) ?? false
        blackBars = decode(.blackBars, legacyCrop ? .crop : defaults.blackBars)
        blackBarSource = decode(.blackBarSource, defaults.blackBarSource)
        matchDisplayRefreshRate = decode(.matchDisplayRefreshRate, defaults.matchDisplayRefreshRate)
        adaptiveQuality = decode(.adaptiveQuality, defaults.adaptiveQuality)
        userShaders = decode(.userShaders, defaults.userShaders)
        neuralModel = decode(.neuralModel, defaults.neuralModel).map(Self.migratedNeuralModel)
    }

    /// Bundled ArtCNN models moved from the top of the bundle into `Models/ArtCNN/`.
    private static func migratedNeuralModel(_ name: String) -> String {
        ["ArtCNN_C4F16.mlmodelc", "ArtCNN_C4F32.mlmodelc"].contains(name) ? "ArtCNN/" + name : name
    }

    /// Settings with built-in quality lowered by `level` steps (1: cheaper filters, 2: off).
    func reduced(by level: Int) -> VideoProcessingSettings {
        guard level > 0 else { return self }
        var settings = self
        if level >= 2 {
            settings.chromaUpscaler = .bilinear
            settings.upscaler = upscaler == .metalFX ? .metalFX : .bilinear
            settings.downscaler = .bilinear
            settings.deband = .off
            settings.deblock = .off
            settings.sharpen = .off
        } else {
            if chromaUpscaler == .lanczos || chromaUpscaler == .guided { settings.chromaUpscaler = .bicubic }
            if upscaler == .spline36 || upscaler == .lanczos3 || upscaler == .jinc { settings.upscaler = .catmullRom }
            if downscaler == .spline36 || downscaler == .lanczos3 { settings.downscaler = .catmullRom }
            if deband == .high || deband == .medium { settings.deband = .low }
        }
        return settings
    }

    var needsConversion: Bool {
        chromaUpscaler != .bilinear || deband != .off || deblock != .off
    }
}

// MARK: - Profiles

/// Rule-based processing settings (madVR-style): the first enabled match wins, otherwise defaults apply;
/// disabled profiles act as manual presets.
public struct VideoProcessingProfile: Identifiable, Equatable, Codable, Sendable {
    public enum DynamicRange: String, CaseIterable, Codable, Sendable {
        case any, sdr, hdr, pq, hlg, dolbyVision

        public var label: String {
            switch self {
            case .any: "Any"
            case .sdr: "SDR"
            case .hdr: "HDR (Any)"
            case .pq: "HDR10 / PQ"
            case .hlg: "HLG"
            case .dolbyVision: "Dolby Vision"
            }
        }
    }

    public enum BitDepth: String, CaseIterable, Codable, Sendable {
        case any, eightBit, tenBitOrHigher

        public var label: String {
            switch self {
            case .any: "Any"
            case .eightBit: "8-bit"
            case .tenBitOrHigher: "10-bit or higher"
            }
        }
    }

    public struct MatchContext: Sendable {
        public var width: Int
        public var height: Int
        public var frameRate: Double
        public var isHDR: Bool
        public var isDolbyVision: Bool
        public var colorTransfer: Int
        public var bitsPerComponent: Int
        public var codecName: String
        public var filePath: String?

        public init(
            width: Int,
            height: Int,
            frameRate: Double,
            isHDR: Bool,
            isDolbyVision: Bool = false,
            colorTransfer: Int = 0,
            bitsPerComponent: Int = 0,
            codecName: String = "",
            filePath: String? = nil
        ) {
            self.width = width
            self.height = height
            self.frameRate = frameRate
            self.isHDR = isHDR
            self.isDolbyVision = isDolbyVision
            self.colorTransfer = colorTransfer
            self.bitsPerComponent = bitsPerComponent
            self.codecName = codecName
            self.filePath = filePath
        }

        public init(info: VideoInfo, url: URL? = nil) {
            self.init(
                width: info.width,
                height: info.height,
                frameRate: info.frameRate,
                isHDR: info.isHDR,
                isDolbyVision: info.isDolbyVision,
                colorTransfer: info.colorTransfer,
                bitsPerComponent: info.bitsPerComponent,
                codecName: info.codecName,
                filePath: url?.path
            )
        }
    }

    public var id = UUID()
    public var name: String
    public var isEnabled = true
    /// Inclusive bounds on the coded width in pixels; 0 leaves a bound open.
    public var minimumWidth = 0
    public var maximumWidth = 0
    /// Inclusive bounds on the coded height in pixels; 0 leaves a bound open.
    public var minimumHeight = 0
    public var maximumHeight = 0
    /// Inclusive bounds on the frame rate; 0 leaves a bound open.
    public var minimumFrameRate = 0.0
    public var maximumFrameRate = 0.0
    public var dynamicRange = DynamicRange.any
    public var bitDepth = BitDepth.any
    /// Comma-separated codec substrings (case-insensitive), e.g. "hevc, av1".
    public var codecs = ""
    /// Comma-separated filename or path substrings (case-insensitive), e.g. "Anime, DVD".
    public var pathKeywords = ""
    public var settings = VideoProcessingSettings()

    public init(name: String, settings: VideoProcessingSettings = VideoProcessingSettings()) {
        self.name = name
        self.settings = settings
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, isEnabled
        case minimumWidth, maximumWidth
        case minimumHeight, maximumHeight
        case minimumFrameRate, maximumFrameRate
        case dynamicRange, bitDepth, codecs, pathKeywords
        case settings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decode(String.self, forKey: .name)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        minimumWidth = try container.decodeIfPresent(Int.self, forKey: .minimumWidth) ?? 0
        maximumWidth = try container.decodeIfPresent(Int.self, forKey: .maximumWidth) ?? 0
        minimumHeight = try container.decodeIfPresent(Int.self, forKey: .minimumHeight) ?? 0
        maximumHeight = try container.decodeIfPresent(Int.self, forKey: .maximumHeight) ?? 0
        minimumFrameRate = try container.decodeIfPresent(Double.self, forKey: .minimumFrameRate) ?? 0
        maximumFrameRate = try container.decodeIfPresent(Double.self, forKey: .maximumFrameRate) ?? 0
        dynamicRange = try container.decodeIfPresent(DynamicRange.self, forKey: .dynamicRange) ?? .any
        bitDepth = try container.decodeIfPresent(BitDepth.self, forKey: .bitDepth) ?? .any
        codecs = try container.decodeIfPresent(String.self, forKey: .codecs) ?? ""
        pathKeywords = try container.decodeIfPresent(String.self, forKey: .pathKeywords) ?? ""
        settings = try container.decodeIfPresent(VideoProcessingSettings.self, forKey: .settings) ?? VideoProcessingSettings()
    }

    public func matches(height: Int, frameRate: Double, isHDR: Bool) -> Bool {
        matches(MatchContext(
            width: 0,
            height: height,
            frameRate: frameRate,
            isHDR: isHDR,
            isDolbyVision: false,
            colorTransfer: isHDR ? 16 : 1,
            bitsPerComponent: 0,
            codecName: "",
            filePath: nil
        ))
    }

    public func matches(_ context: MatchContext) -> Bool {
        guard isEnabled else { return false }
        if minimumWidth > 0, context.width < minimumWidth { return false }
        if maximumWidth > 0, context.width > maximumWidth { return false }
        if minimumHeight > 0, context.height < minimumHeight { return false }
        if maximumHeight > 0, context.height > maximumHeight { return false }
        if minimumFrameRate > 0, context.frameRate > 0, context.frameRate < minimumFrameRate - 0.01 { return false }
        if maximumFrameRate > 0, context.frameRate > maximumFrameRate + 0.01 { return false }

        switch dynamicRange {
        case .any: break
        case .sdr:
            if context.isHDR || context.isDolbyVision { return false }
        case .hdr:
            if !context.isHDR && !context.isDolbyVision { return false }
        case .pq:
            if context.colorTransfer != 16 || context.isDolbyVision { return false }
        case .hlg:
            if context.colorTransfer != 18 { return false }
        case .dolbyVision:
            if !context.isDolbyVision { return false }
        }

        switch bitDepth {
        case .any: break
        case .eightBit:
            if context.bitsPerComponent <= 0 || context.bitsPerComponent > 8 { return false }
        case .tenBitOrHigher:
            if context.bitsPerComponent < 10 { return false }
        }

        let codecTokens = Self.parsedTokens(codecs)
        if !codecTokens.isEmpty {
            let codec = context.codecName.lowercased()
            if !codecTokens.contains(where: { codec.contains($0) }) { return false }
        }

        let pathTokens = Self.parsedTokens(pathKeywords)
        if !pathTokens.isEmpty {
            guard let path = context.filePath?.lowercased() else { return false }
            if !pathTokens.contains(where: { path.contains($0) }) { return false }
        }

        return true
    }

    /// A short description of the rule, such as "≤ 576 lines · SDR".
    public var ruleSummary: String {
        guard isEnabled else { return "Manual only" }
        var parts: [String] = []
        switch (minimumWidth, maximumWidth) {
        case (0, 0): break
        case (0, let maximum): parts.append("≤ \(maximum) px")
        case (let minimum, 0): parts.append("≥ \(minimum) px")
        case (let minimum, let maximum): parts.append("\(minimum)–\(maximum) px")
        }
        switch (minimumHeight, maximumHeight) {
        case (0, 0): break
        case (0, let maximum): parts.append("≤ \(maximum) lines")
        case (let minimum, 0): parts.append("≥ \(minimum) lines")
        case (let minimum, let maximum): parts.append("\(minimum)–\(maximum) lines")
        }
        let format = { (rate: Double) in String(format: "%g", rate) }
        switch (minimumFrameRate, maximumFrameRate) {
        case (0, 0): break
        case (0, let maximum): parts.append("≤ \(format(maximum)) fps")
        case (let minimum, 0): parts.append("≥ \(format(minimum)) fps")
        case (let minimum, let maximum): parts.append("\(format(minimum))–\(format(maximum)) fps")
        }
        if dynamicRange != .any { parts.append(dynamicRange.label) }
        if bitDepth != .any { parts.append(bitDepth.label) }
        let codecList = Self.parsedDisplayTokens(codecs)
        if !codecList.isEmpty { parts.append("Codec: \(codecList.joined(separator: ", "))") }
        let pathList = Self.parsedDisplayTokens(pathKeywords)
        if !pathList.isEmpty { parts.append("Path: \(pathList.joined(separator: ", "))") }
        return parts.isEmpty ? "All videos" : parts.joined(separator: " · ")
    }

    private static func parsedTokens(_ raw: String) -> [String] {
        parsedDisplayTokens(raw).map { $0.lowercased() }
    }

    private static func parsedDisplayTokens(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
