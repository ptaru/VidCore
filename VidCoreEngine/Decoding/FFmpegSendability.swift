import AVFoundation
import Foundation

// Sendable conformances for Obj-C++ engine types Swift passes between actors. Value-like
// objects are filled in the .mm files before being returned and never mutated afterwards.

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

/// A decoder configuration crossing actors: a property list of NSNumber, NSString and
/// NSData values from the demuxer. Adjust `values` before wrapping; nothing mutates them later.
struct DecoderConfiguration: @unchecked Sendable {
    let values: [String: Any]

    init(_ values: [String: Any]) { self.values = values }
}

/// After setup reads its metadata, the demuxer is used only through `DemuxerActor`
/// (and `ExternalAudioSource`'s own actor).
extension FFmpegDemuxer: @unchecked Sendable {}
/// After setup reads its video info, a decoder is used only through its `DecoderActor` or
/// `SubtitleTrackDecoder`.
extension FFmpegDecoder: @unchecked Sendable {}
