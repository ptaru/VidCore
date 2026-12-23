import AVFoundation
import Foundation

// Sendable conformances for engine Obj-C++ types filled before return and never mutated afterwards.

extension FFmpegFrame: @unchecked Sendable {}
/// Pixel buffers are IOSurface-backed and not written after decode.
extension FFmpegVideoFrame: @unchecked Sendable {}
/// Its PCM buffer is handed to one renderer.
extension FFmpegAudioFrame: @unchecked Sendable {}
extension FFmpegSubtitleFrame: @unchecked Sendable {}
extension FFmpegSubtitleBitmap: @unchecked Sendable {}
extension FFmpegVideoInfo: @unchecked Sendable {}
extension FFmpegDoViMetadata: @unchecked Sendable {}
extension FFmpegDemuxerVideoInfo: @unchecked Sendable {}
extension FFmpegVideoTrackInfo: @unchecked Sendable {}
extension FFmpegAudioTrackInfo: @unchecked Sendable {}
extension FFmpegSubtitleTrackInfo: @unchecked Sendable {}
extension FFmpegChapterInfo: @unchecked Sendable {}
extension FFmpegFontAttachment: @unchecked Sendable {}
extension FFmpegSpdifBurst: @unchecked Sendable {}
/// A demuxed packet owns its data and is not mutated after demuxing.
extension FFmpegDemuxerPacket: @unchecked Sendable {}

/// Property-list decoder config; adjust `values` before wrapping, never mutated afterwards.
struct DecoderConfiguration: @unchecked Sendable {
    let values: [String: Any]

    init(_ values: [String: Any]) { self.values = values }
}

/// After setup metadata reads, used only via `DemuxerActor` (and `ExternalAudioSource`'s actor).
extension FFmpegDemuxer: @unchecked Sendable {}
/// After setup video-info read, used only via `DecoderActor` or `SubtitleTrackDecoder`.
extension FFmpegDecoder: @unchecked Sendable {}
