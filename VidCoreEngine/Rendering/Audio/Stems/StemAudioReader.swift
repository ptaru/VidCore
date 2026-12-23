@preconcurrency import AVFoundation
import Foundation

/// Reads one audio stream as planar floats by absolute sample index (`round(time × rate)`) so chunks
/// line up with playback; gaps are silence, no video. An actor owned by one `StemSeparator`.
actor StemAudioReader {
    private let decoder: MediaDecoder
    nonisolated let duration: Double
    private(set) var format: AVAudioFormat?
    // Keep timestamp gaps implicit. Materialise only the requested model window.
    private var blocks: [(first: Int, end: Int, channels: [[Float]])] = []
    private var start = 0
    private var end = 0
    /// Absolute index decoded audio should continue from; nil until the first buffer after a seek.
    private var next: Int?
    private var seekTarget = 0
    private(set) var reachedEnd = false

    init(url: URL, audioStreamIndex: Int, reducesLoudSounds: Bool = false) async throws {
        let decoder = try MediaDecoder(url: url, videoStreamIndex: -1, hardware: nil)
        decoder.reducesLoudSounds = reducesLoudSounds
        guard await decoder.switchAudioTrack(to: audioStreamIndex) else {
            decoder.close()
            throw CocoaError(.fileReadCorruptFile)
        }
        _ = await decoder.demuxerActor.selectSubtitleStreams(primary: -1, secondary: -1)
        self.decoder = decoder
        duration = decoder.videoInfo.duration
    }

    nonisolated func close() { decoder.close() }

    /// Discover the source rate before committing either boundary, including at time zero.
    func window(at time: Double, duration: Double, rateHint: Double) async throws
        -> (format: AVAudioFormat, first: Int, channels: [[Float]])?
    {
        var rate = format?.sampleRate ?? rateHint
        while true {
            try Task.checkCancellation()
            let first = Int((time * rate).rounded())
            let count = Int((duration * rate).rounded())
            guard let result = try await read(from: first, count: count, rateHint: rate) else { return nil }
            if result.format.sampleRate == rate { return (result.format, first, result.channels) }
            rate = result.format.sampleRate
            if time > 0 { try await seek(to: Int((time * rate).rounded()), rate: rate) }
        }
    }

    /// Copies `[from, from + count)` per channel, silent-padded; seeks unless `from` is held/adjacent,
    /// keeping the rest.
    func read(from: Int, count: Int, rateHint: Double) async throws -> (format: AVAudioFormat, channels: [[Float]])? {
        if format == nil || from < start || from > end + Int(rateHint) {
            try await seek(to: from, rate: format?.sampleRate ?? rateHint)
        }
        while !reachedEnd, end < from + count {
            try Task.checkCancellation()
            let packets = try await decoder.demuxNextPackets(maxCount: 64)
            if packets.isEmpty {
                reachedEnd = true
                break
            }
            for packet in packets where packet.isAudio {
                for case .audio(let pcm, let pts) in await decoder.decodePacket(packet) {
                    try append(pcm, at: pts)
                }
            }
        }
        guard let format else { return nil }
        start = from
        blocks.removeAll { $0.end <= from }
        var channels = Array(repeating: [Float](repeating: 0, count: count), count: Int(format.channelCount))
        for block in blocks where block.first < from + count {
            let lower = max(from, block.first)
            let upper = min(from + count, block.end)
            for c in channels.indices {
                channels[c].replaceSubrange((lower - from)..<(upper - from),
                    with: block.channels[c][(lower - block.first)..<(upper - block.first)])
            }
        }
        return (format, channels)
    }

    private func seek(to sample: Int, rate: Double) async throws {
        let time = Double(sample) / max(rate, 1)
        let preroll = await decoder.demuxerActor.audioSeekPreroll()
        try await decoder.demuxerActor.seek(to: max(0, time - preroll))
        await decoder.decoderActor?.flushCodecBuffers()
        blocks.removeAll()
        end = sample
        start = sample
        seekTarget = sample
        next = nil
        reachedEnd = false
    }

    private func append(_ pcm: AVAudioPCMBuffer, at pts: Double) throws {
        let frames = Int(pcm.frameLength)
        guard frames > 0, let data = pcm.floatChannelData else { return }
        let rate = pcm.format.sampleRate
        if format == nil || format?.sampleRate != rate || format?.channelCount != pcm.format.channelCount {
            // First audio, or the stream changed: start again from here.
            format = pcm.format
            blocks.removeAll()
            end = seekTarget
            start = seekTarget
            next = nil
        }
        guard let sample = Int(exactly: (pts * rate).rounded()), sample.magnitude < Int.max / 2 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var first = sample
        var skip = 0
        if let expected = next, abs(first - expected) <= Int(rate * 0.02) {
            first = expected  // Keep samples contiguous across small timestamp jitter.
        }
        // Before the held span (pre-roll after a seek, or overlap): drop.
        if first < end { skip = min(frames, end - first) }
        next = first + frames
        guard skip < frames else { return }
        let channels = (0..<Int(pcm.format.channelCount)).map { c in
            Array(UnsafeBufferPointer(start: data[c] + skip, count: frames - skip))
        }
        end = first + frames
        blocks.append((first + skip, end, channels))
    }
}
