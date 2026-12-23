#if DEBUG && os(iOS)
import AVFoundation
import MediaCore
import os
import QuartzCore

/// Device diagnostic: mixes two constant signals before a muted master; compares requested vs matching sample
/// host time.
final class KaraokeProbe: Sendable {
    private struct Reading: Sendable {
        var requested: Double = 0
        var expected: Float = 0
        var delay: Double?
    }
    /// Pretends the route is slower, as Bluetooth and AirPlay are.
    private let latency = OSAllocatedUnfairLock(initialState: 0.0)
    var extraLatency: Double {
        get { latency.withLock { $0 } }
        set { latency.withLock { $0 = newValue } }
    }
    /// Seconds decoding still has to stall for.
    private let stall = OSAllocatedUnfairLock(initialState: 0.0)
    func stallDecoding(_ seconds: Double) { stall.withLock { $0 = seconds } }
    func takeStall() -> Double { stall.withLock { let value = $0; $0 = 0; return value } }
    /// Host time at which the mixer last put out a sound.
    private let sounded = OSAllocatedUnfairLock(initialState: 0.0)
    var lastSound: Double { sounded.withLock { $0 } }
    private let reading = OSAllocatedUnfairLock(initialState: Reading())

    func install(on node: AVAudioMixerNode) {
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, when in
            guard let self, when.isHostTimeValid, let data = buffer.floatChannelData?[0] else { return }
            if data[Int(buffer.frameLength) - 1] != 0 {
                let host = AVAudioTime.seconds(forHostTime: when.hostTime)
                sounded.withLock { $0 = host }
            }
            let check = reading.withLock { $0 }
            guard check.requested > 0, check.delay == nil else { return }
            let start = AVAudioTime.seconds(forHostTime: when.hostTime)
            for i in 0..<Int(buffer.frameLength) where abs(data[i] - check.expected) < 0.0001 {
                let delay = start + Double(i) / buffer.format.sampleRate - check.requested
                guard delay >= 0 else { continue }
                reading.withLock {
                    if $0.requested == check.requested { $0.delay = delay * 1000 }
                }
                break
            }
        }
    }

    func mark(_ music: AVAudioPCMBuffer, _ vocals: AVAudioPCMBuffer) {
        for channel in 0..<Int(music.format.channelCount) {
            music.floatChannelData?[channel].update(repeating: 0.03125, count: Int(music.frameLength))
            vocals.floatChannelData?[channel].update(repeating: 0.125, count: Int(vocals.frameLength))
        }
    }

    func expect(_ gain: Float) {
        reading.withLock {
            $0 = Reading(requested: AVAudioTime.seconds(forHostTime: mach_absolute_time()),
                         expected: 0.03125 + 0.125 * gain)
        }
    }

    var delay: Double? { reading.withLock { $0.delay } }
}

extension SystemAudioRenderer {
    func installProbe(_ probe: KaraokeProbe) { vocals.probe = probe }

    func simulateHalt(stops: Bool, announces: Bool) {
        guard let engine = vocals.engine else { return }
        if stops { engine.simulateHalt() }
        if announces { engine.announceHalt() }
    }

    func simulateSilence() throws { try vocals.engine?.simulateSilence() }

    func stallIfAsked() async {
        guard let seconds = vocals.probe?.takeStall(), seconds > 0 else { return }
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
    }

    func renderedMusic() throws -> (pts: Double, queued: Double)? {
        guard let engine = vocals.engine else { return nil }
        let queue = try engine.unplayed()
        let format = engine.format
        return (queue.pts, queue.pairs.reduce(0) { $0 + Double($1.music.frameLength) } / format.sampleRate)
    }

    func karaokeState() -> String {
        guard let engine = vocals.engine else { return "no engine, unavailable \(vocals.engineUnavailable)" }
        let ready = renderer?.isReadyForMoreMediaData == true
        return "rate \(synchronizer.rate) running \(engine.isRunning) halted \(engine.isHalted) position "
            + "\(engine.position ?? -1) \(engine.progress) rebuilds \(vocals.recoversOnPlay) preroll \(engine.hasPreroll) ready \(ready)"
    }

    func karaokeSkew() -> Int? {
        guard let engine = vocals.engine, let render = engine.backing.lastRenderTime,
              let music = engine.backing.playerTime(forNodeTime: render),
              let voice = engine.voice.playerTime(forNodeTime: render) else { return nil }
        return Int(voice.sampleTime - music.sampleTime)
    }
}

extension MediaPlayer {
    public func enableKaraokeProbe() async {
        // Without a view the clock starts at once. Wait as a presenter showing no video does.
        playbackClock.setStartAnchor {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return nil }
            return nil
        }
        await (audioOutput as? SystemAudioRenderer)?.installProbe(karaokeProbe)
    }

    /// Simulates system stop on output change; pass false to separate stop and announcement.
    public func simulateOutputChange(stops: Bool = true, announces: Bool = true) async {
        await (audioOutput as? SystemAudioRenderer)?.simulateHalt(stops: stops, announces: announces)
    }

    /// Suspension stops the paused engine, and nothing announces it.
    public func simulateSuspension() async {
        await simulateOutputChange(announces: false)
    }

    public func simulateSilence() async throws {
        try await (audioOutput as? SystemAudioRenderer)?.simulateSilence()
    }

    public func stallDecoding(_ seconds: Double) { karaokeProbe.stallDecoding(seconds) }

    /// Seconds since the mixer last put out a sound.
    public var silentFor: Double {
        AVAudioTime.seconds(forHostTime: mach_absolute_time()) - karaokeProbe.lastSound
    }

    /// Clock trail vs rendering and queued seconds after two seconds with `extraLatency`; returns (lag, queued).
    public func measureKaraokeLag(extraLatency: Double) async throws -> (lag: Double, queued: Double)? {
        karaokeProbe.extraLatency = extraLatency
        defer { karaokeProbe.extraLatency = 0 }
        try await Task.sleep(for: .seconds(2))
        guard let state = try await (audioOutput as? SystemAudioRenderer)?.renderedMusic() else { return nil }
        return (state.pts - playbackClock.getCurrentTime(), state.queued)
    }

    public func karaokeState() async -> String {
        await (audioOutput as? SystemAudioRenderer)?.karaokeState() ?? "no output"
    }

    public func karaokeSkew() async -> Int? {
        await (audioOutput as? SystemAudioRenderer)?.karaokeSkew()
    }

    /// Longest playback-clock hold over a second, in ms; fades sample the clock so a hold steps the slider.
    public func measureClockHold() async throws -> Double {
        let start = CACurrentMediaTime()
        var last = playbackClock.getCurrentTime()
        var moved = start
        var now = start
        var hold = 0.0
        while now - start < 1 {
            try await Task.sleep(for: .milliseconds(4))
            now = CACurrentMediaTime()
            let time = playbackClock.getCurrentTime()
            if time != last { moved = now }
            last = time
            hold = max(hold, now - moved)
        }
        return hold * 1000
    }

    public func measureKaraokeGain(_ gain: Float, stem: String) async throws -> Double? {
        karaokeProbe.expect(gain)
        var levels = stemLevels
        levels.gains[stem] = gain
        setStemLevels(levels)
        for _ in 0..<100 {
            if let value = karaokeProbe.delay { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }
}
#endif
