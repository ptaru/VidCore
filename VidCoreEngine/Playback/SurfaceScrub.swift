import CoreVideo
import Foundation

/// Value snapshots passed from the main actor to the display link under the presenter's
/// state lock; interpolate only between confirmed gesture samples.
struct SurfaceWindow: Sendable {
    private(set) var target: Double
    let step: Double
    private(set) var backwards = false
    private(set) var hasMotion = false
    private var origin = 0.0
    private var arrival = ContinuousClock.now
    private var interval = 0.0
    private(set) var frames: [VideoFrame] = []
    private var sizes: [Int] = []
    private var bytes = 0
    private var capacity = 144

    // Leave room for reordering, the last batch and pictures behind a turn; full-size FEL
    // pairs can exhaust the byte budget in under ten frames.
    var forwardLead: Double { Double(max(1, capacity / 3)) * step }
    var forwardBatch: Int { min(6, max(1, capacity / 4)) }

    init(time: Double, fps: Double) {
        target = time
        step = fps.isFinite && fps > 0 ? 1 / fps : 1 / 24
    }

    mutating func move(to time: Double, now: ContinuousClock.Instant = .now) {
        let elapsed = now - arrival
        origin = target
        let turned = time != target && hasMotion && backwards != (time < target)
        if time != target {
            backwards = time < target
            hasMotion = true
        }
        interval = !turned && elapsed > .zero && elapsed < .milliseconds(40) && abs(time - target) < 0.25
            ? Double(elapsed.components.attoseconds) * 1e-18 : 0
        target = time
        arrival = now
    }

    func position(at now: ContinuousClock.Instant) -> Double {
        let elapsed = now - arrival
        guard interval > 0, elapsed < .milliseconds(40) else { return target }
        let fraction = max(0, min(1, Double(elapsed.components.attoseconds) * 1e-18 / interval))
        return origin + (target - origin) * fraction
    }

    private func upperBound(_ time: Double) -> Int {
        var low = 0
        var high = frames.count
        while low < high {
            let middle = (low + high) / 2
            if frames[middle].presentationTime <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func picture(at time: Double) -> VideoFrame? {
        let end = upperBound(time + 0.001)
        guard end > 0 else { return nil }
        let frame = frames[end - 1]
        guard time - frame.presentationTime < max(frame.sourceDuration, step * 1.5) else { return nil }
        return frame
    }

    /// At 4×, a 60 Hz refresh can cross two 24 fps pictures; prepare both so a new target doesn't cancel every GPU job.
    func neighbours(of time: Double) -> [VideoFrame] {
        let index = upperBound(time) - 1
        guard frames.indices.contains(index) else { return [] }
        return (1...2).compactMap { distance in
            let next = index + (backwards ? -distance : distance)
            guard frames.indices.contains(next),
                abs(frames[next].presentationTime - time) <= step * 3 else { return nil }
            return frames[next]
        }
    }

    /// Count only contiguous coverage; a previous GOP fills in increasing PTS order behind the current one, so holes matter.
    func coverage() -> ClosedRange<Double>? {
        guard picture(at: target) != nil else { return nil }
        var lo = upperBound(target + 0.001) - 1
        var hi = lo
        func adjacent(_ i: Int) -> Bool {
            frames[i + 1].presentationTime - frames[i].presentationTime
                <= max(step * 1.75, frames[i].sourceDuration + 0.002)
        }
        while lo > 0 && adjacent(lo - 1) { lo -= 1 }
        while hi + 1 < frames.count && adjacent(hi) { hi += 1 }
        return frames[lo].presentationTime...frames[hi].presentationTime
    }

    /// Keeps decoded pictures for a second gesture after release without retaining the whole active window.
    func pausedHistory() -> [VideoFrame] {
        guard let range = coverage(), target - range.lowerBound >= 0.5 else { return [] }
        var remaining = 96 * 1024 * 1024
        var first = upperBound(target)
        let end = first
        while first > 0, frames[first - 1].presentationTime >= max(range.lowerBound, target - 0.85),
            sizes[first - 1] <= remaining {
            first -= 1
            remaining -= sizes[first]
        }
        return Array(frames[first..<end])
    }

    mutating func insert(_ batch: [VideoFrame], byteLimit: Int = MediaDecoder.DecodedScrubSession.maxCachedBytes) {
        for frame in batch where frame.presentationTime.isFinite {
            let i = upperBound(frame.presentationTime)
            // A shared Dolby Vision reconstruction can outlive its GPU request; reserve a second surface upfront.
            let size = MediaDecoder.DecodedScrubSession.bufferSize(frame.pixelBuffer)
                * (frame.reconstruction == nil ? 1 : 2)
                + (frame.enhancement.map { MediaDecoder.DecodedScrubSession.bufferSize($0.pixels) } ?? 0)
            if i > 0, frames[i - 1].presentationTime == frame.presentationTime {
                bytes -= sizes[i - 1]
                sizes[i - 1] = size
                frames[i - 1] = frame
            } else {
                frames.insert(frame, at: i)
                sizes.insert(size, at: i)
            }
            bytes += size
        }
        // Keep both sides for turns, favouring the direction of travel once moving.
        capacity = min(144, byteLimit / max(1, bytes / max(1, frames.count)))
        let bias = min(0.6, Double(capacity) * step * 0.22)
        let centre = hasMotion ? target + (backwards ? -bias : bias) : target
        while frames.count > 2 && (frames.count > 144 || bytes > byteLimit) {
            let last = frames.count - 1
            let removeFirst = centre - frames[0].presentationTime > frames[last].presentationTime - centre
            let i = removeFirst ? 0 : last
            bytes -= sizes.remove(at: i)
            frames.remove(at: i)
        }
    }
}

@MainActor
final class SurfaceScrub {
    var window: SurfaceWindow
    let source: SurfaceScrubDecoder
    var history: SurfaceHistory?
    private var cursor: Double?
    private var end: Double?
    private var lastDirection: Bool?
    private var lastAttempt: Double?
    /// The first picture of the stream, once a reverse fill has read from zero.
    private var beginning: Double?
    private var held: (time: Double, since: ContinuousClock.Instant)?
    /// Film seconds decoded per second, measured while the decoder is busy.
    private var forwardRate: Double?
    private var reverseRate: Double?
    /// Film seconds per second that the gesture is asking for.
    private var requestedSpeed = 0.0

    /// Before anything has been measured.
    static let defaultSpeedLimit = 4.0

    /// Fastest current-direction gesture speed: just under measured decode rate, so fast scrubs glide instead of waiting for batches.
    var speedLimit: Double {
        guard let rate = window.backwards ? reverseRate : forwardRate else { return Self.defaultSpeedLimit }
        return min(max(rate * 0.9, 1), 16)
    }

    func noteRequestedSpeed(_ speed: Double) {
        guard speed.isFinite else { return }
        requestedSpeed += 0.3 * (min(abs(speed), 16) - requestedSpeed)
    }

    /// Film seconds kept decoded ahead, so the decoder stays ahead of a fast gesture.
    private var lookahead: Double { min(2.5, max(0.65, requestedSpeed * 0.3)) }

    private func record(_ film: Double, over elapsed: Duration, reverse: Bool) {
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
        guard film > 0, seconds > 0.002 else { return }
        let sample = film / seconds
        if reverse {
            reverseRate = reverseRate.map { $0 + 0.3 * (sample - $0) } ?? sample
        } else {
            forwardRate = forwardRate.map { $0 + 0.3 * (sample - $0) } ?? sample
        }
    }

    init?(decoder: MediaDecoder, time: Double) {
        guard let source = SurfaceScrubDecoder(decoder) else { return nil }
        self.source = source
        window = SurfaceWindow(time: time, fps: decoder.videoInfo.frameRate)
    }

    /// One job at a time: forward extends the decoder in place; reverse fills the preceding
    /// block while displaying the current one; each batch scales while the next decodes.
    func fill(publish: () -> Void) async throws {
        let reverse = window.backwards
        let start = window.target
        let step = window.step
        if lastDirection != reverse {
            cursor = nil
            lastDirection = reverse
            lastAttempt = nil
        }
        let ahead = lookahead
        let range = window.coverage()
        if let range {
            if reverse {
                guard range.lowerBound > 0.001, start - range.lowerBound < max(1.2, ahead * 1.3) else { return }
            } else if range.upperBound - start >= min(ahead, window.forwardLead) || (end.map { range.upperBound >= $0 } ?? false) {
                return
            }
        }
        let boundary = reverse ? range?.lowerBound ?? start : start
        // Reference pictures can precede earlier B pictures; keep reading through reordering gaps instead of reseeking.
        let extending = !reverse && cursor.map {
            $0 >= start - 0.8 && $0 < start + ahead + 0.95
        } == true
        // Include a short entry lead so a nearby keyframe avoids a second cold decode; reverse blocks grow with speed to amortise seeks.
        let seek: Double? = extending ? nil : max(0, boundary - (reverse ? min(1, max(0.35, ahead * 0.4)) : 0))
        if let seek, lastAttempt == seek, range != nil { return }
        lastAttempt = seek
        if seek != nil { cursor = nil }
        let goal = reverse ? boundary + step : start + min(ahead + 0.2, window.forwardLead)
        let runaway = max(1.5, ahead + 0.85)
        let began = ContinuousClock.now
        let batchSize = reverse ? 6 : window.forwardBatch
        var batch = try await source.decode(seekingTo: seek, batchSize: batchSize)
        var arrival = ContinuousClock.now
        defer {
            // A reverse block costs its seek as well, so measure the whole job.
            if reverse, let range, let lower = window.coverage()?.lowerBound, lower < range.lowerBound {
                record(range.lowerBound - lower, over: .now - began, reverse: true)
            }
        }
        for _ in 0..<128 {
            try Task.checkCancellation()
            // Choose the next read from decoded times so it runs while this batch scales.
            let decoded = batch.frames
            let reached = decoded.map(\.presentationTime).max().map { max(cursor ?? $0, $0) } ?? cursor
            let continues = !batch.ended && reached.map { $0 < goal } != false
                && window.backwards == reverse && abs(window.target - start) <= runaway
            async let scaled = source.scaler.preview(decoded)
            async let following = continues ? source.decode(seekingTo: nil, batchSize: batchSize) : nil
            let frames: [VideoFrame]
            do {
                frames = try await scaled
            } catch {
                _ = try? await following
                throw error
            }
            guard window.backwards == reverse else {
                _ = try? await following
                cursor = nil
                return
            }
            window.insert(frames)
            if reverse, seek == 0, beginning == nil { beginning = window.frames.first?.presentationTime }
            cursor = reached
            if !frames.isEmpty { publish() }
            if batch.ended { end = cursor; cursor = nil }
            let ranAway = abs(window.target - start) > runaway
            guard continues, !ranAway else {
                // A read that was already running has moved the decoder past `cursor`.
                let overran = (try? await following) != nil
                if overran || ranAway { cursor = nil }
                break
            }
            guard let next = try await following else { break }
            // Back-to-back reads show the decoder's forward throughput.
            if !reverse { record(Double(next.frames.count) * step, over: .now - arrival, reverse: false) }
            arrival = .now
            batch = next
        }
    }

    /// Holds the position to decoded contiguous pictures plus most of one frame, dropping
    /// the rest; after 750 ms with nothing joining, lets it through so the gesture can't stick.
    func reachable(_ time: Double, from current: Double, now: ContinuousClock.Instant = .now) -> Double {
        let limit = decodedLimit(toward: time, from: current)
        guard limit != time, limit == current else {
            held = nil
            return limit
        }
        guard let held, held.time == current else {
            self.held = (current, now)
            return current
        }
        guard now - held.since >= .milliseconds(750) else { return current }
        self.held = nil
        return time
    }

    private func decodedLimit(toward time: Double, from current: Double) -> Double {
        guard time != current else { return time }
        // Hold until the first picture has been decoded.
        guard !window.frames.isEmpty else { return current }
        let forward = time > current
        guard let range = window.coverage() else {
            // Just outside decoded pictures, go only to the adjacent one; never cross a hole.
            let next = forward
                ? window.frames.first { $0.presentationTime > current }?.presentationTime
                : window.frames.last { $0.presentationTime < current }?.presentationTime
            guard let next, abs(next - current) <= window.step * 2 else {
                return forward && end != nil ? time : current
            }
            return forward ? min(time, next) : max(time, next)
        }
        // Allow most of one frame past the edge so the adjacent picture stays next and small moves aren't ignored.
        let lead = window.step * 0.9
        if forward {
            if let end, range.upperBound >= end - 0.001 { return time }
            return max(current, min(time, range.upperBound + lead))
        }
        if let beginning, range.lowerBound <= beginning + 0.001 { return time }
        return min(current, max(time, range.lowerBound - lead))
    }
}
