import AVFoundation
import Foundation
import MediaCore

extension PlaybackWorker {
    /// Starts/updates/stops stem mix; returns media time where return fade can start.
    func updateStemMix(_ configuration: StemMixConfiguration?, clock: PlaybackClock?) async -> Double? {
        karaokeClock = clock
        let queuedEnd = stemMixer?.position.queuedEnd
        #if os(macOS)
        splitLead = Self.minimumSplitLead
        #endif
        if let configuration {
            if stemMixer != nil {
                stemMixer?.update(configuration)
            } else {
                stemMixer = StemMixer(configuration)
            }
        } else {
            stemMixer = nil
        }
        liveStem = nil
        if let system = audioOutput as? SystemAudioRenderer {
            if clock != nil, let configuration {
                // One vocal fader controls entire difference signal; arbitrary panel mixes need per-stem
                // software mixer.
                let changed = configuration.levels.gains.filter { $0.value != 1 }
                if changed.count <= 1, let stem = configuration.fadingIn ?? changed.keys.first,
                   changed.keys.allSatisfy({ $0 == stem }), ["vocal", "vocals"].contains(stem.lowercased()) {
                    liveStem = stem
                }
            }
            let gain = liveStem.flatMap { configuration?.levels.gain($0) } ?? 1
            let timeline = liveStem == nil ? nil : configuration?.timeline
            if timeline != nil {
                // Start as soon as separated audio reaches speakers; return is renderer-driven even without more input.
                stemMixer?.position.envelope = gain == 1 ? nil : StemFade(target: gain, delay: 0)
            }
            if let start = await system.setLiveStem(gain: gain, timeline: timeline) {
                return start
            }
        }
        return queuedEnd
    }

    /// Stems ready before any audio queued: apply from first buffer.
    func startFromStems() async {
        #if os(macOS)
        // Resuming keeps the queue, which `splitQueueIfReady` replaces.
        if liveStem != nil, let system = audioOutput as? SystemAudioRenderer, await system.queuedSpan(after: 0) != nil { return }
        #endif
        stemMixer?.reset()
    }

    #if os(macOS)
    static let minimumSplitLead = 0.3

    /// Splits queued audio once stems ready/karaoke on instead of playing it out; runs on audio loop, the
    /// only place queuing audio.
    private func splitQueueIfReady(rate: Double) async {
        guard splitLead < 1, let stem = liveStem, let mixer = stemMixer, mixer.configuration.levels.gain(stem) < 1,
              let system = audioOutput as? SystemAudioRenderer else { return }
        let position = mixer.position
        // Either the queue ends unseparated, or it is separated but a new fade has yet to begin.
        guard position.wet == 0 || (position.wet == 1 && position.envelope != nil && position.elapsed == 0) else { return }
        let lead = rate == 0 ? splitLead - Self.minimumSplitLead : splitLead * max(1, rate)
        guard let queued = await system.queuedSpan(after: lead), queued.end - queued.start > 0.02,
              mixer.configuration.store.covers(queued.start, queued.end - 0.01) else { return }
        var configuration = mixer.configuration
        // The curve is recorded only once the renderers accept the change.
        configuration.timeline = nil
        let result = await system.splitQueue(from: queued.start, stem: stem, configuration: configuration, position: position)
        // A newer request can arrive while the renderers are being cut. It keeps its own fade.
        guard let current = stemMixer, current.configuration.store === configuration.store else { return }
        guard let result else {
            splitLead += 0.05
            return
        }
        guard current.configuration.timeline?.id == mixer.configuration.timeline?.id else {
            stemMixer?.position.wet = result.wet
            return
        }
        if let fade = position.envelope {
            mixer.configuration.timeline?.record(fade, pts: queued.start, offset: position.elapsed,
                                                 duration: queued.end - queued.start)
        }
        stemMixer?.position = result
        splitLead = Self.minimumSplitLead
    }
    #endif

    /// Amortise decoder hops while keeping each mix decision to about 90 ms for AAC.
    var audioBatchSize: Int { karaokeClock == nil ? 32 : 4 }

    /// Waits before mixing so a tap can still affect this packet; clock only starts after audio priming.
    func waitForMixWindow(pts: Double, clock: PlaybackClock, primed: Bool, queue: PacketQueue) async {
        while !Task.isCancelled, !isPausedForSeek, karaokeClock != nil {
            #if os(macOS)
            await splitQueueIfReady(rate: clock.rate)
            #endif
            let rate = clock.rate
            let lead = (pts - clock.getCurrentTime()) / max(1, rate)
            let wait = lead - 0.20
            guard wait.isFinite, wait > 0 else { return }
            // Short software queue can be below system renderer minimum; never pace decoder while route needs samples.
            if let system = audioOutput as? SystemAudioRenderer, await !system.hasKaraokePreroll { return }
            if rate == 0 {
                // Leave enough queued for startup, and let a pause reach its safe boundary.
                if !primed { return }
                if await queue.suspended { return }
            }
            try? await Task.sleep(for: .seconds(min(0.02, max(0.001, wait))))
        }
    }

    func enqueueMixedAudio(_ frames: sending [(AVAudioPCMBuffer, Double)], volume: Float) async {
        #if DEBUG && os(iOS)
        await (audioOutput as? SystemAudioRenderer)?.stallIfAsked()
        #endif
        if let stem = liveStem, let mixer = stemMixer, let system = audioOutput as? SystemAudioRenderer {
            var position = mixer.position
            let pairs = frames.map { buffer, pts in
                let voice = StemMixer.split(buffer, pts: pts, stem: stem,
                                            configuration: mixer.configuration, position: &position)
                return (buffer, voice, pts)
            }
            stemMixer?.position = position
            await system.enqueueKaraoke(pairs)
            return
        }
        if let mixer = stemMixer {
            var position = mixer.position
            StemMixer.mix(frames, configuration: mixer.configuration, position: &position)
            stemMixer?.position = position
        }
        // Keep the same outputs while karaoke is off or stems are still loading.
        if karaokeClock != nil, let system = audioOutput as? SystemAudioRenderer {
            await system.enqueueKaraoke(frames.map { ($0.0, nil, $0.1) })
            return
        }
        await audioOutput.enqueueBatch(frames, volume: volume)
    }
}
