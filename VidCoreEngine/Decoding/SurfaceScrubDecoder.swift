import CoreVideo
import Foundation
import VideoToolbox

/// Driven by one preview task after playback stops; decoder actors still own FFmpeg.
/// Downscaling runs on `scaler`, a separate actor, so one batch shrinks while the next decodes.
actor SurfaceScrubDecoder {
    private let media: MediaDecoder
    private let video: DecoderActor
    nonisolated let scaler = SurfacePreviewScaler()

    init?(_ media: MediaDecoder) {
        guard let video = media.videoDecoderActor else { return nil }
        self.media = media
        self.video = video
    }

    struct Batch: Sendable {
        var frames: [VideoFrame]
        let ended: Bool
    }

    func read(seekingTo seek: Double?, historyFloor: Double? = nil) async throws -> Batch {
        var batch = try await decode(seekingTo: seek, historyFloor: historyFloor)
        batch.frames = try await scaler.preview(batch.frames)
        return batch
    }

    /// Bounded work between direction/cancellation checks. Pictures keep decoded size; pass
    /// them through `scaler` before retaining. Never adopt this video-only decoder position
    /// for playback, even if the picture is exact.
    func decode(seekingTo seek: Double?, historyFloor: Double? = nil, batchSize: Int = 6) async throws -> Batch {
        try Task.checkCancellation()
        var packets: [FFmpegDemuxerPacket] = []
        if let seek {
            media.demuxerActor.setSeekTimeout(0.25)
            defer { media.demuxerActor.setSeekTimeout(0) }
            await video.flushCodecBuffers()
            guard let anchor = try await media.scrubAnchor(at: seek) else {
                return Batch(frames: [], ended: true)
            }
            packets.append(anchor)
        }
        try Task.checkCancellation()
        let batch = try await media.demuxerActor.demuxPacketBatch(
            maxCount: historyFloor == nil ? batchSize : 16, videoOnly: true, skipAudio: true
        )
        packets.append(contentsOf: batch.packets.filter(\.isVideo))
        var decoded = packets.isEmpty ? [] : await video.decodeVideoPackets(packets) ?? []
        if batch.reachedEOF {
            await video.flushMediaDecoder()
            while let frame = await video.drainVideoFrame() {
                try Task.checkCancellation()
                decoded.append(frame)
            }
        }
        var frames: [VideoFrame] = []
        for picture in decoded where picture.presentationTime.isFinite {
            if let historyFloor, picture.presentationTime < historyFloor - 0.002 { continue }
            frames.append(media.makeVideoFrame(picture))
        }
        return Batch(frames: frames, ended: batch.reachedEOF)
    }
}

/// Only this actor uses the transfer session and pool; it touches no decoder state, so it
/// can run alongside `SurfaceScrubDecoder`.
actor SurfacePreviewScaler {
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var format: OSType?
    private var sourceWidth = 0
    private var sourceHeight = 0
    private var scalingFailed = false

    func preview(_ frames: [VideoFrame]) throws -> [VideoFrame] {
        try frames.map { frame in
            try Task.checkCancellation()
            return preview(frame)
        }
    }

    // A 4K P010 picture is ~24 MiB; retain a pair of GOPs at preview resolution without
    // keeping original decoder surfaces alive.
    private func preview(_ frame: VideoFrame) -> VideoFrame {
        let input = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(input)
        let height = CVPixelBufferGetHeight(input)
        let type = CVPixelBufferGetPixelFormatType(input)
        guard !scalingFailed, frame.enhancement == nil,
            frame.fieldOrder == .progressive, width * height > 1_200_000,
            CVPixelBufferGetPlaneCount(input) == 2 else { return frame }
        if transfer == nil {
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr
            else { scalingFailed = true; return frame }
        }
        if pool == nil || format != type || width != sourceWidth || height != sourceHeight {
            sourceWidth = width
            sourceHeight = height
            #if os(iOS)
            let maximum = 960.0
            #else
            let maximum = 1280.0
            #endif
            let ratio = min(1, maximum / Double(max(width, height)))
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: max(2, Int(Double(width) * ratio) & ~1),
                kCVPixelBufferHeightKey as String: max(2, Int(Double(height) * ratio) & ~1),
                kCVPixelBufferPixelFormatTypeKey as String: type,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            format = type
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        var output: CVPixelBuffer?
        guard let session = transfer, let pool,
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output
        else { scalingFailed = true; return frame }
        if VTPixelTransferSessionTransferImage(session, from: input, to: output) != noErr {
            // iOS can invalidate the session in the background; give up scaling only if a
            // fresh session fails too.
            transfer = nil
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
                let transfer, VTPixelTransferSessionTransferImage(transfer, from: input, to: output) == noErr
            else { transfer = nil; scalingFailed = true; return frame }
        }
        return frame.replacingPixels(output, retainingOriginal: false)
    }
}
