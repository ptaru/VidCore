// HLS audio rendition re-encoded in real time: source audio decoded and encoded as AAC-LC into fragmented MP4 segments.

import AVFoundation
import Foundation

/// Not Sendable: owned by one `AirPlayHLSRendition` (see `AirPlaySegmentGenerator`).
final class AirPlayAudioSegmentGenerator: AirPlaySegmentGenerator {
    private let decoder: MediaDecoder
    private let encoder: AudioToolboxAACEncoder
    private let format: FFmpegMuxerAudioFormat
    private let rangeOrigin: Double
    private var muxer: FFmpegMuxer?
    private var lastIndex: Int?
    /// Decoded buffers at or past the end of the last segment, for the next one.
    private var carry: [(AVAudioPCMBuffer, Double)] = []
    private var ended = false
    /// Source time the next audio should start at (window start after a seek, then last buffer end); gaps get silence.
    private var expected: Double?
    private(set) var initSegment: Data?
    private(set) var seekCount = 0
    let generatesOnDemand = false

    /// Opens `sourceURL` for audio stream `audioStreamIndex`, encoded to `channels` channels (2 or 6).
    init(sourceURL: URL, audioStreamIndex: Int, channels: Int, rangeOrigin: Double, hardware: HardwareCodecs) async throws {
        let decoder = try MediaDecoder(url: sourceURL, videoStreamIndex: -1, hardware: hardware)
        do {
            guard await decoder.demuxerActor.selectAudioStream(Int32(audioStreamIndex)) else {
                throw AudioToolboxAACEncoder.Failure.unsupportedFormat
            }
            _ = await decoder.demuxerActor.selectSubtitleStreams(primary: -1, secondary: -1)
            (encoder, format) = try AudioToolboxAACEncoder.makeForMuxer(channels: channels)
        } catch {
            decoder.close()
            throw error
        }
        self.decoder = decoder
        self.rangeOrigin = rangeOrigin
        // The init segment depends only on the format, so it is known before any audio.
        let muxer = try Self.makeMuxer(format: format, timeOffset: 0)
        defer { muxer.abort() }
        let initSegment = try muxer.drainInitSegment()
        self.initSegment = initSegment
        if let loudness = await Self.declaredLoudness(decoder, audioStreamIndex: audioStreamIndex) {
            self.initSegment = AirPlayLoudnessBox.inserting(
                AirPlayLoudnessBox.box(programLoudness: loudness), intoTrackOf: initSegment) ?? initSegment
        }
    }

    /// Source's first AC-3/E-AC-3 frame loudness for the loudness box; the first segment seeks anyway.
    private static func declaredLoudness(_ decoder: MediaDecoder, audioStreamIndex: Int) async -> Int? {
        let codec = decoder.videoInfo.audioTracks.first { $0.streamIndex == audioStreamIndex }?.codecName
        guard codec == "ac3" || codec == "eac3" else { return nil }
        for _ in 0..<8 {
            guard let packets = try? await decoder.demuxNextPackets(maxCount: 32), !packets.isEmpty else { return nil }
            if let packet = packets.first(where: { $0.isAudio }) {
                return AirPlayLoudnessBox.dialogueNormalisation(packet.data)
            }
        }
        return nil
    }

    private static func makeMuxer(format: FFmpegMuxerAudioFormat, timeOffset: Double) throws -> FFmpegMuxer {
        let muxer = try FFmpegMuxer.fragmentedMP4()
        do {
            muxer.fragmentBaseTimeOffset = max(0, timeOffset)
            try muxer.addAudioStream(format)
            try muxer.writeHeader()
            return muxer
        } catch {
            muxer.abort()
            throw error
        }
    }

    func segment(for window: AirPlaySegmentWindow) async throws -> Data {
        let continues = muxer != nil && lastIndex == window.index - 1
        if !continues {
            reset()
            seekCount += 1
            carry.removeAll(keepingCapacity: true)
            ended = false
            encoder.reset()
            let preroll = await decoder.demuxerActor.audioSeekPreroll()
            try await decoder.demuxerActor.seek(to: max(0, window.start - preroll))
            await decoder.decoderActor?.flushCodecBuffers()
            muxer = try Self.makeMuxer(format: format, timeOffset: window.start - rangeOrigin)
            expected = window.start
        }
        guard let muxer else { throw CancellationError() }
        do {
            try await decode(from: window.start, through: window.end, after: !continues)
            for sample in try encodedSamples(before: window.end) {
                try muxer.writeAudioPacket(sample.data, pts: sample.pts, dts: sample.pts, duration: sample.duration)
            }
            _ = try muxer.drainInitSegment()
            let fragment = try muxer.flushFragment()
            lastIndex = window.index
            return fragment
        } catch {
            reset()
            throw error
        }
    }

    /// Decodes until a buffer reaches `end`, keeping only buffers starting at/after `start` after a seek.
    private func decode(from start: Double, through end: Double, after seek: Bool) async throws {
        var reachedEnd = carry.contains { $0.1 >= end - 1e-6 }
        while !reachedEnd, !ended {
            try Task.checkCancellation()
            let packets = try await decoder.demuxNextPackets(maxCount: 32)
            if packets.isEmpty {
                ended = true
                break
            }
            for packet in packets where packet.isAudio {
                for case .audio(let pcm, let pts) in await decoder.decodePacket(packet) {
                    // A buffer belongs to the segment it starts in.
                    if !seek || pts >= start - 1e-6 {
                        carry.append((pcm, pts))
                    }
                    if pts >= end - 1e-6 {
                        reachedEnd = true
                    }
                }
            }
        }
    }

    /// Encodes carried buffers starting before `end` in media time, padding silence before late audio, after gaps,
    /// and to `end` when a gap crosses it; encoder timestamps run on from the first buffer, so gaps must be filled
    /// or segments start late (validator 535024). Nothing added after audio ends.
    private func encodedSamples(before end: Double) throws -> [EncodedAudioSample] {
        var samples: [EncodedAudioSample] = []
        var remaining: [(AVAudioPCMBuffer, Double)] = []
        for (pcm, pts) in carry {
            if pts < end - 1e-6 {
                samples += try silence(until: pts, format: pcm.format)
                samples.append(contentsOf: try encoder.encode(pcm, pts: pts - rangeOrigin))
                expected = pts + Double(pcm.frameLength) / pcm.format.sampleRate
            } else {
                remaining.append((pcm, pts))
            }
        }
        carry = remaining
        if let next = remaining.first {
            samples += try silence(until: end, format: next.0.format)
        }
        if ended && remaining.isEmpty {
            samples.append(contentsOf: try encoder.flush())
        }
        return samples
    }

    /// Encoded silence from `expected` to `time`, in buffers of at most a second.
    private func silence(until time: Double, format: AVAudioFormat) throws -> [EncodedAudioSample] {
        guard var position = expected, time - position > 0.002 else { return [] }
        var samples: [EncodedAudioSample] = []
        while time - position > 0.002 {
            let seconds = min(1, time - position)
            let frames = AVAudioFrameCount((seconds * format.sampleRate).rounded())
            guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { break }
            buffer.frameLength = frames
            for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                if let data = audioBuffer.mData { memset(data, 0, Int(audioBuffer.mDataByteSize)) }
            }
            samples.append(contentsOf: try encoder.encode(buffer, pts: position - rangeOrigin))
            position += Double(frames) / format.sampleRate
        }
        expected = position
        return samples
    }

    func reset() {
        muxer?.abort()
        muxer = nil
        lastIndex = nil
    }

    func stop() {
        reset()
        carry.removeAll()
        decoder.close()
    }
}
