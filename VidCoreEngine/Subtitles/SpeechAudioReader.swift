import Accelerate
@preconcurrency import AVFoundation
import Foundation

/// Reads audio track as mono 16 kHz for speech recognition (centre channel of surround when asked, else
/// downmix); never decodes video.
/// Actor so per-stretch readers of one file decode and resample in parallel.
actor SpeechAudioReader {
    static let sampleRate = 16_000.0

    private let decoder: MediaDecoder
    private let preferCentre: Bool
    nonisolated let duration: Double
    private let targetFormat: AVAudioFormat
    /// General resampler, for rates other than 48 kHz.
    private var converter: AVAudioConverter?
    private var converterSourceRate = 0.0
    /// 48 kHz is decimated by three with `decimationFilter`; these are the samples not yet filtered.
    private var decimationInput: [Float] = []
    /// Media time of the next sample `read` will return.
    private(set) var position = 0.0
    private(set) var reachedEnd = false
    private var pending = SpeechSampleQueue()
    /// Source time before which decoded audio is dropped (after a seek lands early).
    private var skipBefore = 0.0
    /// Media time the next decoded source sample should have; gaps are filled with silence.
    private var nextSourceTime: Double?

    /// Low-pass FIR for 48 → 16 kHz: windowed sinc, cut-off 7.2 kHz, 48 taps.
    private static let decimationFilter: [Float] = {
        let taps = 48
        let cutoff = 7_200.0 / 48_000.0
        var filter = (0..<taps).map { n -> Float in
            let x = Double(n) - Double(taps - 1) / 2
            let sinc = x == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
            let window = 0.54 - 0.46 * cos(2 * .pi * Double(n) / Double(taps - 1))
            return Float(sinc * window)
        }
        let sum = filter.reduce(0, +)
        for i in filter.indices { filter[i] /= sum }
        return filter
    }()

    init(url: URL, audioStreamIndex: Int, preferCentre: Bool, hardware: HardwareCodecs?) async throws {
        let decoder = try MediaDecoder(url: url, videoStreamIndex: -1, hardware: hardware)
        guard await decoder.demuxerActor.selectAudioStream(Int32(audioStreamIndex)) else {
            decoder.close()
            throw CocoaError(.fileReadCorruptFile)
        }
        _ = await decoder.demuxerActor.selectSubtitleStreams(primary: -1, secondary: -1)
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
            decoder.close()
            throw CocoaError(.featureUnsupported)
        }
        self.decoder = decoder
        self.preferCentre = preferCentre
        duration = decoder.videoInfo.duration
        targetFormat = mono
    }

    nonisolated func close() { decoder.close() }

    func seek(to time: Double) async throws {
        let preroll = await decoder.demuxerActor.audioSeekPreroll()
        try await decoder.demuxerActor.seek(to: max(0, time - preroll))
        await decoder.decoderActor?.flushCodecBuffers()
        converter?.reset()
        decimationInput.removeAll(keepingCapacity: true)
        pending.removeAll()
        position = max(0, time)
        reachedEnd = false
        skipBefore = position
        nextSourceTime = nil
    }

    /// Up to `seconds` of samples from `position`; fewer only at end of audio.
    func read(seconds: Double) async throws -> [Float] {
        let wanted = Int(seconds * Self.sampleRate)
        while pending.count < wanted, !reachedEnd {
            try Task.checkCancellation()
            let packets = try await decoder.demuxNextPackets(maxCount: 64)
            if packets.isEmpty {
                reachedEnd = true
                flushConverter()
                break
            }
            for packet in packets where packet.isAudio {
                for case .audio(let pcm, let pts) in await decoder.decodePacket(packet) {
                    append(pcm, at: pts)
                }
            }
        }
        let out = pending.read(wanted)
        position += Double(out.count) / Self.sampleRate
        return out
    }

    private func append(_ pcm: AVAudioPCMBuffer, at pts: Double) {
        let rate = pcm.format.sampleRate
        var mono = monoSamples(pcm)
        var start = pts
        if start < skipBefore {
            let drop = Self.sampleCount(skipBefore - start, rate: rate, limit: mono.count)
            mono.removeFirst(drop)
            start += Double(drop) / rate
        }
        guard !mono.isEmpty else { return }
        // The first audio after a seek is placed from the target, so sample times stay true.
        var next = nextSourceTime ?? skipBefore
        let gap = start - next
        if gap > 0.02 {
            appendSilence(gap, rate: rate)
            next += gap
        } else if gap < -0.02 {
            mono.removeFirst(Self.sampleCount(-gap, rate: rate, limit: mono.count))
        }
        nextSourceTime = next + Double(mono.count) / rate
        resample(mono, rate: rate)
    }

    /// Short gaps go through the resampler. Longer ones, which can span hours, are queued as a length only,
    /// after enough silence to flush the filter.
    private func appendSilence(_ gap: Double, rate: Double) {
        let filtered = min(gap, 1)
        let samples = Self.sampleCount(filtered, rate: rate, limit: .max)
        resample([Float](repeating: 0, count: samples), rate: rate)
        if gap > filtered {
            pending.appendSilence(Self.sampleCount(gap - filtered, rate: Self.sampleRate, limit: SpeechSampleQueue.maximumSilence))
        }
    }

    /// Samples in `seconds`, from 0 to `limit`; damaged files have times no `Int` holds.
    private static func sampleCount(_ seconds: Double, rate: Double, limit: Int) -> Int {
        let samples = (seconds * rate).rounded()
        guard samples > 0 else { return 0 }
        return samples < Double(limit) ? Int(samples) : limit
    }

    /// The centre channel when wanted and present, otherwise the mean of all channels.
    private func monoSamples(_ pcm: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(pcm.frameLength)
        let channels = Int(pcm.format.channelCount)
        guard frames > 0, let data = pcm.floatChannelData else { return [] }
        if preferCentre, channels > 2, let centre = Self.centreChannelIndex(pcm.format) {
            return Array(UnsafeBufferPointer(start: data[centre], count: frames))
        }
        var out = Array(UnsafeBufferPointer(start: data[0], count: frames))
        for channel in 1..<max(1, channels) {
            vDSP_vadd(out, 1, data[channel], 1, &out, 1, vDSP_Length(frames))
        }
        if channels > 1 {
            var scale = 1 / Float(channels)
            vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(frames))
        }
        return out
    }

    /// Index of the centre channel in a bitmap layout (channels are stored in bitmap bit order).
    static func centreChannelIndex(_ format: AVAudioFormat) -> Int? {
        guard let layout = format.channelLayout?.layout.pointee,
            layout.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap
        else { return nil }
        let bitmap = layout.mChannelBitmap.rawValue
        let centre = AudioChannelBitmap.bit_Center.rawValue
        guard bitmap & centre != 0 else { return nil }
        return (bitmap & (centre - 1)).nonzeroBitCount
    }

    private func resample(_ mono: [Float], rate: Double) {
        if rate == Self.sampleRate {
            pending.append(mono)
        } else if rate == 48_000 {
            decimate(mono)
        } else {
            convertGeneral(mono, rate: rate)
        }
    }

    /// 48 → 16 kHz: low-pass and keep every third sample, carrying filter history between buffers.
    private func decimate(_ mono: [Float]) {
        decimationInput.append(contentsOf: mono)
        let taps = Self.decimationFilter.count
        guard decimationInput.count >= taps else { return }
        let outputs = (decimationInput.count - taps) / 3 + 1
        var output = [Float](repeating: 0, count: outputs)
        vDSP_desamp(
            decimationInput, 3, Self.decimationFilter, &output, vDSP_Length(outputs), vDSP_Length(taps))
        pending.append(output)
        decimationInput.removeFirst(outputs * 3)
    }

    private func convertGeneral(_ mono: [Float], rate: Double) {
        if converter == nil || converterSourceRate != rate {
            flushConverter()
            guard let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }
            converter = AVAudioConverter(from: source, to: targetFormat)
            converterSourceRate = rate
        }
        guard let converter,
            let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(mono.count))
        else { return }
        input.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }
        convert(input, endOfStream: false)
    }

    private func flushConverter() {
        guard converter != nil else { return }
        convert(nil, endOfStream: true)
        converter = nil
    }

    private func convert(_ input: AVAudioPCMBuffer?, endOfStream: Bool) {
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(input?.frameLength ?? 0) * Self.sampleRate / converterSourceRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        while true {
            output.frameLength = 0
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if let input, !supplied {
                    supplied = true
                    inputStatus.pointee = .haveData
                    return input
                }
                inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if output.frameLength > 0, let data = output.floatChannelData {
                pending.append(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
            }
            if status != .haveData { break }
        }
    }
}

/// Samples waiting to be read, with long silences held as lengths until they are.
struct SpeechSampleQueue {
    /// About two years at 16 kHz.
    static let maximumSilence = 1 << 40

    private var samples: [Float] = []
    private var head = 0
    /// Silences in order, each with the number of queued samples before it (after the previous silence).
    private var silences: [(samplesBefore: Int, count: Int)] = []
    /// Samples queued after the last silence.
    private var tail = 0
    private(set) var count = 0

    mutating func append(_ new: some Collection<Float>) {
        samples.append(contentsOf: new)
        tail += new.count
        count += new.count
    }

    mutating func appendSilence(_ length: Int) {
        let length = min(length, Self.maximumSilence - min(count, Self.maximumSilence))
        guard length > 0 else { return }
        silences.append((tail, length))
        tail = 0
        count += length
    }

    mutating func removeAll() {
        samples.removeAll(keepingCapacity: true)
        silences.removeAll()
        (head, tail, count) = (0, 0, 0)
    }

    /// Up to `wanted` samples, fewer only when the queue runs out.
    mutating func read(_ wanted: Int) -> [Float] {
        let total = min(max(wanted, 0), count)
        var out: [Float] = []
        out.reserveCapacity(total)
        while out.count < total {
            let needed = total - out.count
            let take = min(needed, silences.first?.samplesBefore ?? tail)
            if take > 0 {
                out += samples[head..<(head + take)]
                head += take
                if silences.isEmpty { tail -= take } else { silences[0].samplesBefore -= take }
            } else {
                let silent = min(needed, silences[0].count)
                out += repeatElement(0, count: silent)
                silences[0].count -= silent
                if silences[0].count == 0 { silences.removeFirst() }
            }
        }
        count -= total
        // Compact occasionally rather than shifting the buffer on every read.
        if head > 1 << 20 || head == samples.count {
            samples.removeFirst(head)
            head = 0
        }
        return out
    }
}
