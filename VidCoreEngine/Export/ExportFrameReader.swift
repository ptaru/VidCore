import Foundation

/// Decodes an export range in presentation order with read-ahead for neural predictions and frame spans.
actor ExportFrameReader {
    private let decoder: MediaDecoder
    private let start: Double
    private let end: Double
    private var buffered: [VideoFrame] = []
    private var seeked = false
    private var demuxEnded = false
    private var rangeEnded = false
    private var lastAccepted: Double?

    init(decoder: MediaDecoder, range: ClosedRange<Double>) async {
        self.decoder = decoder
        start = range.lowerBound
        end = range.upperBound
        _ = await decoder.demuxerActor.selectAudioStream(-1)
        _ = await decoder.demuxerActor.selectSubtitleStreams(primary: -1, secondary: -1)
    }

    /// The next frame and up to `lookahead` frames after it, or nil after the range.
    func next(lookahead: Int) async throws -> (frame: VideoFrame, upcoming: [VideoFrame])? {
        try await fill(to: lookahead + 1)
        guard !buffered.isEmpty else { return nil }
        let frame = buffered.removeFirst()
        return (frame, Array(buffered.prefix(lookahead)))
    }

    private func fill(to count: Int) async throws {
        if !seeked {
            seeked = true
            if start > 0, let first = try await decoder.seek(to: start) {
                accept(first)
                decoder.consumePendingSeekVideoFrames().forEach(accept)
            }
        }
        while buffered.count < count, !rangeEnded {
            try Task.checkCancellation()
            if demuxEnded {
                guard let frame = await decoder.drainVideoFrame() else { break }
                accept(frame)
                continue
            }
            let packets = try await decoder.demuxNextPackets(maxCount: 8)
            if packets.isEmpty {
                demuxEnded = true
                await decoder.flushMediaDecoder()
                continue
            }
            for packet in packets where packet.isVideo {
                for case .video(let frame) in await decoder.decodePacket(packet) {
                    accept(frame)
                }
            }
        }
    }

    private func accept(_ frame: VideoFrame) {
        let time = frame.presentationTime
        guard !rangeEnded else { return }
        if time >= end - 1e-6 {
            rangeEnded = true
            return
        }
        if let lastAccepted, time <= lastAccepted + 1e-9 { return }
        lastAccepted = time
        // Of the frames before the start, only the last, which shows at the start, is kept.
        if time < start, let last = buffered.last, last.presentationTime < start {
            buffered[buffered.count - 1] = frame
        } else {
            buffered.append(frame)
        }
    }
}
