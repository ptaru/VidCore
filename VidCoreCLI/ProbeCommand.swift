import Foundation
import VidCoreEngine

/// `probe`: what the engine reads from a file, as the player and export sheet see it.
enum ProbeCommand {
    static let usage = """
        vidcore-cli probe <file> [options]

        Describes a file's streams, colour, HDR metadata and chapters, and what an export
        of it can produce.

          --json                 Print JSON instead of text.
          --video-stream <n>     Describe this video stream (a stream index) rather than the default.
          --pictures <n>         Decode this many pictures for metadata only pictures carry
                                 (HDR10+, Dolby Vision FEL, active area). Default 30; 0 skips decoding.
        """

    static let flags: Set<String> = ["json"]

    static func run(_ arguments: inout Arguments) async throws -> Int32 {
        let json = arguments.flag("json")
        let videoStream = try arguments.value("video-stream", as: { Int($0) }, expected: "a stream index")
        let pictures = try arguments.value("pictures", as: { Int($0).flatMap { $0 >= 0 ? $0 : nil } },
                                           expected: "a count") ?? MediaExporter.inspectedPictures
        try arguments.finish()
        guard arguments.positional.count == 1 else { throw UsageError("probe takes one file.") }
        let url = URL(fileURLWithPath: arguments.positional[0]).standardizedFileURL

        let report = try await ProbeReport.make(url: url, videoStream: videoStream, pictures: pictures)
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            FileHandle.standardOutput.write(try encoder.encode(report))
            FileHandle.standardOutput.write(Data("\n".utf8))
        } else {
            print(report.text, terminator: "")
        }
        return 0
    }
}

struct ProbeReport: Encodable {
    struct Video: Encodable {
        var streamIndex: Int
        var codec: String
        var title: String?
        var width: Int
        var height: Int
        var displayAspectRatio: Double
        var frameRate: Double
        var bitsPerComponent: Int
        /// The decoder an export uses.
        var decoder: String?
        var hardwareDecoded: Bool
        /// The decoder playback uses, when it differs from an export's (software VP9 exports faster).
        var playbackDecoder: String?
        var playbackHardwareDecoded: Bool?
        var isDefault: Bool
    }

    struct Color: Encodable {
        var primaries: String
        var transfer: String
        var matrix: String
        var range: String
        var hdr: String?
        var dolbyVisionProfile: Int?
        var dolbyVisionCompatibilityID: Int?
        /// nil when unknown: no picture was decoded, or none said.
        var dolbyVisionFEL: Bool?
        var hdr10Plus: Bool?
        var activeAreaMetadata: Bool?
        var masteringDisplayNits: [Double]?
        var maxCLL: Int?
        var maxFALL: Int?
    }

    struct Audio: Encodable {
        var streamIndex: Int
        var codec: String
        var language: String?
        var title: String?
        var channels: Int
        var sampleRate: Int
        var isDefault: Bool
    }

    struct Subtitle: Encodable {
        var streamIndex: Int
        var codec: String
        var language: String?
        var title: String?
        var isBitmap: Bool
        var isDefault: Bool
    }

    struct Chapter: Encodable {
        var start: Double
        var title: String?
    }

    struct DiscTitle: Encodable {
        var id: String
        var duration: Double
        var titleName: String?

        /// Keeps the probe JSON key stable for scripts that read it.
        enum CodingKeys: String, CodingKey { case id, duration, titleName = "playlist" }
    }

    struct Export: Encodable {
        /// Dynamic ranges an HEVC export to MP4 or Matroska can be.
        var dynamicRanges: [String]
        var canExportDolbyVision: Bool
        /// Containers that can hold the video stream copied as it is.
        var copyContainers: [String]
        var reconstruction: String?
    }

    var file: String
    var container: String
    var duration: Double
    var video: Video
    var videoTracks: [Video]
    var color: Color
    var audio: [Audio]
    var subtitles: [Subtitle]
    var chapters: [Chapter]
    var discTitles: [DiscTitle]
    var picturesInspected: Int
    var export: Export

    static func make(url: URL, videoStream: Int?, pictures: Int) async throws -> ProbeReport {
        let decoder: MediaDecoder
        do {
            decoder = try MediaDecoder(url: url, videoStreamIndex: videoStream ?? -1, hardware: .export)
        } catch {
            throw CLIError.failed("Can't open \(url.path): \(error.localizedDescription)")
        }
        defer { decoder.close() }
        if let videoStream, videoStream != decoder.selectedVideoStreamIndex {
            throw CLIError.failed("\(url.lastPathComponent) has no video stream \(videoStream).")
        }
        var source = MediaExporter.source(decoder)
        let traits: PictureTraits? = pictures > 0
            ? try await MediaExporter.inspectPictures(
                of: url, videoStreamIndex: videoStream, hardware: .export, limit: pictures)
            : nil
        // As the export sheet does after playback: HDR10+ is known once pictures were seen.
        if let traits { source.hasHDR10Plus = traits.hasHDR10Plus }

        let info = decoder.videoInfo
        let defaultStream = decoder.selectedVideoStreamIndex
        func video(_ track: VideoTrackInfo) -> Video {
            Video(streamIndex: track.streamIndex, codec: track.codecName, title: track.title,
                  width: track.width, height: track.height,
                  displayAspectRatio: track.streamIndex == defaultStream ? info.displayAspectRatio : 0,
                  frameRate: track.streamIndex == defaultStream ? info.frameRate : 0,
                  bitsPerComponent: track.streamIndex == defaultStream ? info.bitsPerComponent : 0,
                  decoder: track.streamIndex == defaultStream ? info.decoderName : nil,
                  hardwareDecoded: track.streamIndex == defaultStream && info.isHardwareAccelerated,
                  isDefault: track.streamIndex == defaultStream)
        }
        let selected = info.videoTracks.first { $0.streamIndex == defaultStream }
        let mainVideo = selected.map(video) ?? Video(
            streamIndex: defaultStream, codec: info.codecName, title: nil, width: info.width, height: info.height,
            displayAspectRatio: info.displayAspectRatio, frameRate: info.frameRate,
            bitsPerComponent: info.bitsPerComponent, decoder: info.decoderName,
            hardwareDecoded: info.isHardwareAccelerated, isDefault: true)
        var main = mainVideo
        // Playback allows hardware decoders that exports leave off: open it as playback would.
        if HardwareCodecs() != .export, !info.isHardwareAccelerated,
            let playback = try? MediaDecoder(url: url, videoStreamIndex: defaultStream, hardware: HardwareCodecs()) {
            let playbackInfo = playback.videoInfo
            playback.close()
            if playbackInfo.decoderName != info.decoderName
                || playbackInfo.isHardwareAccelerated != info.isHardwareAccelerated {
                main.playbackDecoder = playbackInfo.decoderName
                main.playbackHardwareDecoded = playbackInfo.isHardwareAccelerated
            }
        }

        let hdr: String? = if source.isDolbyVision {
            "Dolby Vision"
        } else if traits?.hasHDR10Plus == true {
            "HDR10+"
        } else if source.isPQ {
            "HDR10"
        } else if source.isHLG {
            "HLG"
        } else {
            nil
        }
        let mastering: [Double]? = source.masteringDisplayMaxLuminance > 0
            ? [source.masteringDisplayMinLuminance, source.masteringDisplayMaxLuminance] : nil
        let color = Color(
            primaries: info.colorPrimariesName, transfer: info.transferFunctionName,
            matrix: info.colorSpaceName, range: info.colorRangeName, hdr: hdr,
            dolbyVisionProfile: source.doviProfile, dolbyVisionCompatibilityID: source.doviCompatibilityID,
            dolbyVisionFEL: traits?.dolbyVisionFEL, hdr10Plus: traits?.hasHDR10Plus,
            activeAreaMetadata: traits?.hasActiveArea,
            masteringDisplayNits: mastering,
            maxCLL: source.maxContentLightLevel > 0 ? source.maxContentLightLevel : nil,
            maxFALL: source.maxFrameAverageLightLevel > 0 ? source.maxFrameAverageLightLevel : nil)

        var hevc = ExportSettings()
        hevc.videoCodec = .hevc
        hevc.container = .mp4
        let export = Export(
            dynamicRanges: hevc.dynamicRanges(for: source).map(\.rawValue),
            canExportDolbyVision: source.canExportDolbyVision,
            copyContainers: [ExportContainer.mp4, .mov, .mkv]
                .filter { $0.holds(codecNamed: source.videoCodecName) }.map(\.rawValue),
            reconstruction: source.reconstructionNote(
                color: hevc.color(for: source), hasFullEnhancementLayer: traits?.dolbyVisionFEL))

        let embedded = { (url: URL?) in url == nil }
        return ProbeReport(
            file: url.path,
            container: info.containerName,
            duration: info.duration,
            video: main,
            videoTracks: info.videoTracks.map(video),
            color: color,
            audio: info.audioTracks.filter { embedded($0.sourceURL) }.map {
                Audio(streamIndex: $0.streamIndex, codec: $0.codecName, language: $0.language, title: $0.title,
                      channels: $0.channels, sampleRate: $0.sampleRate, isDefault: $0.isDefault)
            },
            subtitles: info.subtitleTracks.filter { embedded($0.sourceURL) }.map {
                Subtitle(streamIndex: $0.streamIndex, codec: $0.codecName, language: $0.language, title: $0.title,
                         isBitmap: $0.isBitmap, isDefault: $0.isDefault)
            },
            chapters: decoder.chapters.map { Chapter(start: $0.startTime, title: $0.title) },
            discTitles: decoder.discTitles.map {
                DiscTitle(id: $0.id, duration: $0.duration, titleName: $0.titleName)
            },
            picturesInspected: traits?.pictures ?? 0,
            export: export)
    }

    var text: String {
        var lines: [String] = []
        func line(_ label: String, _ value: String) { lines.append("\(label.padding(toLength: 14, withPad: " ", startingAt: 0))\(value)") }
        line("File", file)
        line("Container", "\(container), \(Format.duration(duration))")
        let fps = video.frameRate > 0 ? String(format: " @ %.3f fps", video.frameRate) : ""
        let bits = video.bitsPerComponent > 0 ? ", \(video.bitsPerComponent)-bit" : ""
        line("Video", "#\(video.streamIndex) \(video.codec) \(video.width)×\(video.height)\(fps)\(bits)")
        if let decoder = video.decoder {
            let export = "\(decoder)\(video.hardwareDecoded ? " (hardware)" : "")"
            if let playback = video.playbackDecoder {
                line("Decoder", "\(playback)\(video.playbackHardwareDecoded == true ? " (hardware)" : "") for playback")
                line("", "\(export) for export")
            } else {
                line("Decoder", export)
            }
        }
        for other in videoTracks where !other.isDefault {
            line("", "#\(other.streamIndex) \(other.codec) \(other.width)×\(other.height)\(other.title.map { " “\($0)”" } ?? "")")
        }
        line("Colour", "\(color.primaries) / \(color.transfer) / \(color.matrix), \(color.range) range")
        if let hdr = color.hdr {
            var parts = [hdr]
            if let profile = color.dolbyVisionProfile {
                parts.append("profile \(profile)" + (color.dolbyVisionCompatibilityID.map { ".\($0)" } ?? ""))
            }
            if let fel = color.dolbyVisionFEL { parts.append(fel ? "FEL" : "MEL") }
            if color.hdr10Plus == true, hdr != "HDR10+" { parts.append("HDR10+") }
            if color.activeAreaMetadata == true { parts.append("active area metadata") }
            line("HDR", parts.joined(separator: ", "))
        }
        if let mastering = color.masteringDisplayNits {
            line("Mastering", String(format: "%.4g–%.0f nits", mastering[0], mastering[1]))
        }
        if color.maxCLL != nil || color.maxFALL != nil {
            line("Light level", "MaxCLL \(color.maxCLL ?? 0), MaxFALL \(color.maxFALL ?? 0)")
        }
        for (index, track) in audio.enumerated() {
            let name = [track.language, track.title.map { "“\($0)”" }].compactMap { $0 }.joined(separator: " ")
            line(index == 0 ? "Audio" : "", "#\(track.streamIndex) \(track.codec) \(track.channels) ch \(track.sampleRate) Hz"
                 + (name.isEmpty ? "" : " \(name)") + (track.isDefault ? " (default)" : ""))
        }
        for (index, track) in subtitles.enumerated() {
            let name = [track.language, track.title.map { "“\($0)”" }].compactMap { $0 }.joined(separator: " ")
            line(index == 0 ? "Subtitles" : "", "#\(track.streamIndex) \(track.codec)"
                 + (name.isEmpty ? "" : " \(name)") + (track.isDefault ? " (default)" : ""))
        }
        if !chapters.isEmpty { line("Chapters", "\(chapters.count)") }
        if !discTitles.isEmpty { line("Disc titles", "\(discTitles.count)") }
        line("Export", "HDR as " + (export.dynamicRanges.isEmpty ? "SDR only" : export.dynamicRanges.joined(separator: ", "))
             + "; copy into " + (export.copyContainers.isEmpty ? "none" : export.copyContainers.joined(separator: ", ")))
        if let note = export.reconstruction { line("", note) }
        if picturesInspected == 0 { line("", "No pictures decoded: HDR10+ and FEL are unknown.") }
        return lines.joined(separator: "\n") + "\n"
    }
}

enum Format {
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "unknown length" }
        let total = Int(seconds.rounded(.down))
        let fraction = Int((seconds - Double(total)) * 1000)
        return String(format: "%d:%02d:%02d.%03d", total / 3600, total / 60 % 60, total % 60, fraction)
    }
}
