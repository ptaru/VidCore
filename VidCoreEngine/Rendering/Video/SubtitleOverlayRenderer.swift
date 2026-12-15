#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import Foundation

/// Rasterises subtitle frames and appearance into a transparent RGBA CGImage, shared by
/// screenshots and the PiP compositor.
enum SubtitleOverlayRenderer {
    static func render(
        subtitles: [(SubtitleFrame, SubtitleAppearance)], width: Int, height: Int
    ) -> CGImage? {
        guard width > 0, height > 0,
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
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

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        var drew = false

        for (subtitle, appearance) in subtitles {
            switch subtitle.content {
            case .bitmaps(let bitmaps):
                let w = CGFloat(width)
                let h = CGFloat(height)
                for (bitmap, normalized) in zip(bitmaps, appearance.bitmapRects(for: bitmaps)) {
                    guard let cgImage = createBitmapCGImage(
                        from: bitmap.data, width: bitmap.width, height: bitmap.height)
                    else { continue }
                    let rect = CGRect(
                        x: normalized.minX * w, y: h - normalized.maxY * h,
                        width: normalized.width * w, height: normalized.height * h)
                    context.draw(cgImage, in: rect)
                    drew = true
                }

            case .text(let text) where !text.isEmpty:
                drawTextSubtitle(text, appearance: appearance, in: context, width: width, height: height)
                drew = true

            case .image(let imageBox):
                context.draw(imageBox.image, in: fullRect)
                drew = true

            default:
                break
            }
        }

        return drew ? context.makeImage() : nil
    }

    private static func drawTextSubtitle(
        _ text: String, appearance: SubtitleAppearance, in context: CGContext, width: Int, height: Int
    ) {
        let w = CGFloat(width)
        let h = CGFloat(height)
        let fontSize = appearance.textSize(for: h)
        let font = appearance.nsFont(size: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: appearance.textColor.nsColor(alpha: appearance.textOpacity),
            .paragraphStyle: paragraph,
        ]
        switch appearance.edgeStyle {
        case .none:
            break
        case .shadow:
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.8 * appearance.textOpacity)
            shadow.shadowBlurRadius = 3
            shadow.shadowOffset = CGSize(width: 0, height: -1)
            attributes[.shadow] = shadow
        case .outline:
            attributes[.strokeColor] = NSColor.black.withAlphaComponent(0.95 * appearance.textOpacity)
            attributes[.strokeWidth] = -3.5
        }
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let maxTextWidth = max(100, w * 0.82)
        let bounding = attributed.boundingRect(
            with: CGSize(width: maxTextWidth, height: h * 0.4),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        )

        let hasBackground = appearance.backgroundOpacity > 0.001
        let padX = hasBackground ? fontSize * 0.6 : fontSize * 0.15
        let padY = hasBackground ? fontSize * 0.3 : fontSize * 0.1
        let boxWidth = ceil(bounding.width) + padX * 2
        let boxHeight = ceil(bounding.height) + padY * 2
        let bottomMargin = appearance.bottomInset(height: h, contentHeight: boxHeight)
        let boxRect = CGRect(
            x: (w - boxWidth) / 2,
            y: bottomMargin,
            width: boxWidth,
            height: boxHeight
        )

        context.saveGState()
        #if os(iOS)
        context.translateBy(x: 0, y: 2 * boxRect.midY)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        #else
        let nsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        #endif

        if hasBackground {
            appearance.backgroundColor.nsColor(alpha: appearance.backgroundOpacity).setFill()
            #if os(iOS)
            let pill = UIBezierPath(roundedRect: boxRect, cornerRadius: 8)
            #else
            let pill = NSBezierPath(roundedRect: boxRect, xRadius: 8, yRadius: 8)
            #endif
            pill.fill()
        }

        let textRect = CGRect(
            x: boxRect.minX + padX,
            y: boxRect.minY + padY,
            width: ceil(bounding.width),
            height: ceil(bounding.height)
        )
        attributed.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)

        #if os(iOS)
        UIGraphicsPopContext()
        #else
        NSGraphicsContext.restoreGraphicsState()
        #endif
        context.restoreGState()
    }

    private static func createBitmapCGImage(from data: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
