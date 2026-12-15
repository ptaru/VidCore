import Foundation

/// Picture-derived facts headers can't say; learnt during playback or by `inspectPictures`.
public struct PictureTraits: Equatable, Sendable {
    public var hasHDR10Plus = false
    /// Whether any picture carried a Dolby Vision active area (letterbox metadata).
    public var hasActiveArea = false
    /// Whether the Dolby Vision enhancement layer is FEL rather than MEL; nil when no picture said.
    public var dolbyVisionFEL: Bool?
    public var pictures = 0

    public init(hasHDR10Plus: Bool = false, hasActiveArea: Bool = false, dolbyVisionFEL: Bool? = nil, pictures: Int = 0) {
        self.hasHDR10Plus = hasHDR10Plus
        self.hasActiveArea = hasActiveArea
        self.dolbyVisionFEL = dolbyVisionFEL
        self.pictures = pictures
    }
}

extension MediaExporter {
    /// Default pictures inspected: about a second, enough for per-picture or per-GOP-first metadata.
    public static let inspectedPictures = 30

    /// Decodes the first `limit` pictures off the caller's actor and reports their metadata; throws if the file can't open.
    @concurrent public static func inspectPictures(
        of url: URL, videoStreamIndex: Int? = nil, hardware: HardwareCodecs = .export,
        limit: Int = inspectedPictures
    ) async throws -> PictureTraits {
        let decoder = try MediaDecoder(url: url, videoStreamIndex: videoStreamIndex ?? -1, hardware: hardware)
        defer { decoder.close() }
        _ = await decoder.demuxerActor.selectAudioStream(-1)
        _ = await decoder.demuxerActor.selectSubtitleStreams(primary: -1, secondary: -1)

        var traits = PictureTraits()
        func take(_ frame: VideoFrame) {
            traits.pictures += 1
            if frame.isHDR10Plus { traits.hasHDR10Plus = true }
            if frame.activeArea != nil { traits.hasActiveArea = true }
            // A full layer on any picture makes the stream FEL, as playback decides.
            if let isFEL = frame.dolbyVisionFEL, traits.dolbyVisionFEL != true { traits.dolbyVisionFEL = isFEL }
        }
        var demuxEnded = false
        while traits.pictures < limit {
            try Task.checkCancellation()
            if demuxEnded {
                guard let frame = await decoder.drainVideoFrame() else { break }
                take(frame)
                continue
            }
            let packets = try await decoder.demuxNextPackets(maxCount: 8)
            if packets.isEmpty {
                demuxEnded = true
                await decoder.flushMediaDecoder()
                continue
            }
            for packet in packets where packet.isVideo {
                for case .video(let frame) in await decoder.decodePacket(packet) { take(frame) }
            }
        }
        return traits
    }
}
