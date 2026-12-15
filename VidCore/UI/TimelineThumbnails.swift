import CoreGraphics
import Foundation
import VidCoreEngine

enum TimelineThumbnails {
    /// Opens a separate thumbnail decoder and passes it with a thumbnail-sized capture function.
    nonisolated static func withThumbnailDecoder(
        url: URL, streamIndex: Int, playlistID: String?, allowHDR: Bool = false,
        _ body: (MediaDecoder, (VideoFrame) -> CGImage?) async -> Void
    ) async {
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
        }
        guard !Task.isCancelled,
              let decoder = try? MediaDecoder(url: url, videoStreamIndex: streamIndex, playlistID: playlistID)
        else { return }
        defer { decoder.close() }
        guard let renderer = RenderingEngine() else { return }
        let info = decoder.videoInfo
        let hints = VideoColorHints(info)
        await withTaskCancellationHandler {
            await body(decoder) { frame in
                renderer.captureThumbnail(
                    frame, geometry: info.displayGeometry, hints: hints,
                    isHDR: allowHDR && (frame.isHDR || info.isHDR || info.isDolbyVision),
                    maximumSize: CGSize(width: 256, height: 144)
                )
            }
        } onCancel: {
            decoder.requestDemuxAbort()
        }
    }

    /// Tries the quick preview seek first (350 ms, 96 packets), which runs out on long
    /// GOPs in large remuxes, so a miss falls back to a full seek. A preview seek shows
    /// the keyframe at or before `time`; `accurate` decodes up to `time` itself.
    nonisolated static func thumbnailFrame(
        _ decoder: MediaDecoder, at time: Double, accurate: Bool = false
    ) async -> VideoFrame? {
        if accurate { return try? await decoder.seek(to: time, preview: false) }
        if let frame = try? await decoder.seek(to: time, preview: true) { return frame }
        guard !Task.isCancelled else { return nil }
        return try? await decoder.seek(to: time, preview: false)
    }
}
