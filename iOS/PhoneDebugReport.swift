import Foundation
import VidCoreEngine

/// Point-in-time diagnostic snapshot for phone debug reports.
struct PhoneDebugSnapshot: Sendable {
    let frame: VideoFrame?
    let videoInfo: VideoInfo?
    let debugStats: PlayerDebugStats?
    let selectedAudioTrackIndex: Int
    let selectedSubtitleTrackIndex: Int
    let playbackRate: Double
    let currentTime: Double
    let sourceURL: URL?
    let airPlay: AirPlayDebugMetrics?

    /// - Parameters:
    ///   - airPlay: Stream diagnostics while streaming, otherwise nil.
    ///   - currentTime: Replacement time (e.g. AirPlay receiver's); nil uses the player's.
    @MainActor
    init(
        player: MediaPlayer,
        airPlay: AirPlayDebugMetrics? = nil,
        currentTime: Double? = nil
    ) {
        sourceURL = player.sourceURL
        self.airPlay = airPlay
        frame = player.currentFrame ?? player.renderer?.thumbnailFrame
        videoInfo = player.videoInfo
        debugStats = player.debugStats
        selectedAudioTrackIndex = player.selectedAudioTrackIndex
        selectedSubtitleTrackIndex = player.selectedSubtitleTrackIndex
        playbackRate = player.playbackRate
        self.currentTime = currentTime ?? player.currentTime
    }

    @MainActor
    init(session: PhoneSession) {
        let player = session.player
        let airPlayActive = session.airPlay.isActive
        self.init(
            player: player,
            airPlay: session.airPlay.debugMetrics,
            currentTime: airPlayActive ? session.airPlay.currentTime : player.currentTime
        )
    }

    func reportText(for section: DebugSection) -> String {
        PhoneDebugReport.reportText(for: section, snapshot: self)
    }

    func reportText(for sections: [DebugSection]) -> String {
        PhoneDebugReport.reportText(for: sections, snapshot: self)
    }

    func allReportText(airPlayActive: Bool) -> String {
        PhoneDebugReport.allReportText(snapshot: self, airPlayActive: airPlayActive)
    }
}

/// Plain-text phone debug reports, mirroring Mac `DebugSnapshot.reportText(for:)` output.
enum PhoneDebugReport {
    /// Sections for the current state; AirPlay is listed only while streaming.
    static func sections(airPlayActive: Bool) -> [DebugSection] {
        DebugSection.allCases.filter { $0 != .airPlay || airPlayActive }
    }

    static func reportText(for section: DebugSection, snapshot: PhoneDebugSnapshot) -> String {
        var lines = [
            snapshot.sourceURL.map { "\(section.title) — \($0.lastPathComponent)" } ?? section.title
        ]
        let info = snapshot.videoInfo
        let stats = snapshot.debugStats
        switch section {
        case .pipeline:
            if let info {
                lines.append("Container: \(info.containerName)  Codec: \(info.codecName.uppercased())  \(info.isHardwareAccelerated ? "HW" : "SW")")
            }
            if let stats {
                lines.append("Decoder: \(stats.decoderName)")
                if !stats.renderPath.isEmpty { lines.append("Render Path: \(stats.renderPath)") }
                let video = stats.videoPresentation
                if !video.enhancement.isEmpty { lines.append("VideoToolbox: \(video.enhancement)") }
                if !video.processingChain.isEmpty { lines.append("Processing: \(video.processingChain)") }
                if video.renderGPUMilliseconds > 0 {
                    let passes = video.passTimings.map { String(format: "%@ %.2f", $0.name, $0.milliseconds) }
                    lines.append(String(format: "GPU Time: %.2f ms", video.renderGPUMilliseconds)
                        + (passes.isEmpty ? "" : " (\(passes.joined(separator: ", ")))"))
                }
                if let peak = video.measuredPeakNits {
                    lines.append(String(format: "Measured Peak: %.0f nits", peak))
                }
                if stats.displayPeakNits > 0 {
                    lines.append(String(format: "Display Peak: %.0f nits", stats.displayPeakNits))
                }
                lines.append("Queues: packets \(stats.packetQueueCount)/\(stats.packetQueueMax) frames \(stats.frameQueueCount)/\(stats.frameQueueMax)  Dropped: \(stats.droppedFrames)")
            }
            if let frame = snapshot.frame {
                lines.append(String(
                    format: "PTS: %.3fs  Clock: %.3fs  Rate: %.2fx",
                    frame.presentationTime, snapshot.currentTime, snapshot.playbackRate))
            }
        case .video:
            if let info {
                lines.append(String(format: "Video: %dx%d @ %.3f fps", info.width, info.height, info.frameRate))
                lines.append("Color: transfer=\(info.transferFunctionName)(\(info.colorTransfer)) primaries=\(info.colorPrimariesName)(\(info.colorPrimaries)) matrix=\(info.colorSpaceName)(\(info.colorSpace)) range=\(info.colorRangeName)(\(info.colorRange)) \(info.bitsPerComponent)-bit")
                if let dovi = info.doviProfile, info.isDolbyVision {
                    lines.append("Dolby Vision: Profile \(dovi)")
                }
            }
            if let video = stats?.videoPresentation {
                var scan = "Scan: field order=\(video.fieldOrder) interlaced=\(video.isInterlaced) deinterlace=\(video.deinterlaceMode.rawValue)"
                if video.isSoftTelecine { scan += " soft-telecine" }
                if video.isHardTelecine { scan += " hard-telecine" }
                if let combing = video.combingAverage {
                    scan += String(format: " combing=%.2f%%", combing * 100)
                }
                lines.append(scan)
            }
        case .audio:
            if let stats { lines.append("Audio backend: \(stats.audioBackend)") }
            if let info {
                for (index, track) in info.audioTracks.enumerated() {
                    lines.append("Audio \(index + 1)\(index == snapshot.selectedAudioTrackIndex ? " *" : ""): \(track.displayName)")
                }
                for (index, track) in info.subtitleTracks.enumerated() {
                    lines.append("Subtitle \(index + 1)\(index == snapshot.selectedSubtitleTrackIndex ? " *" : ""): \(track.detailedName)")
                }
            }
        case .airPlay:
            lines += AirPlayDebugMetrics.reportLines(snapshot.airPlay)
        }
        return lines.joined(separator: "\n")
    }

    static func reportText(for sections: [DebugSection], snapshot: PhoneDebugSnapshot) -> String {
        sections
            .map { reportText(for: $0, snapshot: snapshot) }
            .joined(separator: "\n\n")
    }

    static func allReportText(snapshot: PhoneDebugSnapshot, airPlayActive: Bool) -> String {
        reportText(for: sections(airPlayActive: airPlayActive), snapshot: snapshot)
    }
}
