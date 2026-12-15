import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Screenshot file formats shared by the Mac and iOS apps.
public enum ScreenshotFormat: String, CaseIterable, Sendable {
    case heicHDR
    case pngHDR
    case png
    case heic
    case jpeg

    public var utType: UTType {
        switch self {
        case .heicHDR, .heic: .heic
        case .pngHDR, .png: .png
        case .jpeg: .jpeg
        }
    }

    public var fileExtension: String {
        switch self {
        case .heicHDR, .heic: "heic"
        case .pngHDR, .png: "png"
        case .jpeg: "jpg"
        }
    }

    public func displayLabel(forHDR isHDR: Bool) -> String {
        switch self {
        case .heicHDR: "HEIC (HDR)"
        case .pngHDR: "PNG (16-bit HDR)"
        case .png: isHDR ? "PNG (SDR)" : "PNG"
        case .heic: isHDR ? "HEIC (SDR)" : "HEIC"
        case .jpeg: isHDR ? "JPEG (SDR)" : "JPEG"
        }
    }

    public static func formats(forHDR isHDR: Bool) -> [ScreenshotFormat] {
        isHDR ? [.pngHDR, .heicHDR, .png, .jpeg] : [.png, .heic, .jpeg]
    }

    private static let hdrDefaultsKey = "screenshotFormatHDR"
    private static let sdrDefaultsKey = "screenshotFormatSDR"

    public static func preferred(forHDR isHDR: Bool) -> ScreenshotFormat {
        let key = isHDR ? hdrDefaultsKey : sdrDefaultsKey
        let valid = formats(forHDR: isHDR)
        if let raw = UserDefaults.standard.string(forKey: key),
            let parsed = ScreenshotFormat(rawValue: raw),
            valid.contains(parsed)
        {
            return parsed
        }
        return isHDR ? .pngHDR : .png
    }

    /// Clears the chosen SDR and HDR formats so each falls back to its default.
    public static func resetPreferred() {
        UserDefaults.standard.removeObject(forKey: sdrDefaultsKey)
        UserDefaults.standard.removeObject(forKey: hdrDefaultsKey)
    }

    public func saveAsPreferred(forHDR isHDR: Bool) {
        let key = isHDR ? Self.hdrDefaultsKey : Self.sdrDefaultsKey
        UserDefaults.standard.set(rawValue, forKey: key)
    }
}

public enum ScreenshotEncoder {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    public static func encode(_ screenshot: CapturedScreenshot, as format: ScreenshotFormat) -> Data? {
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        switch format {
        case .heicHDR:
            let hdrCI = CIImage(cgImage: screenshot.image)
            if #available(macOS 15.0, iOS 18.0, *), let sdrImage = screenshot.sdrImage {
                let sdrCI = CIImage(cgImage: sdrImage)
                if let data = ciContext.heifRepresentation(
                    of: sdrCI,
                    format: .RGBA8,
                    colorSpace: sRGB,
                    options: [.hdrImage: hdrCI]
                ) {
                    return data
                }
            }
            guard let pqColorSpace = CGColorSpace(name: CGColorSpace.displayP3_PQ) else { return nil }
            do {
                return try ciContext.heif10Representation(of: hdrCI, colorSpace: pqColorSpace, options: [:])
            } catch {
                return nil
            }

        case .pngHDR:
            guard let pqColorSpace = CGColorSpace(name: CGColorSpace.displayP3_PQ) else { return nil }
            return ciContext.pngRepresentation(
                of: CIImage(cgImage: screenshot.image),
                format: .RGBA16,
                colorSpace: pqColorSpace,
                options: [:]
            )

        case .png:
            return pngData(from: screenshot.sdrImage ?? screenshot.image)

        case .heic:
            return ciContext.heifRepresentation(
                of: CIImage(cgImage: screenshot.sdrImage ?? screenshot.image),
                format: .RGBA8,
                colorSpace: sRGB,
                options: [:]
            )

        case .jpeg:
            return ciContext.jpegRepresentation(
                of: CIImage(cgImage: screenshot.sdrImage ?? screenshot.image),
                colorSpace: sRGB,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]
            )
        }
    }

    public static func pngData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// "Film - 01-02-03" (or "Film - 02-03" under an hour): the name a frame is saved under.
    public static func baseName(for file: URL, at time: Double) -> String {
        let base = file.deletingPathExtension().lastPathComponent
        let totalSeconds = max(0, Int(time.isFinite ? time : 0))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        let timestamp = hours > 0
            ? String(format: "%d-%02d-%02d", hours, minutes, seconds)
            : String(format: "%02d-%02d", minutes, seconds)
        return "\(base) - \(timestamp)"
    }
}
