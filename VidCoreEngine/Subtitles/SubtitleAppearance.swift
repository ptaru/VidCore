#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import SwiftUI

public struct SubtitleColor: Equatable, Hashable, Sendable, Codable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public static let white = SubtitleColor(red: 1, green: 1, blue: 1)
    public static let yellow = SubtitleColor(red: 1, green: 0.92, blue: 0.23)
    public static let lightGray = SubtitleColor(red: 0.85, green: 0.85, blue: 0.85)
    public static let cyan = SubtitleColor(red: 0.4, green: 0.9, blue: 1)
    public static let green = SubtitleColor(red: 0.55, green: 0.95, blue: 0.55)
    public static let black = SubtitleColor(red: 0, green: 0, blue: 0)

    public static let textPresets: [(name: String, color: SubtitleColor)] = [
        ("White", .white),
        ("Yellow", .yellow),
        ("Light Grey", .lightGray),
        ("Cyan", .cyan),
        ("Green", .green),
    ]

    public var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }

    public func nsColor(alpha: Double = 1) -> NSColor {
        #if os(iOS)
        UIColor(red: red, green: green, blue: blue, alpha: alpha)
        #else
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
        #endif
    }

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init(swiftUIColor: Color) {
        #if os(iOS)
        let colour = swiftUIColor.resolve(in: EnvironmentValues())
        self.init(red: Double(colour.red), green: Double(colour.green), blue: Double(colour.blue))
        #else
        let ns = NSColor(swiftUIColor).usingColorSpace(.sRGB) ?? .white
        self.red = Double(ns.redComponent)
        self.green = Double(ns.greenComponent)
        self.blue = Double(ns.blueComponent)
        #endif
    }
}

public enum SubtitleFontWeight: String, CaseIterable, Equatable, Sendable, Codable {
    case regular
    case medium
    case semibold
    case bold

    public var label: String {
        switch self {
        case .regular: "Regular"
        case .medium: "Medium"
        case .semibold: "Semibold"
        case .bold: "Bold"
        }
    }

    var swiftUIWeight: Font.Weight {
        switch self {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
    }

    var nsWeight: NSFont.Weight {
        switch self {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
    }
}

public enum SubtitleEdgeStyle: String, CaseIterable, Equatable, Sendable, Codable {
    case none
    case shadow
    case outline

    public var label: String {
        switch self {
        case .none: "None"
        case .shadow: "Drop Shadow"
        case .outline: "Outline"
        }
    }
}

public struct SubtitleAppearance: Equatable, Codable, Sendable {
    public var scale: Double = 1
    public var position: Double = 0
    public var font: String?
    public var fontWeight: SubtitleFontWeight = .semibold
    public var textColor: SubtitleColor = .white
    public var textOpacity: Double = 1
    public var backgroundColor: SubtitleColor = .black
    public var backgroundOpacity: Double = 0.6
    public var edgeStyle: SubtitleEdgeStyle = .shadow

    public init(
        scale: Double = 1,
        position: Double = 0,
        font: String? = nil,
        fontWeight: SubtitleFontWeight = .semibold,
        textColor: SubtitleColor = .white,
        textOpacity: Double = 1,
        backgroundColor: SubtitleColor = .black,
        backgroundOpacity: Double = 0.6,
        edgeStyle: SubtitleEdgeStyle = .shadow
    ) {
        self.scale = scale
        self.position = position
        self.font = font
        self.fontWeight = fontWeight
        self.textColor = textColor
        self.textOpacity = textOpacity
        self.backgroundColor = backgroundColor
        self.backgroundOpacity = backgroundOpacity
        self.edgeStyle = edgeStyle
    }

    func textSize(for height: CGFloat) -> CGFloat {
        height * 0.042 * scale
    }

    func swiftUIFont(size: CGFloat) -> Font {
        if let font {
            return .custom(font, fixedSize: size).weight(fontWeight.swiftUIWeight)
        }
        return .system(size: size, weight: fontWeight.swiftUIWeight, design: .rounded)
    }

    func nsFont(size: CGFloat) -> NSFont {
        if let font {
            #if os(macOS)
            let descriptor = NSFontDescriptor(fontAttributes: [
                .family: font,
                .traits: [NSFontDescriptor.TraitKey.weight: fontWeight.nsWeight],
            ])
            if let resolved = NSFont(descriptor: descriptor, size: size) {
                return resolved
            }
            #endif
            if let named = NSFont(name: font, size: size) {
                return named
            }
        }
        return .systemFont(ofSize: size, weight: fontWeight.nsWeight)
    }

    func bottomInset(height: CGFloat, contentHeight: CGFloat) -> CGFloat {
        let margin = height * 0.06
        return margin + max(0, height - 2 * margin - contentHeight) * position
    }

    /// Bitmap tracks share one transform so multi-part cues keep their layout.
    func bitmapRects(for bitmaps: [SubtitleBitmap]) -> [CGRect] {
        if scale == 1 && position == 0 { return bitmaps.map(\.rect) }
        let bounds = bitmaps.reduce(CGRect.null) { $0.union($1.rect) }
        guard !bounds.isNull else { return [] }
        let width = bounds.width * scale
        let height = bounds.height * scale
        let x = max(0, min(1 - width, bounds.midX - width / 2))
        let originalTop = max(0, min(1 - height, bounds.maxY - height))
        let top = originalTop + (min(originalTop, 0.06) - originalTop) * position
        return bitmaps.map { bitmap in
            CGRect(
                x: x + (bitmap.rect.minX - bounds.minX) * scale,
                y: top + (bitmap.rect.minY - bounds.minY) * scale,
                width: bitmap.rect.width * scale, height: bitmap.rect.height * scale)
        }
    }
}

struct SubtitleRenderLayer: Sendable {
    var frame: SubtitleFrame?
    var renderer: LibASSRenderer?
    var appearance: SubtitleAppearance
    let time: Double

    func render(
        size: CGSize, scale: CGFloat, storageSize: CGSize, pixelAspect: Double
    ) -> SubtitleFrame? {
        guard let renderer else { return frame }
        let renderSize = size.width > 0 && size.height > 0 ? size : storageSize
        guard let image = renderer.render(
            atTimestamp: time, size: renderSize, scale: scale,
            storageSize: storageSize, aspect: pixelAspect,
            fontScale: appearance.scale, position: appearance.position * 100, font: appearance.font
        ) else { return frame }

        return SubtitleFrame(content: .image(ImageBox(image)), isASS: true, startTime: 0)
    }
}
