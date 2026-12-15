#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import Foundation

/// Immutable image data.
public struct CapturedScreenshot: @unchecked Sendable {
    public let image: CGImage
    public let isHDR: Bool
    public let sdrImage: CGImage?

    public init(image: CGImage, isHDR: Bool, sdrImage: CGImage?) {
        self.image = image
        self.isHDR = isHDR
        self.sdrImage = sdrImage
    }

    static func composite(
        _ screenshot: CapturedScreenshot, subtitles: [(SubtitleFrame, SubtitleAppearance)]
    ) -> CapturedScreenshot {
        guard !subtitles.isEmpty,
            let overlay = SubtitleOverlayRenderer.render(
                subtitles: subtitles,
                width: screenshot.image.width,
                height: screenshot.image.height
            )
        else {
            return screenshot
        }

        if screenshot.isHDR {
            let compositedHDR = compositeHDR(base: screenshot.image, overlay: overlay) ?? screenshot.image
            let compositedSDR = screenshot.sdrImage.flatMap { compositeSDR(base: $0, overlay: overlay) } ?? screenshot.sdrImage
            return CapturedScreenshot(image: compositedHDR, isHDR: true, sdrImage: compositedSDR)
        } else {
            let composited = compositeSDR(base: screenshot.image, overlay: overlay) ?? screenshot.image
            return CapturedScreenshot(image: composited, isHDR: false, sdrImage: nil)
        }
    }

    private static func compositeSDR(base: CGImage, overlay: CGImage) -> CGImage? {
        let width = base.width
        let height = base.height
        guard width > 0, height > 0,
            let colorSpace = base.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(base, in: rect)
        context.draw(overlay, in: rect)
        return context.makeImage()
    }

    private static func compositeHDR(base: CGImage, overlay: CGImage) -> CGImage? {
        let width = base.width
        let height = base.height
        guard width > 0, height > 0,
            let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 16,
                bytesPerRow: width * 8,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder16Little.rawValue
            )
        else { return nil }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(base, in: rect)
        context.draw(overlay, in: rect)
        return context.makeImage()
    }
}
