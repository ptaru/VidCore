import AVFoundation
import SwiftUI
import VidCoreEngine

struct AirPlayDebugMetrics: Sendable {
    let server: AirPlayDiagnostics
    let streamEndpoint: String
    let controlStatus: String
    let currentTime: Double
    let bufferAhead: Double
    let stalls: Int
    let droppedFrames: Int
    let indicatedBitrateMbps: Double
    let observedBitrateMbps: Double
    let lastError: String?
    /// Error-log entries by message and segment; includes recovered errors.
    let loggedErrors: [String: Int]
    let failed: Bool

    @MainActor
    static func capture(
        server: AirPlayDiagnostics,
        streamURL: URL?,
        avPlayer: AVPlayer,
        currentTime: Double
    ) -> AirPlayDebugMetrics {
        let endpoint: String = if let url = streamURL, let host = url.host, let port = url.port {
            "\(host):\(port)"
        } else {
            "—"
        }

        let controlStatus: String = switch avPlayer.timeControlStatus {
        case .playing:
            "Playing"
        case .paused:
            "Paused"
        case .waitingToPlayAtSpecifiedRate:
            if let reason = avPlayer.reasonForWaitingToPlay {
                "Waiting (\(reason.rawValue))"
            } else {
                "Waiting"
            }
        @unknown default:
            "Unknown"
        }

        var bufferAhead = 0.0
        var stalls = 0
        var dropped = 0
        var indicatedMbps = 0.0
        var observedMbps = 0.0
        var lastError: String?
        var loggedErrors: [String: Int] = [:]

        if let item = avPlayer.currentItem {
            let now = item.currentTime().seconds
            if now.isFinite {
                for value in item.loadedTimeRanges {
                    let range = value.timeRangeValue
                    let start = range.start.seconds
                    let end = start + range.duration.seconds
                    if start.isFinite, end.isFinite, now >= start - 0.1, end > now {
                        bufferAhead = max(bufferAhead, end - now)
                    }
                }
            }
            if let events = item.accessLog()?.events {
                for event in events {
                    stalls += max(0, event.numberOfStalls)
                    dropped += max(0, event.numberOfDroppedVideoFrames)
                }
                if let latest = events.last {
                    if latest.indicatedBitrate > 0 {
                        indicatedMbps = latest.indicatedBitrate / 1_000_000
                    }
                    if latest.observedBitrate > 0 {
                        observedMbps = latest.observedBitrate / 1_000_000
                    }
                }
            }
            for event in item.errorLog()?.events ?? [] {
                let segment = event.uri.map { " (\(($0 as NSString).lastPathComponent))" } ?? ""
                loggedErrors["\(event.errorStatusCode): \(event.errorComment ?? event.errorDomain)\(segment)", default: 0] += 1
            }
            if let err = item.error {
                lastError = err.localizedDescription
            } else if let event = item.errorLog()?.events.last {
                let comment = event.errorComment ?? event.errorDomain
                lastError = "\(event.errorStatusCode): \(comment)"
            }
        }

        return AirPlayDebugMetrics(
            server: server,
            streamEndpoint: endpoint,
            controlStatus: controlStatus,
            currentTime: currentTime,
            bufferAhead: bufferAhead,
            stalls: stalls,
            droppedFrames: dropped,
            indicatedBitrateMbps: indicatedMbps,
            observedBitrateMbps: observedMbps,
            lastError: lastError,
            loggedErrors: loggedErrors,
            failed: avPlayer.currentItem?.status == .failed
        )
    }
}

struct AirPlayDebugRows: View {
    let metrics: AirPlayDebugMetrics?

    var body: some View {
        ForEach(AirPlayDebugMetrics.lines(metrics), id: \.label) { line in
            DebugRow(label: line.label, value: line.value, color: line.color)
        }
    }
}

#if os(macOS)
/// Always shown: the preview exists to inspect the stream.
struct AirPlayPreviewDebugOverlay: View {
    let controller: AirPlayController

    var body: some View {
        DebugOverlayCard(title: DebugSection.airPlay.title) {
            AirPlayDebugRows(metrics: controller.debugMetrics)
        }
        .font(.system(size: 10, design: .monospaced))
        .foregroundColor(.white)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}
#endif

extension AirPlayDebugMetrics {
    struct Line {
        let label: String
        let value: String
        var color: Color = .white
    }

    /// What the section shows, also used for its copied report; one line when not streaming.
    static func lines(_ metrics: AirPlayDebugMetrics?) -> [Line] {
        metrics?.lines ?? [Line(label: "Status", value: "Not streaming", color: .secondary)]
    }

    static func reportLines(_ metrics: AirPlayDebugMetrics?) -> [String] {
        lines(metrics).map { "\($0.label): \($0.value)" }
    }

    private var lines: [Line] {
        var lines: [Line] = []
        let info = server.stream
        let active = info.videoVariants.first { $0.id == server.activeVideoID } ?? info.primary
        let audio = server.activeAudioID.flatMap { id in info.audioRenditions.first { $0.id == id } }
        lines.append(Line(
            label: "Delivery",
            value: "HLS · \(info.videoVariants.count) video · \(info.audioRenditions.count) audio variants"))
        lines.append(Line(
            label: "Video",
            value: "\(active.isStreamCopy ? "copy" : "re-encode") · \(active.id) \(active.width)×\(active.height) \(active.videoRange) \(active.codec)",
            color: active.isStreamCopy ? .white : .yellow))
        if let audio {
            lines.append(Line(
                label: "Audio",
                value: "\(audio.isCopy ? "copy" : "re-encode") · \(audio.id) \(audio.codec) \(audio.channelsAttribute)ch",
                color: audio.isCopy ? .white : .yellow))
        } else if !info.audioRenditions.isEmpty {
            lines.append(Line(label: "Audio", value: "not requested yet", color: .secondary))
        }
        lines.append(Line(label: "Endpoint", value: streamEndpoint))
        lines += workLines(info)
        lines.append(Line(label: "AVPlayer", value: "\(controlStatus) · \(String(format: "%.2fs", currentTime))"))
        lines.append(Line(label: "Buffer", value: String(format: "+%.2fs", bufferAhead)))
        lines.append(Line(label: "Playback", value: "stalls \(stalls) · dropped \(droppedFrames)"))
        lines.append(Line(label: "Bitrate", value: Self.bitrateText(observed: observedBitrateMbps, indicated: indicatedBitrateMbps)))
        if let lastError {
            lines.append(Line(label: "Error", value: lastError, color: .red))
        }
        return lines
    }

    /// One line per running rendition: output, ready lead and speed. Idle renditions show
    /// shutdown time: "unused" after a client switch, "client idle" while selected but buffered.
    private func workLines(_ info: AirPlayHLSStreamInfo) -> [Line] {
        let order: [AirPlayRenditionDiagnostics.Kind] = [.video, .audio, .iFrames]
        let running = server.renditions
            .filter { $0.isActive && $0.kind != .subtitles }
            .sorted { (order.firstIndex(of: $0.kind) ?? 0, $0.id) < (order.firstIndex(of: $1.kind) ?? 0, $1.id) }
        guard !running.isEmpty else { return [Line(label: "Work", value: "nothing running", color: .secondary)] }
        return running.map { rendition in
            let segments = rendition.segments
            var parts = [Self.workDescription(rendition, info)]
            let isEncode = switch rendition.kind {
            case .video: info.videoVariants.first { $0.id == rendition.id }?.isStreamCopy == false
            case .audio: info.audioRenditions.first { $0.id == rendition.id }?.isCopy == false
            case .iFrames, .subtitles: false
            }
            let unused = rendition.idleSeconds > 4 && segments.waitingRequests == 0
            if unused, let shutdown = rendition.idleShutdownSeconds {
                // The selected rendition goes quiet too while the client's buffer is full.
                let selected = rendition.id == server.activeVideoID || rendition.id == server.activeAudioID
                parts.append(String(
                    format: "%@ · stops in %.0fs", selected ? "client idle" : "unused",
                    max(0, shutdown - rendition.idleSeconds)))
                return Line(label: rendition.id, value: parts.joined(separator: " · "), color: .secondary)
            }
            if let requested = rendition.lastRequestedIndex {
                let making = segments.currentGeneratingIndex.map { "→\($0 + 1)" } ?? ""
                parts.append(rendition.generatesOnDemand
                    ? "seg \(requested + 1) · on demand"
                    : String(format: "seg %d%@ · +%.0fs ready", requested + 1, making, rendition.readyAheadSeconds))
            }
            if segments.waitingRequests > 0 { parts.append("\(segments.waitingRequests) waiting") }
            var color = Color.white
            if segments.lastSegmentGenMs > 0 {
                let speed = segments.lastSegmentDuration * 1000 / segments.lastSegmentGenMs
                parts.append(String(format: "%.1f× realtime", speed))
                if isEncode, rendition.kind != .iFrames, speed < 1.2 { color = .red }
            }
            if color == .white, rendition.kind != .iFrames, !rendition.generatesOnDemand, rendition.lastRequestedIndex != nil,
               rendition.readyAheadSeconds < 6, segments.waitingRequests > 0 {
                color = .orange
            }
            return Line(label: rendition.id, value: parts.joined(separator: " · "), color: color)
        }
    }

    private static func workDescription(_ rendition: AirPlayRenditionDiagnostics, _ info: AirPlayHLSStreamInfo) -> String {
        switch rendition.kind {
        case .video:
            guard let variant = info.videoVariants.first(where: { $0.id == rendition.id }) else { return "video" }
            let codec = videoCodecName(variant.codec)
            guard !variant.isStreamCopy else { return "copy \(codec)" }
            let engine = rendition.usesHardwareEncoder.map { $0 ? " (hardware)" : " (software)" } ?? ""
            return "encode \(codec) \(variant.height)p\(engine)"
        case .audio:
            guard let audio = info.audioRenditions.first(where: { $0.id == rendition.id }) else { return "audio" }
            let source = audio.sourceCodecName.map(audioCodecName) ?? "source"
            return audio.isCopy ? "copy \(source) \(audio.channelsAttribute)ch"
                : "AAC \(audio.channels)ch ← \(source)"
        case .iFrames:
            return "stills"
        case .subtitles:
            return "WebVTT"
        }
    }

    private static func videoCodecName(_ tag: String) -> String {
        if tag.hasPrefix("avc") { return "H.264" }
        if tag.hasPrefix("dvh") || tag.hasPrefix("dvhe") { return "Dolby Vision" }
        return "HEVC"
    }

    private static func audioCodecName(_ name: String) -> String {
        switch name.lowercased() {
        case "truehd": "TrueHD"
        case "eac3": "E-AC-3"
        case "ac3": "AC-3"
        case "dts": "DTS"
        case "aac": "AAC"
        case "flac": "FLAC"
        case "opus": "Opus"
        case "vorbis": "Vorbis"
        case "mp3": "MP3"
        default: name.uppercased()
        }
    }

    private static func bitrateText(observed: Double, indicated: Double) -> String {
        if observed > 0 { return String(format: "%.1f Mbps observed", observed) }
        if indicated > 0 { return String(format: "%.1f Mbps indicated", indicated) }
        return "—"
    }
}
