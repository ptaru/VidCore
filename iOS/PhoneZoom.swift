import CoreGraphics
import VidCoreEngine

/// Pinch zoom: the picture grows into the letterbox bars, then past the screen edges, keeping the point under
/// the fingers fixed.
struct PhoneZoom {
    /// Within this fraction of the fill scale a pinch settles exactly on fill.
    static let fillDetent = 0.04
    /// Snap to vertical centre within this many points so sideways drags don't drift (obvious with baked-in
    /// black bars).
    static let centreDetent: CGFloat = 24
    /// A pinch released below this returns to fit.
    static let fitSnap = 1.05

    let aspect: Double
    let viewSize: CGSize

    /// Changes when the framing must be re-derived.
    var signature: [Double] { [aspect, Double(viewSize.width), Double(viewSize.height)] }

    var fillScale: Double { VideoViewFraming.fillScale(aspect: aspect, in: viewSize) }
    /// Room past fill: at least 4× fit, which in portrait is barely past fill.
    var maximumScale: Double { max(4, fillScale * 2) }

    /// The picture's rect in view points (top-left origin) for `framing`.
    func rect(for framing: VideoViewFraming) -> CGRect {
        VideoDisplayGeometry.framedRect(aspect: aspect, in: viewSize, framing: framing, flipped: true)
    }

    /// Framing after a pinch from `start`/`startCentroid` to `centroid` at `magnification`; the picture point
    /// under the fingers stays there, clamped so no axis the picture covers shows a bar.
    func framing(
        from start: VideoViewFraming, startCentroid: CGPoint, centroid: CGPoint, magnification: Double
    ) -> VideoViewFraming {
        guard aspect.isFinite, aspect > 0, viewSize.width > 0, viewSize.height > 0 else { return .fit }
        var scale = min(maximumScale, max(1, start.scale * magnification))
        if abs(scale / fillScale - 1) < Self.fillDetent { scale = fillScale }
        let before = rect(for: start)
        guard before.width > 0, before.height > 0 else { return .fit }
        let size = rect(for: VideoViewFraming(scale: scale)).size
        let width = size.width
        let height = size.height
        let u = (startCentroid.x - before.minX) / before.width
        let v = (startCentroid.y - before.minY) / before.height
        var panY = Self.pan(origin: centroid.y - v * height, length: height, extent: viewSize.height)
        if abs(panY) * Double(height - viewSize.height) / 2 < Double(Self.centreDetent) { panY = 0 }
        return VideoViewFraming(
            scale: scale,
            panX: Self.pan(origin: centroid.x - u * width, length: width, extent: viewSize.width),
            panY: panY)
    }

    func settled(_ framing: VideoViewFraming) -> VideoViewFraming {
        framing.scale < Self.fitSnap ? .fit : framing
    }

    /// Keeps framing intent across shape changes: fit stays fit, fill stays fill, custom zoom keeps scale
    /// relative to fill and centre point.
    func adapted(_ framing: VideoViewFraming, from previous: PhoneZoom) -> VideoViewFraming {
        guard !framing.isFit, aspect.isFinite, aspect > 0, viewSize.width > 0, viewSize.height > 0 else {
            return .fit
        }
        let relative = framing.scale / previous.fillScale
        if abs(relative - 1) < 1e-6 { return VideoViewFraming(scale: fillScale) }
        let scale = min(maximumScale, max(1, relative * fillScale))
        guard scale >= Self.fitSnap else { return .fit }
        let before = previous.rect(for: framing)
        guard before.width > 0, before.height > 0 else { return VideoViewFraming(scale: scale) }
        let u = (previous.viewSize.width / 2 - before.minX) / before.width
        let v = (previous.viewSize.height / 2 - before.minY) / before.height
        let size = rect(for: VideoViewFraming(scale: scale)).size
        return VideoViewFraming(
            scale: scale,
            panX: Self.pan(origin: viewSize.width / 2 - u * size.width, length: size.width, extent: viewSize.width),
            panY: Self.pan(origin: viewSize.height / 2 - v * size.height, length: size.height, extent: viewSize.height))
    }

    /// Inverse of `VideoDisplayGeometry.framedRect`'s placement on one axis.
    private static func pan(origin: CGFloat, length: CGFloat, extent: CGFloat) -> Double {
        let overflow = length - extent
        guard overflow > 0.5 else { return 0 }
        return min(1, max(-1, Double(-2 * origin / overflow - 1)))
    }
}
