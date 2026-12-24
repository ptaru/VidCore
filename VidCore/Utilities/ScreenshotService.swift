import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VidCoreEngine

enum ScreenshotService {
    static func encode(_ screenshot: CapturedScreenshot, as format: ScreenshotFormat) -> Data? {
        ScreenshotEncoder.encode(screenshot, as: format)
    }

    @MainActor
    static func saveScreenshot(_ screenshot: CapturedScreenshot, suggestedBaseName: String) {
        let formats = ScreenshotFormat.formats(forHDR: screenshot.isHDR)
        let initialFormat = ScreenshotFormat.preferred(forHDR: screenshot.isHDR)

        let panel = NSSavePanel()
        panel.title = "Save Screenshot"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [initialFormat.utType]
        panel.nameFieldStringValue = "\(suggestedBaseName).\(initialFormat.fileExtension)"

        let accessory = SaveFormatAccessoryController(
            panel: panel, formats: formats, selectedFormat: initialFormat, isHDR: screenshot.isHDR
        )
        panel.accessoryView = accessory.view

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let selected = accessory.selectedFormat
        selected.saveAsPreferred(forHDR: screenshot.isHDR)
        do {
            guard let data = encode(screenshot, as: selected) else { throw CocoaError(.fileWriteUnknown) }
            try data.write(to: url, options: .atomic)
        } catch {
            let alert = NSAlert()
            alert.messageText = "The Screenshot Couldn’t Be Saved"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @MainActor
    static func copyScreenshot(_ screenshot: CapturedScreenshot) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let pngFormat: ScreenshotFormat = screenshot.isHDR ? .pngHDR : .png
        if let png = encode(screenshot, as: pngFormat) {
            pasteboard.setData(png, forType: .png)
        }
        let fallbackImage = screenshot.sdrImage ?? screenshot.image
        let nsImage = NSImage(
            cgImage: fallbackImage,
            size: NSSize(width: fallbackImage.width, height: fallbackImage.height)
        )
        if let tiff = nsImage.tiffRepresentation {
            pasteboard.setData(tiff, forType: .tiff)
        }
    }

    static func debugSummary(
        for screenshot: CapturedScreenshot,
        videoInfo: VideoInfo?,
        renderPath: String,
        displayPeakNits: Float,
        pts: Double,
        format: ScreenshotFormat,
        outputURL: URL
    ) -> String {
        var lines: [String] = []
        lines.append("Screenshot: \(outputURL.path)")
        lines.append(String(format: "PTS: %.3fs  Resolution: %dx%d  Format: %@", pts, screenshot.image.width, screenshot.image.height, format.displayLabel(forHDR: screenshot.isHDR)))
        if let csName = screenshot.image.colorSpace?.name as String? {
            lines.append("Image ColorSpace: \(csName)")
        }
        if !renderPath.isEmpty {
            lines.append("Render Path: \(renderPath)")
        }
        if let info = videoInfo {
            lines.append("Source Color: transfer=\(info.transferFunctionName)(\(info.colorTransfer)) primaries=\(info.colorPrimariesName)(\(info.colorPrimaries)) matrix=\(info.colorSpaceName)(\(info.colorSpace)) range=\(info.colorRangeName)(\(info.colorRange)) \(info.bitsPerComponent)-bit")
            if let dovi = info.doviProfile, info.isDolbyVision {
                lines.append("Dolby Vision: Profile \(dovi)")
            }
            if info.isHDR || info.isDolbyVision {
                var hdrParts: [String] = []
                if let maxCLL = info.maxContentLightLevel { hdrParts.append("MaxCLL=\(maxCLL)") }
                if let maxFALL = info.maxFrameAverageLightLevel { hdrParts.append("MaxFALL=\(maxFALL)") }
                if let mdMin = info.masteringDisplayMinLuminance, let mdMax = info.masteringDisplayMaxLuminance {
                    hdrParts.append(String(format: "Mastering=[%.4f, %.0f]", mdMin, mdMax))
                }
                hdrParts.append(String(format: "ContentPeak=%.0f", info.contentPeakNits))
                if displayPeakNits > 0 {
                    hdrParts.append(String(format: "DisplayPeak=%.0f", displayPeakNits))
                }
                lines.append("HDR Metadata (nits): " + hdrParts.joined(separator: "  "))
            }
        }
        if screenshot.isHDR, let hdrStats = hdrLuminanceStats(from: screenshot.image) {
            lines.append(hdrStats)
        }
        if let sdrImage = screenshot.sdrImage ?? (screenshot.isHDR ? nil : screenshot.image),
           let sdrStats = sdrLuminanceStats(from: sdrImage) {
            lines.append(sdrStats)
        }
        return lines.joined(separator: "\n")
    }

    private static func hdrLuminanceStats(from image: CGImage) -> String? {
        guard image.bitsPerComponent == 16,
              image.bitsPerPixel == 64,
              let data = image.dataProvider?.data as Data?
        else { return nil }

        let width = image.width
        let height = image.height
        let bytesPerRow = image.bytesPerRow
        guard width > 0, height > 0 else { return nil }

        var lumas: [Float] = []
        lumas.reserveCapacity((width / 4 + 1) * (height / 4 + 1))
        var sumR: Double = 0, sumG: Double = 0, sumB: Double = 0

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for y in stride(from: 0, to: height, by: 4) {
                let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                for x in stride(from: 0, to: width, by: 4) {
                    let i = x * 4
                    let r = floatFromBinary16(rowPtr[i]) * 100.0
                    let g = floatFromBinary16(rowPtr[i + 1]) * 100.0
                    let b = floatFromBinary16(rowPtr[i + 2]) * 100.0
                    // Display P3 linear luminance in nits (1.0 = 100 nits)
                    let yNits = 0.22897 * r + 0.69174 * g + 0.07929 * b
                    lumas.append(yNits)
                    sumR += Double(r)
                    sumG += Double(g)
                    sumB += Double(b)
                }
            }
        }
        guard !lumas.isEmpty else { return nil }
        lumas.sort()
        let n = lumas.count
        let meanY = lumas.reduce(0.0) { $0 + Double($1) } / Double(n)
        let p10 = lumas[Int(Double(n) * 0.10)]
        let p50 = lumas[Int(Double(n) * 0.50)]
        let p90 = lumas[Int(Double(n) * 0.90)]
        let p99 = lumas[min(n - 1, Int(Double(n) * 0.99))]
        let maxY = lumas[n - 1]
        let pctLe1 = Double(lumas.filter { $0 <= 1.0 }.count) / Double(n) * 100.0
        let pctGt100 = Double(lumas.filter { $0 > 100.0 }.count) / Double(n) * 100.0
        let meanR = sumR / Double(n), meanG = sumG / Double(n), meanB = sumB / Double(n)

        return String(
            format: "HDR Luma (nits): mean=%.3f  p10=%.3f  p50=%.3f  p90=%.3f  p99=%.3f  max=%.2f  <=1nit=%.1f%%  >100nit=%.1f%%  RGB=(%.3f, %.3f, %.3f)",
            meanY, p10, p50, p90, p99, maxY, pctLe1, pctGt100, meanR, meanG, meanB
        )
    }

    // HDR screenshots store IEEE 754 binary16, including on Intel Macs.
    private static func floatFromBinary16(_ bits: UInt16) -> Float {
        let word = UInt32(bits)
        let sign = (word & 0x8000) << 16
        let exponent = (word >> 10) & 0x1F
        let fraction = word & 0x03FF

        switch exponent {
        case 0:
            let magnitude = Float(fraction) * 0x1p-24
            return Float(bitPattern: sign | magnitude.bitPattern)
        case 0x1F:
            return Float(bitPattern: sign | 0x7F80_0000 | (fraction << 13))
        default:
            return Float(bitPattern: sign | ((exponent + 112) << 23) | (fraction << 13))
        }
    }

    private static func sdrLuminanceStats(from image: CGImage) -> String? {
        guard image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              let data = image.dataProvider?.data as Data?
        else { return nil }

        let width = image.width
        let height = image.height
        let bytesPerRow = image.bytesPerRow
        guard width > 0, height > 0 else { return nil }

        var lumas: [Double] = []
        lumas.reserveCapacity((width / 4 + 1) * (height / 4 + 1))
        var sumR: Double = 0, sumG: Double = 0, sumB: Double = 0

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for y in stride(from: 0, to: height, by: 4) {
                let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in stride(from: 0, to: width, by: 4) {
                    let i = x * 4
                    // bgra8Unorm (noneSkipFirst | byteOrder32Little) -> [B, G, R, A]
                    let b = Double(rowPtr[i])
                    let g = Double(rowPtr[i + 1])
                    let r = Double(rowPtr[i + 2])
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    lumas.append(luma)
                    sumR += r
                    sumG += g
                    sumB += b
                }
            }
        }
        guard !lumas.isEmpty else { return nil }
        lumas.sort()
        let n = lumas.count
        let meanY = lumas.reduce(0.0, +) / Double(n)
        let p10 = lumas[Int(Double(n) * 0.10)]
        let p50 = lumas[Int(Double(n) * 0.50)]
        let p90 = lumas[Int(Double(n) * 0.90)]
        let maxY = lumas[n - 1]
        let pctLe16 = Double(lumas.filter { $0 <= 16.0 }.count) / Double(n) * 100.0
        let meanR = sumR / Double(n), meanG = sumG / Double(n), meanB = sumB / Double(n)

        return String(
            format: "SDR Luma (0-255): mean=%.2f  p10=%.1f  p50=%.1f  p90=%.1f  max=%.1f  <=16=%.1f%%  RGB=(%.1f, %.1f, %.1f)",
            meanY, p10, p50, p90, maxY, pctLe16, meanR, meanG, meanB
        )
    }
}

@MainActor
private final class SaveFormatAccessoryController: NSObject {
    private weak var panel: NSSavePanel?
    private let formats: [ScreenshotFormat]
    private(set) var selectedFormat: ScreenshotFormat
    let view: NSView

    init(
        panel: NSSavePanel,
        formats: [ScreenshotFormat],
        selectedFormat: ScreenshotFormat,
        isHDR: Bool
    ) {
        self.panel = panel
        self.formats = formats
        self.selectedFormat = selectedFormat

        let label = NSTextField(labelWithString: "Format:")
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for format in formats {
            popup.addItem(withTitle: format.displayLabel(forHDR: isHDR))
        }
        if let index = formats.firstIndex(of: selectedFormat) {
            popup.selectItem(at: index)
        }

        let stack = NSStackView(views: [label, popup])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 40))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        self.view = container

        super.init()
        popup.target = self
        popup.action = #selector(formatChanged(_:))
    }

    @objc private func formatChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard formats.indices.contains(index), let panel else { return }
        selectedFormat = formats[index]
        panel.allowedContentTypes = [selectedFormat.utType]

        let currentName = panel.nameFieldStringValue
        let base = (currentName as NSString).deletingPathExtension
        let stem = base.isEmpty ? "Screenshot" : base
        panel.nameFieldStringValue = "\(stem).\(selectedFormat.fileExtension)"
    }
}
