#if os(iOS)
import Foundation
import MediaCore
import QuickLook
import UniformTypeIdentifiers
import VidCoreEngine

final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let url = request.fileURL
        let hasScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasScope { url.stopAccessingSecurityScopedResource() }
        }

        // Software-only config: MediaExporter(.copy) probes headers and stream-copies without decoding.
        var softwareOnly = HardwareCodecs()
        softwareOnly.decodeH264 = false
        softwareOnly.decodeHEVC = false
        softwareOnly.decodeVP9 = false
        softwareOnly.decodeAV1 = false
        softwareOnly.decodeProRes = false

        let probedInfo: VideoInfo?
        if let decoder = try? MediaDecoder(url: url, hardware: softwareOnly) {
            probedInfo = decoder.videoInfo
            decoder.close()
        } else {
            probedInfo = nil
        }

        // Only codecs iOS Quick Look can play in MP4; MP4 allows VP9, but AVPlayer plays it audio-only.
        let nativeMP4Codecs: Set<String> = ["h264", "hevc", "av1", "libdav1d", "av01"]
        if PreviewPreferences.videoPreviewsEnabled,
            let codec = probedInfo?.codecName.lowercased(),
            nativeMP4Codecs.contains(codec),
            let mp4URL = try? await Self.remuxPreview(url: url, duration: probedInfo?.duration, hardware: softwareOnly)
        {
            return QLPreviewReply(fileURL: mp4URL)
        }

        // Previews off or codec not playable natively (VP9, MPEG-2, WMV): fall back to an HTML info card.
        let html = Self.makeInfoHTML(url: url, info: probedInfo)
        let reply = QLPreviewReply(dataOfContentType: .html, contentSize: CGSize(width: 400, height: 420)) { _ in
            Data(html.utf8)
        }
        reply.stringEncoding = .utf8
        reply.title = url.lastPathComponent
        return reply
    }

    private static func remuxPreview(url: URL, duration: Double?, hardware: HardwareCodecs) async throws -> URL {
        let previewDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreQLPreview", isDirectory: true)
        try FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true)
        removeOldPreviews(in: previewDir)
        let outputURL = previewDir.appendingPathComponent("\(UUID().uuidString).mp4")

        let fileSize = Double(contentSize(of: url) ?? 0)
        let targetBytes = Double(500 * 1024 * 1024)
        let previewRange: ClosedRange<Double>?
        if fileSize > targetBytes, let duration, duration.isFinite, duration > 0 {
            let bytesPerSecond = fileSize / duration
            let budgetedSeconds = max(15, min(duration, targetBytes / bytesPerSecond))
            previewRange = budgetedSeconds < duration ? 0...budgetedSeconds : nil
        } else if fileSize > targetBytes {
            previewRange = 0...60
        } else {
            previewRange = nil
        }

        var settings = ExportSettings()
        settings.container = .mp4
        settings.videoCodec = .copy
        settings.range = previewRange
        settings.subtitles = .none
        settings.hardware = hardware

        // Try all audio first; fall back to video-only if audio (e.g. TrueHD/DTS) isn't MP4-compatible.
        do {
            settings.audio = .all
            let exporter = MediaExporter(source: url, output: outputURL, settings: settings)
            _ = try await exporter.run { _ in }
        } catch {
            settings.audio = .none
            let exporter = MediaExporter(source: url, output: outputURL, settings: settings)
            _ = try await exporter.run { _ in }
        }
        return outputURL
    }

    /// Previews can overlap in one process, so recent files may still be being written or shown.
    private static func removeOldPreviews(in directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, modified.timeIntervalSinceNow > -3600 { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Totals a disc folder's files (it has no size of its own) so the remux budget applies.
    private static func contentSize(of url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        guard values?.isDirectory == true else { return values?.fileSize.map(Int64.init) }
        guard let files = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return nil }
        var total: Int64 = 0
        for case let file as URL in files {
            let entry = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if entry?.isRegularFile == true { total += Int64(entry?.fileSize ?? 0) }
        }
        return total
    }

    private static func makeInfoHTML(url: URL, info: VideoInfo?) -> String {
        let fileSize = contentSize(of: url)
        var rows: [(String, String)] = []

        if let info {
            let codecLabel = displayCodecName(info.codecName)
            rows.append(("Format", info.containerName))
            if info.width > 0, info.height > 0 {
                let fps = info.frameRate > 0 ? String(format: " · %.2f fps", info.frameRate) : ""
                rows.append(("Video", "\(info.width) × \(info.height) · \(codecLabel)\(fps)"))
            }
            if info.duration.isFinite, info.duration > 0 {
                rows.append(("Duration", formatDuration(info.duration)))
            }
            if !info.audioTracks.isEmpty {
                var parts: [String] = []
                if let codec = info.audioCodecName, !codec.isEmpty { parts.append(codec.uppercased()) }
                if let ch = info.audioChannels, ch > 0 {
                    parts.append(ch == 6 ? "5.1" : ch == 8 ? "7.1" : ch == 2 ? "Stereo" : "\(ch) ch")
                }
                let summary = parts.isEmpty ? "Available" : parts.joined(separator: " · ")
                let text = info.audioTracks.count == 1 ? summary : "\(info.audioTracks.count) tracks (\(summary))"
                rows.append(("Audio", text))
            }
            if !info.subtitleTracks.isEmpty {
                rows.append(("Subtitles", "\(info.subtitleTracks.count) \(info.subtitleTracks.count == 1 ? "track" : "tracks")"))
            }
        } else {
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            rows.append(("Format", isFolder ? "Disc" : url.pathExtension.uppercased()))
        }

        if let fileSize {
            rows.append(("File Size", ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)))
        }

        let rowsHTML = rows.map { label, value in
            "<div class=\"row\"><span class=\"label\">\(escapeHTML(label))</span><span class=\"value\">\(escapeHTML(value))</span></div>"
        }.joined()

        let template = Bundle.main.url(forResource: "PreviewInfo", withExtension: "html")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? "<html><body><div>{{ROWS}}</div></body></html>"

        return template.replacingOccurrences(of: "{{ROWS}}", with: rowsHTML)
    }

    private static func displayCodecName(_ codec: String) -> String {
        switch codec.lowercased() {
        case "libdav1d", "av1", "av01": "AV1"
        case "libvpx-vp9", "vp9": "VP9"
        case "libvpx", "vp8": "VP8"
        case "h264", "avc1": "H.264"
        case "hevc", "h265": "HEVC"
        default: codec.uppercased()
        }
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
#endif
