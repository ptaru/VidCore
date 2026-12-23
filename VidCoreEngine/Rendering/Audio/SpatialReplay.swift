import AVFoundation

/// Bounded APAC history retaining independent packets before the playhead so flushes resume at a chain start.
struct SpatialReplay {
    private var history: [SpatialPacket] = []
    private var bytes = 0

    mutating func append(_ packet: SpatialPacket) {
        history.append(packet)
        bytes += packet.data.count
        while history.count > 512 || bytes > 8 * 1024 * 1024 {
            bytes -= history.removeFirst().data.count
        }
    }

    func packets(from time: Double) -> [SpatialPacket] {
        guard let first = history.firstIndex(where: { $0.time + Double(APACEncoder.frames) / APACEncoder.rate > time })
        else { return [] }
        // Include the preceding sync group for decoder preroll if available.
        let sync = history.indices.prefix(through: first).filter { history[$0].payload.independent }
        guard let start = sync.dropLast().last ?? sync.last else { return [] }
        return history[start...].map { packet in
            let skip = ((time - packet.time) * APACEncoder.rate).rounded()
            let trim = max(packet.trim, Int(min(Double(APACEncoder.frames - packet.endTrim), max(0, skip))))
            return SpatialPacket(payload: packet.payload, time: packet.time, trim: trim, endTrim: packet.endTrim)
        }
    }
}

/// Actor owns registration; a fresh observer per timeline prevents notifications reviving discarded tracks.
final class SpatialFlushObservation {
    private let token: NSObjectProtocol

    init(renderer: AVSampleBufferAudioRenderer, notify: @escaping @Sendable (Double?) -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer, queue: nil
        ) { note in
            let value = note.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue
            notify(value?.timeValue.seconds)
        }
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}
