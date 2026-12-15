import Foundation

/// Rolling bitrate over the most recent `window` seconds of content, measured in presentation
/// time so demux read-ahead bursts don't skew it. Owned and mutated only on `PlaybackWorker`.
struct BitrateEstimator {
    private struct Sample {
        let start: Double
        let end: Double
        let bytes: Int64
    }

    let window: Double
    private var samples: [Sample] = []
    private var head = 0
    private var totalBytes: Int64 = 0

    init(window: Double = 2.0) {
        self.window = window
    }

    mutating func add(_ packet: FFmpegDemuxerPacket) {
        let pts = packet.presentationTime
        guard pts.isFinite, packet.size > 0 else { return }
        // A backwards jump (loop restart without a reset) would leave stale samples
        // ahead of the new one; start over.
        if head < samples.count, samples[head].start - pts > window { reset() }
        let duration = packet.durationSeconds.isFinite ? max(0, packet.durationSeconds) : 0
        samples.append(Sample(start: pts, end: pts + duration, bytes: packet.size))
        totalBytes += packet.size
        trim(newest: pts)
    }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        head = 0
        totalBytes = 0
    }

    /// Bits per second, or nil until the window spans enough content to be meaningful.
    var bitsPerSecond: Double? {
        let live = samples[head...]
        guard let first = live.min(by: { $0.start < $1.start }),
            let last = live.max(by: { $0.end < $1.end })
        else { return nil }
        let span = last.end - first.start
        guard span >= 0.25 else { return nil }
        return Double(totalBytes) * 8 / span
    }

    private mutating func trim(newest: Double) {
        // Packets arrive in decode order; evict from the front once they fall out of
        // the window relative to the newest PTS. Reordering jitter only shifts the
        // edge by a frame or two.
        while head < samples.count, newest - samples[head].start > window {
            totalBytes -= samples[head].bytes
            head += 1
        }
        if head > 256, head * 2 > samples.count {
            samples.removeFirst(head)
            head = 0
        }
    }
}
