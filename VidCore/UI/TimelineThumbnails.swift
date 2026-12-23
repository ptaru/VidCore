import CoreGraphics
import Foundation
import VidCoreEngine

enum TimelineThumbnails {
    nonisolated static func withThumbnailDecoder(
        url: URL, streamIndex: Int, titleID: String?, allowHDR: Bool = false,
        _ body: (MediaDecoder, (VideoFrame) -> CGImage?) async -> Void
    ) async {
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
        }
        guard !Task.isCancelled,
              let decoder = try? MediaDecoder(url: url, videoStreamIndex: streamIndex, titleID: titleID)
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

    /// Preview seek (350 ms, 96 packets) can miss on long GOPs; falls back to full seek, while `accurate`
    /// decodes to `time`.
    nonisolated static func thumbnailFrame(
        _ decoder: MediaDecoder, at time: Double, accurate: Bool = false
    ) async -> VideoFrame? {
        if accurate { return try? await decoder.seek(to: time, preview: false) }
        if let frame = try? await decoder.seek(to: time, preview: true) { return frame }
        guard !Task.isCancelled else { return nil }
        return try? await decoder.seek(to: time, preview: false)
    }
}
