import CoreGraphics

public enum AspectRatioOverride: String, CaseIterable, Equatable, Hashable, Sendable {
    case `default`
    case ratio16x9
    case ratio16x10
    case ratio4x3
    case ratio235x100
    case ratio21x9
    case ratio1x1

    public var label: String {
        switch self {
        case .default: "Default"
        case .ratio16x9: "16:9"
        case .ratio16x10: "16:10"
        case .ratio4x3: "4:3"
        case .ratio235x100: "2.35:1"
        case .ratio21x9: "21:9"
        case .ratio1x1: "1:1"
        }
    }

    public var value: Double? {
        switch self {
        case .default: nil
        case .ratio16x9: 16.0 / 9.0
        case .ratio16x10: 16.0 / 10.0
        case .ratio4x3: 4.0 / 3.0
        case .ratio235x100: 2.35
        case .ratio21x9: 21.0 / 9.0
        case .ratio1x1: 1.0
        }
    }
}

public struct VideoGeometryOverrides: Equatable, Sendable {
    public static let zoomRange = 1.0...4.0
    public static let panRange = -1.0...1.0

    public var rotationQuarterTurns: Int = 0 {
        didSet {
            let normalized = ((rotationQuarterTurns % 4) + 4) % 4
            if rotationQuarterTurns != normalized {
                rotationQuarterTurns = normalized
            }
        }
    }
    public var flipHorizontal: Bool = false
    public var flipVertical: Bool = false
    public var aspectRatio: AspectRatioOverride = .default
    /// Crop to a display aspect ratio before applying the aspect override.
    public var crop: AspectRatioOverride = .default
    public var zoom: Double = 1
    /// Framing position in display coordinates. Positive is right/down.
    public var panX: Double = 0
    public var panY: Double = 0

    public init(
        rotationQuarterTurns: Int = 0,
        flipHorizontal: Bool = false,
        flipVertical: Bool = false,
        aspectRatio: AspectRatioOverride = .default,
        crop: AspectRatioOverride = .default,
        zoom: Double = 1,
        panX: Double = 0,
        panY: Double = 0
    ) {
        self.rotationQuarterTurns = ((rotationQuarterTurns % 4) + 4) % 4
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.aspectRatio = aspectRatio
        self.crop = crop
        self.zoom = zoom
        self.panX = panX
        self.panY = panY
    }

    /// Only the rotation and flips, which a stream copy can store as the display matrix.
    public var orientation: VideoGeometryOverrides {
        VideoGeometryOverrides(
            rotationQuarterTurns: rotationQuarterTurns, flipHorizontal: flipHorizontal, flipVertical: flipVertical)
    }

    public var isIdentity: Bool {
        rotationQuarterTurns == 0 && !flipHorizontal && !flipVertical && aspectRatio == .default
            && crop == .default && zoom == 1 && panX == 0 && panY == 0
    }

    public var userTransform: CGAffineTransform {
        let rotation: CGAffineTransform = switch rotationQuarterTurns {
        case 1: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
        case 3: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
        default: .identity
        }
        let scale = CGAffineTransform(
            scaleX: flipHorizontal ? -1 : 1,
            y: flipVertical ? -1 : 1
        )
        return rotation.concatenating(scale)
    }
}

/// How the picture sits in its view: a scale of the fitted picture, which first grows into the
/// letterbox or pillarbox bars, then past the view's edges, where it is clipped.
public struct VideoViewFraming: Equatable, Sendable {
    /// Multiple of the aspect-fit size; 1 is fit.
    public var scale: Double
    /// Which part of the overflow is in view on each axis, -1...1; +1 shows the right/bottom edge.
    /// Ignored on an axis the picture does not overflow, where it stays centred.
    public var panX: Double
    public var panY: Double

    public static let fit = VideoViewFraming()

    public init(scale: Double = 1, panX: Double = 0, panY: Double = 0) {
        self.scale = scale
        self.panX = panX
        self.panY = panY
    }

    public var isFit: Bool { !(scale > 1) }

    /// Scale at which the fitted picture just covers the view, so neither axis has bars.
    public static func fillScale(aspect: Double, in size: CGSize) -> Double {
        guard aspect.isFinite, aspect > 0, size.width > 0, size.height > 0 else { return 1 }
        let viewAspect = Double(size.width / size.height)
        return max(aspect / viewAspect, viewAspect / aspect)
    }
}

public struct VideoDisplayGeometry: Equatable, Sendable {
    public let aspectRatio: Double
    let vertexTransform: SIMD4<Float>
    let vertexOffset: SIMD2<Float>
    public let canPanHorizontally: Bool
    public let canPanVertically: Bool
    private let sourceHeightWeights: SIMD2<Double>

    public init(
        sourceAspect: Double = 0,
        transform: CGAffineTransform = .identity,
        overrides: VideoGeometryOverrides = .init()
    ) {
        let combined = transform.concatenating(overrides.userTransform)
        let a = Double(combined.a) * sourceAspect
        let b = Double(combined.b) * sourceAspect
        let c = Double(combined.c)
        let d = Double(combined.d)
        let width = abs(a) + abs(c)
        let height = abs(b) + abs(d)
        guard sourceAspect.isFinite, sourceAspect > 0, width.isFinite, height.isFinite,
            width > 0, height > 0, a * d != b * c
        else {
            aspectRatio = overrides.aspectRatio.value ?? sourceAspect
            vertexTransform = SIMD4(1, 0, 0, 1)
            vertexOffset = .zero
            canPanHorizontally = false
            canPanVertically = false
            sourceHeightWeights = SIMD2(0, 1)
            return
        }

        let naturalAspect = width / height
        let croppedAspect = overrides.crop.value ?? naturalAspect
        let cropWidth = min(1, croppedAspect / naturalAspect)
        let cropHeight = min(1, naturalAspect / croppedAspect)
        let zoom = Self.clamp(overrides.zoom, to: VideoGeometryOverrides.zoomRange, fallback: 1)
        let visibleWidth = cropWidth / zoom
        let visibleHeight = cropHeight / zoom
        let panX = Self.clamp(overrides.panX, to: VideoGeometryOverrides.panRange, fallback: 0)
        let panY = Self.clamp(overrides.panY, to: VideoGeometryOverrides.panRange, fallback: 0)
        canPanHorizontally = visibleWidth < 1 - 1e-6
        canPanVertically = visibleHeight < 1 - 1e-6

        aspectRatio = overrides.aspectRatio.value ?? croppedAspect
        // Display matrix in clip space filling the viewport with the selected portion of the rotated/flipped picture.
        vertexTransform = SIMD4(
            Float(a / width / visibleWidth), Float(-c / width / visibleWidth),
            Float(-b / height / visibleHeight), Float(d / height / visibleHeight)
        )
        vertexOffset = SIMD2(
            Float(-panX * (1 - visibleWidth) / visibleWidth),
            Float(panY * (1 - visibleHeight) / visibleHeight)
        )
        // Preserve the crop's native height in screenshots; zoom magnifies within that canvas as during playback.
        sourceHeightWeights = SIMD2(abs(Double(combined.b)), abs(Double(combined.d))) * cropHeight
    }

    /// Scale of each oriented axis relative to the visible viewport.
    private var framingScale: SIMD2<Float> {
        SIMD2(abs(vertexTransform.x) + abs(vertexTransform.y), abs(vertexTransform.z) + abs(vertexTransform.w))
    }

    /// Inverse orientation in image coordinates (x right, y down), ignoring viewport scale.
    var pixelOrientation: VideoPixelOrientation? {
        let scale = framingScale
        guard scale.x.isFinite, scale.y.isFinite, scale.x > 0, scale.y > 0 else { return nil }
        let m = vertexTransform / SIMD4(scale.x, scale.x, scale.y, scale.y)
        guard [m.x, m.y, m.z, m.w].allSatisfy({ $0 == 0 || abs($0) == 1 }),
              abs(m.x) + abs(m.z) == 1, abs(m.y) + abs(m.w) == 1,
              abs(m.x) + abs(m.y) == 1
        else { return nil }
        return VideoPixelOrientation(inverse: SIMD4(Int32(m.x), -Int32(m.z), -Int32(m.y), Int32(m.w)))
    }

    /// Largest whole-point rect of `aspect` fitting `size`, as AVKit/QuickTime do; origin is floored in
    /// AppKit's lower-left coordinates, so an odd margin leaves the extra point above the picture.
    public static func fittedRect(aspect: Double, in size: CGSize) -> CGRect {
        guard aspect.isFinite, aspect > 0, size.width > 0, size.height > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        var width = size.width
        var height = min(size.height, max(1, (size.width / aspect).rounded()))
        if size.width / size.height > aspect {
            height = size.height
            width = min(size.width, max(1, (size.height * aspect).rounded()))
        }
        return CGRect(
            x: ((size.width - width) / 2).rounded(.down),
            y: ((size.height - height) / 2).rounded(.down),
            width: width, height: height
        )
    }

    /// The fitted rect scaled by `framing` about the centre of `size`, on whole points, then moved
    /// within its overflow by the framing's pan. `flipped` is true for a top-left origin (UIKit layers).
    public static func framedRect(
        aspect: Double, in size: CGSize, framing: VideoViewFraming, flipped: Bool = false
    ) -> CGRect {
        let fitted = fittedRect(aspect: aspect, in: size)
        let scale = framing.scale.isFinite ? max(1, framing.scale) : 1
        guard scale > 1 else { return fitted }
        // From the exact fit, rounded up, so the fill scale covers the view with no hairline bar.
        let exactWidth = size.width / size.height > aspect ? size.height * aspect : size.width
        let width = (exactWidth * scale - 0.01).rounded(.up)
        let height = (exactWidth / aspect * scale - 0.01).rounded(.up)
        func origin(length: CGFloat, extent: CGFloat, pan: Double) -> CGFloat {
            let overflow = length - extent
            guard overflow > 0 else { return ((extent - length) / 2).rounded(.down) }
            let pan = pan.isFinite ? min(1, max(-1, pan)) : 0
            return (-overflow * (1 + pan) / 2).rounded()
        }
        let x = origin(length: width, extent: size.width, pan: framing.panX)
        // Positive pan shows the bottom: a lower origin with top-left coordinates, a higher one otherwise.
        let y = origin(length: height, extent: size.height, pan: flipped ? framing.panY : -framing.panY)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Smallest rect of `aspect` filling `size` (aspect-fill); used while animating an uncrop window resize.
    public static func filledRect(aspect: Double, in size: CGSize) -> CGRect {
        guard aspect.isFinite, aspect > 0, size.width > 0, size.height > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        var width = size.width
        var height = max(size.height, (size.width / aspect).rounded())
        if size.width / size.height < aspect {
            height = size.height
            width = max(size.width, (size.height * aspect).rounded())
        }
        return CGRect(
            x: ((size.width - width) / 2).rounded(.down),
            y: ((size.height - height) / 2).rounded(.down),
            width: width, height: height
        )
    }

    /// Full picture frame inside a clipped Core Animation viewport with a lower-left origin.
    func pictureFrame(in viewport: CGSize, crop: SIMD4<Double> = SIMD4(0, 0, 1, 1)) -> CGRect {
        let scale = framingScale
        let width = viewport.width * CGFloat(scale.x)
        let height = viewport.height * CGFloat(scale.y)
        let base = CGRect(
            x: (viewport.width * (1 + CGFloat(vertexOffset.x)) - width) / 2,
            y: (viewport.height * (1 + CGFloat(vertexOffset.y)) - height) / 2,
            width: width, height: height
        )
        let cropW = max(crop.z, 0.01)
        let cropH = max(crop.w, 0.01)
        guard crop.x != 0 || crop.y != 0 || cropW != 1 || cropH != 1 else { return base }
        let fullWidth = base.width / CGFloat(cropW)
        let fullHeight = base.height / CGFloat(cropH)
        let bottomFrac = 1.0 - (crop.y + crop.w)
        return CGRect(
            x: base.minX - CGFloat(crop.x) * fullWidth,
            y: base.minY - CGFloat(bottomFrac) * fullHeight,
            width: fullWidth,
            height: fullHeight
        )
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }

    public func screenshotHeight(width: Int, height: Int) -> Double {
        Double(width) * sourceHeightWeights.x + Double(height) * sourceHeightWeights.y
    }
}

struct VideoPixelOrientation: Equatable, Sendable {
    let inverse: SIMD4<Int32>

    var isIdentity: Bool { inverse == SIMD4(1, 0, 0, 1) }
    var swapsAxes: Bool { inverse.x == 0 }

    /// Source edge for each destination edge, in left/right/top/bottom order.
    var sourceEdges: SIMD4<UInt8> {
        let left: UInt8 = inverse.x != 0 ? (inverse.x > 0 ? 0 : 1) : (inverse.z > 0 ? 2 : 3)
        let top: UInt8 = inverse.y != 0 ? (inverse.y > 0 ? 0 : 1) : (inverse.w > 0 ? 2 : 3)
        return SIMD4(left, left ^ 1, top, top ^ 1)
    }

    func activeArea(_ area: DolbyVisionActiveArea?) -> DolbyVisionActiveArea? {
        guard let area else { return nil }
        let offsets = SIMD4(area.left, area.right, area.top, area.bottom)
        let edges = sourceEdges
        return DolbyVisionActiveArea(
            left: offsets[Int(edges.x)], right: offsets[Int(edges.y)],
            top: offsets[Int(edges.z)], bottom: offsets[Int(edges.w)]
        )
    }
}
