import Accelerate
import AVFoundation
import MediaCore

extension SystemAudioRenderer {
    /// Fades in ~5 ms on the first PCM buffer after flush so a mid-waveform seek doesn't pop.
    func applyFadeInIfNeeded(to buffer: AVAudioPCMBuffer) {
        let format = buffer.format
        guard format.commonFormat == .pcmFormatFloat32 else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return }

        let fadeFrames = min(frameCount, max(1, Int((format.sampleRate * 0.005).rounded())))
        let denom = Float(fadeFrames)
        if format.isInterleaved {
            guard let rawData = buffer.mutableAudioBufferList.pointee.mBuffers.mData else { return }
            let samples = rawData.bindMemory(to: Float.self, capacity: frameCount * channelCount)
            for i in 0..<fadeFrames {
                let gain = Float(i) / denom
                let base = i * channelCount
                for ch in 0..<channelCount {
                    samples[base + ch] *= gain
                }
            }
        } else if let channels = buffer.floatChannelData {
            for ch in 0..<channelCount {
                let ptr = channels[ch]
                for i in 0..<fadeFrames {
                    ptr[i] *= Float(i) / denom
                }
            }
        }
    }

    static func pcmSample(_ renderBuffer: AVAudioPCMBuffer, _ formatDescription: CMAudioFormatDescription,
                          _ presentationTime: CMTime) -> CMSampleBuffer? {
        var sampleBuffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: CMItemCount(renderBuffer.frameLength),
            presentationTimeStamp: presentationTime,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )

        guard status == noErr, let sbuf = sampleBuffer else { return nil }

        // Copy into an owned CMBlockBuffer so the CMSampleBuffer is self-contained.
        let copyStatus = CMSampleBufferSetDataBufferFromAudioBufferList(
            sbuf,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            bufferList: renderBuffer.audioBufferList
        )
        guard copyStatus == noErr else { return nil }

        let readyStatus = CMSampleBufferSetDataReady(sbuf)
        guard readyStatus == noErr else { return nil }

        return sbuf
    }
}

/// Owned solely by SystemAudioRenderer; gain and timeline drive the second renderer/node.
final class KaraokeOutput {
    private(set) var renderer: AVSampleBufferAudioRenderer?
    private var flush: SpatialFlushObservation?
    #if os(macOS)
    var route: SpatialRouteObservation?
    #elseif os(iOS)
    #if DEBUG
    var probe: KaraokeProbe?
    #endif
    var engine: KaraokeEngine?
    var engineUnavailable = false
    /// Kept across engines, as each track makes its own.
    var session: MusicSessionObservation?
    var inBackground = false
    /// Set when the engine was interrupted, or stopped or in the background while paused, so the next play replaces it.
    var recoversOnPlay = false
    var retriesStart = false
    #endif
    private var end: CMTime = .invalid
    private(set) var master: Float = 1
    var gain: Float = 1 {
        didSet {
            renderer?.volume = master * gain
            #if os(iOS)
            engine?.voice.volume = gain
            #endif
        }
    }
    var timeline: StemFadeTimeline?
    var target: Float = 1
    private var observation: (clock: AVSampleBufferRenderSynchronizer, token: Any)?

    deinit { stopObserving() }

    func observe(_ clock: AVSampleBufferRenderSynchronizer, tick: @escaping @Sendable (CMTime) -> Void) {
        guard observation == nil, timeline != nil else { return }
        #if os(iOS)
        guard engine != nil else { return }
        #else
        guard renderer != nil else { return }
        #endif
        let token = clock.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 100),
                                                  queue: DispatchQueue(label: "com.player.VocalFade"), using: tick)
        observation = (clock, token)
    }

    func stopObserving() {
        if let observation { observation.clock.removeTimeObserver(observation.token) }
        observation = nil
    }

    func setMaster(_ volume: Float) {
        master = volume
        #if os(iOS)
        engine?.master = volume
        #endif
        renderer?.volume = master * gain
    }

    func enqueue(_ sample: CMSampleBuffer, on clock: AVSampleBufferRenderSynchronizer,
                 recover: @escaping @Sendable (Double?) -> Void) -> Bool {
        #if os(macOS)
        if renderer == nil {
            let output = AVSampleBufferAudioRenderer()
            output.audioTimePitchAlgorithm = .spectral
            output.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
            output.volume = master * gain
            if let uid = AudioOutputRouting.rendererDeviceUID() { output.audioOutputDeviceUniqueID = uid }
            clock.addRenderer(output)
            renderer = output
            flush = SpatialFlushObservation(renderer: output, notify: recover)
        }
        if renderer?.status == .failed { renderer?.flush() }
        // The music renderer paces both. Refusing here would leave its audio with no vocal half.
        guard let renderer else { return false }
        renderer.enqueue(sample)
        guard renderer.status != .failed else { return false }
        end = sample.presentationTimeStamp + sample.duration
        return true
        #else
        return false
        #endif
    }

    func hasDrained(at now: CMTime) -> Bool {
        // Recovery may replay up to 50 ms behind the playhead.
        end.isValid && (now - end).seconds > 0.05
    }

    func combine(_ voice: AVAudioPCMBuffer, into backing: AVAudioPCMBuffer) {
        guard let src = voice.floatChannelData, let dst = backing.floatChannelData else { return }
        var level = gain
        for channel in 0..<Int(backing.format.channelCount) {
            let input = voice.format.isInterleaved ? src[0] + channel : src[channel]
            let output = backing.format.isInterleaved ? dst[0] + channel : dst[channel]
            vDSP_vsma(input, voice.stride, &level, output, backing.stride, output, backing.stride,
                      vDSP_Length(backing.frameLength))
        }
    }

    func detach(from clock: AVSampleBufferRenderSynchronizer) {
        stopObserving()
        flush = nil
        #if os(macOS)
        route = nil
        #elseif os(iOS)
        engine?.stop()
        engine = nil
        engineUnavailable = false
        recoversOnPlay = false
        #endif
        if let renderer {
            renderer.flush()
            clock.removeRenderer(renderer, at: .invalid, completionHandler: nil)
        }
        renderer = nil
        end = .invalid
    }
}

extension SystemAudioRenderer {
    func enqueueVoice(_ voice: AVAudioPCMBuffer, _ format: CMAudioFormatDescription,
                      _ time: CMTime) -> CMSampleBuffer? {
        guard let sample = Self.pcmSample(voice, format, time) else { return nil }
        let accepted = vocals.enqueue(sample, on: synchronizer) { [weak self] time in
            Task { await self?.recoverSamples(at: time) }
        }
        #if os(macOS)
        followVocalRoute()
        #endif
        followStemFade()
        return accepted ? sample : nil
    }

    var liveStemVolume: Float? { vocals.renderer?.volume }

    func setLiveStem(gain: Float, timeline: StemFadeTimeline?) -> Double? {
        vocals.stopObserving()
        vocals.target = min(1, max(0, gain))
        vocals.timeline = timeline
        #if os(iOS)
        if vocals.engineUnavailable {
            vocals.gain = vocals.target
            return nil
        }
        #endif
        guard let timeline else {
            vocals.gain = vocals.target
            return nil
        }
        let now = synchronizer.currentTime().seconds
        if gain == 1 {
            let fade = StemFade(target: 1, from: vocals.gain, delay: 0)
            timeline.record(fade, pts: now, offset: 0, duration: fade.end)
        } else {
            vocals.gain = 1
        }
        followStemFade()
        return gain == 1 ? now : nil
    }

    func followStemFade() {
        vocals.observe(synchronizer) { [weak self] _ in
            Task { await self?.advanceStemFade() }
        }
    }

    private func advanceStemFade() {
        // Read the latest request and current time, including after a rapid reversal.
        guard let sample = vocals.timeline?.sample(at: synchronizer.currentTime().seconds) else { return }
        vocals.gain = sample.finished ? vocals.target : sample.gain
        if sample.finished {
            vocals.stopObserving()
            vocals.timeline = nil
        }
    }

    #if os(macOS)
    func followVocalRoute() {
        guard vocals.route == nil else { return }
        vocals.route = SpatialRouteObservation(device: nil) { [weak self] _ in
            Task { await self?.routeVocals() }
        }
    }

    private func routeVocals() {
        if let output = vocals.renderer, let uid = AudioOutputRouting.rendererDeviceUID(),
           output.audioOutputDeviceUniqueID != uid {
            output.audioOutputDeviceUniqueID = uid
        }
    }
    #endif
}

#if os(macOS)
/// macOS system renderer queues up to a second mixed before a karaoke tap; replace queued audio once stems are ready.
extension SystemAudioRenderer {
    static func silence(like buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let silence = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        silence.frameLength = buffer.frameLength
        for audio in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
            if let data = audio.mData { memset(data, 0, Int(audio.mDataByteSize)) }
        }
        return silence
    }

    /// Slices are 20 ms: renderer commits fixed counts, so 4096-frame buffers leave 0.8 s unreplaceable vs 0.3 s here.
    private static let sliceDuration = 0.02

    /// Cuts a decoded buffer short enough for the queue to be replaced close to the playhead.
    static func slices(_ buffer: AVAudioPCMBuffer) -> [AVAudioPCMBuffer] {
        let length = Int(buffer.format.sampleRate * sliceDuration)
        let total = Int(buffer.frameLength)
        guard !buffer.format.isInterleaved, let source = buffer.floatChannelData, length > 0, total > length else { return [buffer] }
        var slices: [AVAudioPCMBuffer] = []
        for start in stride(from: 0, to: total, by: length) {
            let count = min(length, total - start)
            guard let slice = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(count)),
                  let target = slice.floatChannelData else { return [buffer] }
            slice.frameLength = AVAudioFrameCount(count)
            for channel in 0..<Int(buffer.format.channelCount) {
                target[channel].update(from: source[channel] + start, count: count)
            }
            slices.append(slice)
        }
        return slices
    }

    /// The media times of the queued audio starting at least `lead` media seconds from now.
    func queuedSpan(after lead: Double) -> (start: Double, end: Double)? {
        let start = synchronizer.currentTime().seconds + lead
        guard let first = sampleHistory.first(where: { $0.sample.presentationTimeStamp.seconds >= start }),
              let last = sampleHistory.last else { return nil }
        return (first.sample.presentationTimeStamp.seconds, last.endTime)
    }

    /// Splits queued audio from `start` between the two renderers, returning the mixer position or
    /// nil with the queue unchanged when `start` is too close to what is playing.
    func splitQueue(from start: Double, stem: String, configuration: StemMixConfiguration,
                    position: StemMixer.Position) async -> StemMixer.Position? {
        guard let renderer, let voice = vocals.renderer, replayTask == nil, !waitsInterrupted, !isSplittingQueue,
              let index = sampleHistory.firstIndex(where: { $0.sample.presentationTimeStamp.seconds >= start }),
              sampleHistory[index...].allSatisfy({ $0.voice != nil }) else { return nil }
        let generation = flushGeneration
        let time = sampleHistory[index].sample.presentationTimeStamp
        isSplittingQueue = true
        defer {
            isSplittingQueue = false
            if recoversAfterSplit {
                recoversAfterSplit = false
                recoverSamples(at: nil)
            }
        }
        // Prepare everything first, as playback is catching up once the queue is cut.
        var position = position
        var replacements: [(sample: CMSampleBuffer, voice: CMSampleBuffer)] = []
        for old in sampleHistory[index...] {
            guard let new = split(old, stem: stem, configuration: configuration, position: &position) else { return nil }
            replacements.append(new)
        }
        let voiceCut = await Self.cut(voice, from: time)
        guard generation == flushGeneration else { return nil }
        let musicCut = voiceCut ? await Self.cut(renderer, from: time) : false
        guard generation == flushGeneration else { return nil }
        guard voiceCut, musicCut else {
            if voiceCut { for old in sampleHistory[index...] { old.voice.map(voice.enqueue) } }
            return nil
        }
        for (offset, new) in replacements.enumerated() {
            voice.enqueue(new.voice)
            renderer.enqueue(new.sample)
            sampleHistory[index + offset].sample = new.sample
            sampleHistory[index + offset].voice = new.voice
        }
        return position
    }

    private static func cut(_ renderer: AVSampleBufferAudioRenderer, from time: CMTime) async -> Bool {
        await withCheckedContinuation { continuation in
            renderer.flush(fromSourceTime: time) { continuation.resume(returning: $0) }
        }
    }

    /// The two renderers' samples add up to the original mix, whatever was split before.
    private func split(_ old: AudioSample, stem: String, configuration: StemMixConfiguration,
                       position: inout StemMixer.Position) -> (sample: CMSampleBuffer, voice: CMSampleBuffer)? {
        guard let voice = old.voice, let mix = Self.planar(old.sample), let removed = Self.planar(voice),
              mix.format == removed.format, mix.frameLength == removed.frameLength,
              let data = mix.floatChannelData, let added = removed.floatChannelData else { return nil }
        for channel in 0..<Int(mix.format.channelCount) {
            vDSP_vadd(data[channel], 1, added[channel], 1, data[channel], 1, vDSP_Length(mix.frameLength))
        }
        let time = old.sample.presentationTimeStamp
        guard let singing = StemMixer.split(mix, pts: time.seconds, stem: stem, configuration: configuration,
                                            position: &position) else { return nil }
        let music = makeSystemRenderBuffer(mix)
        guard let format = makeFormatDescription(for: music.format),
              let sample = Self.pcmSample(music, format, time),
              let vocal = Self.pcmSample(makeSystemRenderBuffer(singing), format, time) else { return nil }
        return (sample, vocal)
    }

    /// Queued samples are interleaved Float32; the mixer works on separate channels.
    private static func planar(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sample.formatDescription else { return nil }
        let source = AVAudioFormat(cmAudioFormatDescription: description)
        let count = AVAudioFrameCount(sample.numSamples)
        guard source.commonFormat == .pcmFormatFloat32, source.isInterleaved,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count) else { return nil }
        input.frameLength = count
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(count), into: input.mutableAudioBufferList) == noErr else { return nil }
        let format = source.channelLayout.map {
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source.sampleRate, interleaved: false, channelLayout: $0)
        } ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source.sampleRate,
                           channels: source.channelCount, interleaved: false)
        guard let format, let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let from = input.floatChannelData, let to = output.floatChannelData else { return nil }
        output.frameLength = count
        var gain: Float = 1
        for channel in 0..<Int(format.channelCount) {
            vDSP_vsmul(from[0] + channel, input.stride, &gain, to[channel], 1, vDSP_Length(count))
        }
        return output
    }
}
#endif
