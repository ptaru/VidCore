import Accelerate
@preconcurrency import AVFoundation
import Foundation

/// Reads a file's audio track as mono 16 kHz samples for speech recognition: the centre channel of surround
/// tracks when asked, otherwise a downmix. Video is never decoded.
///
/// An actor so that several readers of one file (one per stretch of it) decode and resample in parallel.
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
    /// Resampled samples not yet returned, from `pendingStart`.
    private var pending: [Float] = []
    private var pendingStart = 0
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

    /// Moves to `time`; the next samples returned start there.
    func seek(to time: Double) async throws {
        let preroll = await decoder.demuxerActor.audioSeekPreroll()
        try await decoder.demuxerActor.seek(to: max(0, time - preroll))
        await decoder.decoderActor?.flushCodecBuffers()
        converter?.reset()
        decimationInput.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        pendingStart = 0
        position = max(0, time)
        reachedEnd = false
        skipBefore = position
        nextSourceTime = nil
    }

    /// Up to `seconds` of samples from `position`; fewer only at the end of the audio.
    func read(seconds: Double) async throws -> [Float] {
        let wanted = Int(seconds * Self.sampleRate)
        while pending.count - pendingStart < wanted, !reachedEnd {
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
        let count = min(wanted, pending.count - pendingStart)
        let out = Array(pending[pendingStart..<(pendingStart + count)])
        pendingStart += count
        // Compact occasionally rather than shifting the buffer on every read.
        if pendingStart > 1 << 20 || pendingStart == pending.count {
            pending.removeFirst(pendingStart)
            pendingStart = 0
        }
        position += Double(count) / Self.sampleRate
        return out
    }

    private func append(_ pcm: AVAudioPCMBuffer, at pts: Double) {
        let rate = pcm.format.sampleRate
        var mono = monoSamples(pcm)
        var start = pts
        // Drop audio before the seek target.
        if start < skipBefore {
            let drop = min(mono.count, Int(((skipBefore - start) * rate).rounded()))
            mono.removeFirst(drop)
            start += Double(drop) / rate
        }
        guard !mono.isEmpty else { return }
        if let expected = nextSourceTime {
            let gap = start - expected
            if gap > 0.02 {
                mono.insert(contentsOf: [Float](repeating: 0, count: Int((gap * rate).rounded())), at: 0)
            } else if gap < -0.02 {
                let overlap = min(mono.count, Int((-gap * rate).rounded()))
                mono.removeFirst(overlap)
            }
        } else if start > skipBefore + 0.02 {
            // Audio starts after the seek target: pad so sample times stay true.
            mono.insert(contentsOf: [Float](repeating: 0, count: Int(((start - skipBefore) * rate).rounded())), at: 0)
        }
        nextSourceTime = (nextSourceTime ?? skipBefore) + Double(mono.count) / rate
        resample(mono, rate: rate)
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
            pending.append(contentsOf: mono)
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
        let first = pending.count
        pending.append(contentsOf: repeatElement(0, count: outputs))
        pending.withUnsafeMutableBufferPointer { out in
            vDSP_desamp(
                decimationInput, 3, Self.decimationFilter, out.baseAddress! + first,
                vDSP_Length(outputs), vDSP_Length(taps))
        }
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
                pending.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
            }
            if status != .haveData { break }
        }
    }
}
