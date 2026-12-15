import CoreGraphics
import Foundation

extension LibASSRenderer: @unchecked Sendable {} // All libass state is confined to its render queue.

actor SubtitleTrackDecoder {
    nonisolated let renderer: LibASSRenderer?
    private let decoder: FFmpegDecoder
    private let track: SubtitleTrackInfo

    init(
        track: SubtitleTrackInfo, config configuration: DecoderConfiguration, videoInfo: VideoInfo,
        fonts: [FFmpegFontAttachment] = [], renderStyledText: Bool = false
    ) throws {
        var config = configuration.values
        config["width"] = videoInfo.width
        config["height"] = videoInfo.height
        let decoder = try FFmpegDecoder(demuxerConfig: config)
        self.decoder = decoder
        self.track = track

        if !track.isBitmap, renderStyledText || track.codecName == "ass" || track.codecName == "ssa",
            let renderer = LibASSRenderer(fontAttachments: fonts),
            let header = (config["subtitleExtradata"] as? Data)
                .flatMap({ String(data: $0, encoding: .utf8) })
                .flatMap({ $0.contains("[Script Info]") ? $0 : nil }) ?? decoder.subtitleHeader()
        {
            self.renderer = renderer
            renderer.configure(withHeader: header)
        } else {
            self.renderer = nil
        }
    }

    func reset() {
        decoder.flushCodecBuffers()
        renderer?.flush()
    }

    func decode(_ packet: FFmpegDemuxerPacket) -> SubtitleFrame? {
        decodeWithText(packet).frame
    }

    /// Frame to show plus a text track's cue text (AirPlay WebVTT even when libass renders the frame).
    func decodeWithText(_ packet: FFmpegDemuxerPacket) -> (frame: SubtitleFrame?, text: SubtitleTextCue?) {
        guard let frame = decoder.decodeSubtitlePacket(packet) else { return (nil, nil) }
        return (makeFrame(frame), SubtitleTextCue(packet: packet, frame: frame))
    }

    private func makeFrame(_ frame: FFmpegSubtitleFrame) -> SubtitleFrame? {
        let content: SubtitleContent
        if let text = frame.text {
            if frame.isASS, let renderer {
                renderer.processPacket(
                    Data(text.utf8), pts: frame.startTime, duration: frame.endTime - frame.startTime)
                return nil
            }

            if frame.isASS {
                let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
                let dialogue = fields.count == 9 ? String(fields[8]) : text
                content = .text(dialogue
                    .replacingOccurrences(of: #"\{\\[^}]*\}"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\h", with: "\u{00a0}"))
            } else {
                content = .text(text)
            }
        } else {
            content = .bitmaps((frame.bitmaps ?? []).map {
                SubtitleBitmap(
                    data: $0.data, width: Int($0.width), height: Int($0.height),
                    rect: CGRect(x: $0.normalizedX, y: $0.normalizedY,
                                 width: $0.normalizedWidth, height: $0.normalizedHeight))
            })
        }
        return SubtitleFrame(
            content: content, startTime: frame.startTime, endTime: frame.endTime,
            streamIndex: track.streamIndex)
    }
}
