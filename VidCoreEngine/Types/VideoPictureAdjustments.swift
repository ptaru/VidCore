import Foundation

public enum VideoFieldOrder: Sendable {
    case progressive
    case topFirst
    case bottomFirst
}

public enum VideoDeinterlaceMode: String, CaseIterable, Codable, Sendable {
    /// Frames the decoder marks as interlaced.
    case automatic
    case off
    /// Every frame, for interlaced content flagged as progressive.
    case forced

    public var label: String {
        switch self {
        case .automatic: "Automatic"
        case .off: "Off"
        case .forced: "Always"
        }
    }
}

public enum VideoDeinterlaceRate: String, CaseIterable, Codable, Sendable {
    /// One picture per field: 50/60 motion from 25/30 frames.
    case field
    /// One picture per frame, from its first field.
    case frame

    public var label: String {
        switch self {
        case .field: "Field Rate"
        case .frame: "Frame Rate"
        }
    }
}

/// How bwdif rebuilds missing rows where the picture moves.
public enum VideoDeinterlaceInterpolation: String, CaseIterable, Codable, Sendable {
    /// bwdif as in FFmpeg: moving areas blend in rows from the neighbouring
    /// fields for extra detail.
    case sharp
    /// Interpolates from the kept field alone and checks still pixels against it (as yadif);
    /// avoids ghosts from content changing completely between fields (counters, captions, cuts) at some loss of detail.
    case clean

    public var label: String {
        switch self {
        case .sharp: "Sharp"
        case .clean: "Clean Motion"
        }
    }
}

public enum VideoFieldDominance: String, CaseIterable, Codable, Sendable {
    /// From the frame, or top field first when the frame is not flagged.
    case automatic
    case topFirst
    case bottomFirst

    public var label: String {
        switch self {
        case .automatic: "Automatic"
        case .topFirst: "Top First"
        case .bottomFirst: "Bottom First"
        }
    }
}

public struct VideoDeinterlaceSettings: Equatable, Codable, Sendable {
    public var mode: VideoDeinterlaceMode = .automatic
    public var rate: VideoDeinterlaceRate = .field
    public var dominance: VideoFieldDominance = .automatic
    public var interpolation: VideoDeinterlaceInterpolation = .sharp

    public init() {}

    func applies(to frame: VideoFrame) -> Bool {
        switch mode {
        case .off: false
        case .automatic: frame.fieldOrder != .progressive
        case .forced: true
        }
    }

    func topFieldFirst(for frame: VideoFrame) -> Bool {
        switch dominance {
        case .topFirst: true
        case .bottomFirst: false
        case .automatic: frame.fieldOrder != .bottomFirst
        }
    }

    var picturesPerFrame: Int {
        mode != .off && rate == .field ? 2 : 1
    }
}

/// Compares active picture processing and adjustments against the raw fast path.
public enum VideoComparisonMode: Equatable, Sendable {
    case off
    case bypass
    /// Split-screen A/B: left of `split` (0...1 of drawable width) is bypassed, right is processed.
    case split(Double)

    public var isSplit: Bool {
        if case .split = self { return true }
        return false
    }
}

public struct VideoPictureAdjustments: Equatable, Sendable {
    public var deinterlace = VideoDeinterlaceSettings()
    public var processing = VideoProcessingSettings()
    public var comparison = VideoComparisonMode.off
    public var watermarkMatte: WatermarkMatte? = nil
    public var brightness: Double = 0
    public var contrast: Double = 1
    public var saturation: Double = 1
    public var gamma: Double = 1

    public init() {}

    /// Neutral controls keeping deinterlacing and processing choices, for a newly loaded file.
    public var resettingControls: VideoPictureAdjustments {
        var reset = VideoPictureAdjustments()
        reset.deinterlace = deinterlace
        reset.processing = processing
        return reset
    }

    /// Neutral controls and fast-path processing for A/B; keeps deinterlacing and (in split view) cropping aligned.
    func bypassed(preservingCrop: Bool) -> VideoPictureAdjustments {
        var raw = VideoPictureAdjustments()
        raw.deinterlace = deinterlace
        if preservingCrop {
            raw.processing.blackBars = processing.blackBars
            raw.processing.blackBarSource = processing.blackBarSource
        }
        raw.processing.toneMapping = processing.toneMapping
        return raw
    }

    /// Whether adjustments or processing beyond what bypass keeps (deinterlacing and tone mapping) are active.
    public var hasProcessingToBypass: Bool {
        var current = self
        current.comparison = .off
        return current != bypassed(preservingCrop: false)
    }

    public var hasNeutralControls: Bool {
        brightness == 0 && contrast == 1 && saturation == 1 && gamma == 1
    }

    public static let brightnessRange = -0.5...0.5
    public static let contrastRange = 0.0...2.0
    public static let saturationRange = 0.0...2.0
    public static let gammaRange = 0.5...2.0

    static let neutralShaderValues: SIMD4<Float> = SIMD4(0, 1, 1, 1)

    var shaderValues: SIMD4<Float> {
        func clamped(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Float {
            Float(value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback)
        }

        return SIMD4(
            clamped(brightness, to: Self.brightnessRange, fallback: 0),
            clamped(contrast, to: Self.contrastRange, fallback: 1),
            clamped(saturation, to: Self.saturationRange, fallback: 1),
            clamped(gamma, to: Self.gammaRange, fallback: 1)
        )
    }
}
