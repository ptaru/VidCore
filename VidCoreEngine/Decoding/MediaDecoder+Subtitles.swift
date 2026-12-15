import Foundation

extension MediaDecoder {
    func subtitleRenderer(forStream index: Int) -> LibASSRenderer? {
        withLock { subtitleDecoders[index]?.renderer }
    }

    func resetSubtitleState() async {
        let tracks = withLock { Array(subtitleDecoders.values) }
        for track in tracks {
            await track.reset()
        }
    }

    /// Decodes subtitle packets buffered for the opening frame or committed seek, leaving
    /// audio/video packets for the playback worker.
    func primeSubtitles() async -> [SubtitleFrame] {
        let packets = withLock {
            let pending = pendingSeekPackets.dropFirst(pendingSeekPacketIndex)
            let packets = pending.filter(\.isSubtitle)
            pendingSeekPackets = pending.filter { !$0.isSubtitle }
            pendingSeekPacketIndex = 0
            return packets
        }
        var frames: [SubtitleFrame] = []
        for packet in packets {
            guard !Task.isCancelled else { break }
            let decoded = await decodePacket(packet)
            for case .subtitle(let frame) in decoded {
                frames.append(frame)
            }
        }
        return frames
    }
}
