import Metal
import XCTest
@testable import VidCoreEngine

final class ViewFramingTests: XCTestCase {
    /// A 16:9 picture on a portrait phone screen.
    private let portrait = CGSize(width: 390, height: 844)
    private let aspect = 16.0 / 9.0

    func testFitFramingIsTheFittedRect() {
        for size in [portrait, CGSize(width: 844, height: 390), CGSize(width: 1000, height: 1000)] {
            XCTAssertEqual(
                VideoDisplayGeometry.framedRect(aspect: aspect, in: size, framing: .fit),
                VideoDisplayGeometry.fittedRect(aspect: aspect, in: size))
            XCTAssertEqual(
                VideoDisplayGeometry.framedRect(aspect: aspect, in: size, framing: .fit, flipped: true),
                VideoDisplayGeometry.fittedRect(aspect: aspect, in: size))
        }
    }

    func testZoomGrowsIntoTheBarsBeforeCropping() {
        // At 2× the width overflows but the height still has bars: centred, nothing cropped vertically.
        let rect = VideoDisplayGeometry.framedRect(
            aspect: aspect, in: portrait, framing: VideoViewFraming(scale: 2, panY: 1))
        XCTAssertEqual(rect.width, 780)
        XCTAssertEqual(rect.height, 439, accuracy: 1)
        XCTAssertEqual(rect.minX, -195)
        XCTAssertEqual(rect.midY, portrait.height / 2, accuracy: 1, "an axis with bars ignores pan")
    }

    func testFillScaleCoversTheView() {
        let fill = VideoViewFraming.fillScale(aspect: aspect, in: portrait)
        XCTAssertEqual(fill, (16.0 / 9.0) / (390.0 / 844.0), accuracy: 1e-9)
        let rect = VideoDisplayGeometry.framedRect(
            aspect: aspect, in: portrait, framing: VideoViewFraming(scale: fill))
        XCTAssertGreaterThanOrEqual(rect.height, portrait.height - 1)
        XCTAssertTrue(rect.contains(CGRect(origin: .zero, size: CGSize(width: 390, height: portrait.height - 1))))
    }

    func testPanShowsEachEdgeAndFollowsTheOrigin() {
        let framing = { (x: Double, y: Double) in VideoViewFraming(scale: 8, panX: x, panY: y) }
        let right = VideoDisplayGeometry.framedRect(aspect: aspect, in: portrait, framing: framing(1, 0), flipped: true)
        XCTAssertEqual(right.maxX, portrait.width, accuracy: 1)
        let left = VideoDisplayGeometry.framedRect(aspect: aspect, in: portrait, framing: framing(-1, 0), flipped: true)
        XCTAssertEqual(left.minX, 0, accuracy: 1)
        // Positive pan shows the bottom: the picture's bottom edge meets the view's bottom.
        let bottomTopLeft = VideoDisplayGeometry.framedRect(
            aspect: aspect, in: portrait, framing: framing(0, 1), flipped: true)
        XCTAssertEqual(bottomTopLeft.maxY, portrait.height, accuracy: 1)
        let bottomLowerLeft = VideoDisplayGeometry.framedRect(
            aspect: aspect, in: portrait, framing: framing(0, 1), flipped: false)
        XCTAssertEqual(bottomLowerLeft.minY, 0, accuracy: 1)
    }

    func testMetalViewportFollowsFramingPastTheTarget() {
        let width = 1170, height = 2532
        let fit = RenderingEngine.aspectFitViewport(aspect: aspect, width: width, height: height, pointScale: 3)
        XCTAssertEqual(fit.originX, 0)
        XCTAssertEqual(fit.width, Double(width))
        let zoomed = RenderingEngine.aspectFitViewport(
            aspect: aspect, width: width, height: height, pointScale: 3,
            framing: VideoViewFraming(scale: 3, panX: -1))
        XCTAssertEqual(zoomed.originX, 0, "panned fully left shows the picture's left edge")
        XCTAssertEqual(zoomed.width, Double(width) * 3, accuracy: 3, "the viewport overflows; the scissor clips it")
        XCTAssertEqual(zoomed.originY + zoomed.height / 2, Double(height) / 2, accuracy: 2)
    }
}
