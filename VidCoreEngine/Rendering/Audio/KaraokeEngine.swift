#if os(iOS)
import AVFoundation
import Foundation
import UIKit
import os

/// Owned by SystemAudioRenderer (which serialises changes); both nodes get the same frames, gaps included.
final class KaraokeEngine {
    private let graph = AVAudioEngine()
    let backing = AVAudioPlayerNode()
    let voice = AVAudioPlayerNode()
    let mix = AVAudioMixerNode()
    private var pitch: AVAudioUnitTimePitch?
    private struct Pair {
        let start: AVAudioFramePosition
        let music: AVAudioPCMBuffer
        let vocals: AVAudioPCMBuffer
        var end: AVAudioFramePosition { start + AVAudioFramePosition(music.frameLength) }
    }
    private var scheduled: [Pair] = []
    #if DEBUG
    var probe: KaraokeProbe?
    #endif
    let format: AVAudioFormat
    private var silence: AVAudioPCMBuffer?
    private var origin: Double?
    private var started = false
    /// Finished-buffer end written on the node thread as an independent timeline check.
    private var consumed = OSAllocatedUnfairLock<AVAudioFramePosition>(initialState: 0)
    /// Host time of the latest graph start. Render times from before it are stale.
    private var graphStart: UInt64 = 0
    /// Set while the nodes wait for the graph's first render; call `transport` again shortly.
    private(set) var awaitsRender = false
    private var frames: AVAudioFramePosition = 0
    private var longest: AVAudioFramePosition = 0
    /// The last position read from the node, which reports none once the system stops the graph.
    private var lastPlayed: AVAudioFramePosition = 0
    /// Whether the graph should be running, so a stop the system has yet to announce shows.
    private var expectsRunning = false
    /// Set on posting thread when system reports stop; never cleared—restarted graph looks healthy but plays silence.
    private let halted = OSAllocatedUnfairLock(initialState: false)
    private let changed: @Sendable () -> Void
    private var routeObserver: NSObjectProtocol?
    private var previousDuration: TimeInterval?

    /// The slider needs a short buffer. With no slider on screen, a long one wakes the CPU less.
    var inBackground: Bool {
        didSet { if inBackground != oldValue { requestBuffer() } }
    }
    /// How much audio to keep queued, in seconds of listening. A long buffer needs more in hand.
    private var queueTarget: Double { inBackground ? 1 : 0.2 }

    private func requestBuffer() {
        let session = AVAudioSession.sharedInstance()
        let previous = session.preferredIOBufferDuration
        guard inBackground || session.ioBufferDuration > 0.006 else { return }
        do {
            // A request for more than 4096 frames succeeds but is ignored.
            try session.setPreferredIOBufferDuration(inBackground ? 4096 / max(session.sampleRate, 44_100) : 0.005)
            if previousDuration == nil { previousDuration = previous }
        } catch {
            // The route can keep its own buffer size.
        }
    }

    private func restoreBuffer() {
        guard let previousDuration else { return }
        self.previousDuration = nil
        do { try AVAudioSession.sharedInstance().setPreferredIOBufferDuration(previousDuration) }
        catch { NSLog("Cannot restore audio buffer duration: %@", error.localizedDescription) }
    }

    var master: Float {
        get { graph.mainMixerNode.outputVolume }
        set { graph.mainMixerNode.outputVolume = newValue }
    }

    init(format: AVAudioFormat, inBackground: Bool, changed: @escaping @Sendable () -> Void) throws {
        self.format = format
        self.inBackground = inBackground
        self.changed = changed
        requestBuffer()
        for node in [backing, voice, mix] as [AVAudioNode] { graph.attach(node) }
        graph.connect(backing, to: mix, fromBus: 0, toBus: 0, format: format)
        graph.connect(voice, to: mix, fromBus: 0, toBus: 1, format: format)
        graph.connect(mix, to: graph.mainMixerNode, format: format)
        graph.prepare()
        do { try startGraph() } catch {
            restoreBuffer()
            throw error
        }
        expectsRunning = true
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: graph, queue: nil
        ) { [halted] _ in Self.noteHalt(halted, changed) }
    }

    /// Asks for recovery once, however many times the stop is noticed.
    private static func noteHalt(_ halted: OSAllocatedUnfairLock<Bool>, _ changed: @Sendable () -> Void) {
        let known = halted.withLock { value in
            defer { value = true }
            return value
        }
        if !known { changed() }
    }

    /// Whether the graph was stopped or plays silence, which only a new engine recovers from.
    var isHalted: Bool {
        if expectsRunning, !graph.isRunning || isSilent { Self.noteHalt(halted, changed) }
        return halted.withLock { $0 }
    }

    /// Detects silence from finished callbacks behind the advancing node timeline.
    private var isSilent: Bool {
        guard let time = timeline else { return false }
        let due = min(time, frames) - longest - AVAudioFramePosition(format.sampleRate / 2)
        guard consumed.withLock({ $0 }) < due else { return false }
        if !halted.withLock({ $0 }) { NSLog("Karaoke engine is silent; replacing it") }
        return true
    }

    /// The node's own time, which runs on past the end of the queue.
    private var timeline: AVAudioFramePosition? {
        guard started, graph.isRunning, let render = backing.lastRenderTime else { return nil }
        return backing.playerTime(forNodeTime: render)?.sampleTime
    }

    deinit {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        restoreBuffer()
    }

    func stop() {
        graph.stop()
        backing.stop()
        voice.stop()
        restoreBuffer()
    }

    #if DEBUG
    /// Stops the graph as the system does when the output's format changes.
    func simulateHalt() { graph.stop() }
    var isRunning: Bool { graph.isRunning }
    /// Restarts the graph behind the engine's back. It then reports that it plays, silently.
    func simulateSilence() throws {
        graph.stop()
        try graph.start()
    }
    /// Seconds queued, passed on the node's timeline and consumed.
    var progress: String {
        let time = backing.lastRenderTime.flatMap { backing.playerTime(forNodeTime: $0) }
        let values = [frames, time?.sampleTime ?? -1, consumed.withLock { $0 }].map { Double($0) / format.sampleRate }
        return "queued \(values[0]) timeline \(values[1]) consumed \(values[2])"
    }
    func announceHalt() { NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: graph) }
    #endif

    private func silentBuffer(_ count: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let silence, silence.frameLength == count { return silence }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { return nil }
        buffer.frameLength = count
        for channel in 0..<Int(format.channelCount) {
            buffer.floatChannelData?[channel].update(repeating: 0, count: Int(count))
        }
        silence = buffer
        return buffer
    }

    func schedule(_ music: AVAudioPCMBuffer, _ vocal: AVAudioPCMBuffer?, pts: Double) -> Bool {
        guard music.format == format, let singing = vocal ?? silentBuffer(music.frameLength),
              singing.format == format, singing.frameLength == music.frameLength else { return false }
        if let time = timeline, time - frames > AVAudioFramePosition(format.sampleRate / 2) {
            // If the queue fell behind node time, these and following buffers would be dropped; clear and go on.
            NSLog("Karaoke queue fell %.2f s behind", Double(time - frames) / format.sampleRate)
            clearSchedule()
            origin = pts
        }
        if origin == nil { origin = pts }
        let played = playedFrames
        while let first = scheduled.first, first.end <= played { scheduled.removeFirst() }
        longest = max(longest, AVAudioFramePosition(music.frameLength))
        scheduled.append(Pair(start: frames, music: music, vocals: singing))
        let time = AVAudioTime(sampleTime: frames, atRate: format.sampleRate)
        let consumed = consumed
        let end = frames + AVAudioFramePosition(music.frameLength)
        backing.scheduleBuffer(music, at: time, completionCallbackType: .dataConsumed) { _ in
            consumed.withLock { $0 = max($0, end) }
        }
        voice.scheduleBuffer(singing, at: time)
        frames += AVAudioFramePosition(music.frameLength)
        return true
    }

    func transport(playing: Bool, rate: Double) throws {
        awaitsRender = false
        if !playing {
            // Look for a stop first, as it can't be told from a pause afterwards.
            if !isHalted, graph.isRunning {
                _ = playedFrames
                graph.pause()
            }
            expectsRunning = false
            return
        }
        // Recovery is on its way. Restarting this graph would play silence.
        guard !isHalted else { return }
        let needsPitch = rate != 1
        if needsPitch != (pitch != nil) { try changePitchPath(rate: rate) }
        if let pitch, pitch.rate != Float(rate) { pitch.rate = Float(rate) }
        if !graph.isRunning {
            // On a device the timeline runs through pause; resuming would drop audio, so requeue from pause sample.
            let queue = started ? try unplayed() : nil
            if queue != nil { clearSchedule() }
            try startGraph()
            if let queue { try reschedule(queue) }
        }
        expectsRunning = true
        guard !started, frames > 0 else { return }
        let lead = max(0.025, 2 * AVAudioSession.sharedInstance().ioBufferDuration)
        let start: AVAudioTime
        if let render = backing.lastRenderTime, render.isSampleTimeValid, render.isHostTimeValid, render.hostTime >= graphStart {
            let offset = AVAudioFramePosition((lead * format.sampleRate).rounded())
            start = AVAudioTime(sampleTime: render.sampleTime + offset, atRate: format.sampleRate)
        } else if AVAudioTime.seconds(forHostTime: mach_absolute_time() - graphStart) < 0.5 {
            // After pause last render is pre-pause; host timestamps start nodes samples apart, so wait for render.
            awaitsRender = true
            return
        } else {
            start = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: lead))
        }
        backing.play(at: start)
        voice.play(at: start)
        started = true
    }

    private func startGraph() throws {
        graphStart = mach_absolute_time()
        try graph.start()
    }

    private var playedFrames: AVAudioFramePosition {
        guard let time = timeline else { return lastPlayed }
        lastPlayed = min(frames, max(lastPlayed, time))
        return lastPlayed
    }

    private var rate: Double { pitch.map { Double($0.rate) } ?? 1 }

    /// Whether enough is queued beyond rendered frames; playback clock follows heard audio (Bluetooth/AirPlay delayed).
    var hasPreroll: Bool {
        Double(frames - playedFrames) / format.sampleRate / rate >= queueTarget
    }

    /// The media time being heard now, allowing for the route's delay after rendering.
    var position: Double? {
        guard started, graph.isRunning, let origin,
              let render = backing.lastRenderTime, render.isHostTimeValid,
              let time = backing.playerTime(forNodeTime: render) else { return nil }
        var latency = AVAudioSession.sharedInstance().outputLatency + (pitch?.latency ?? 0)
        #if DEBUG
        latency += probe?.extraLatency ?? 0
        #endif
        // The render time belongs to a whole buffer, so allow for the time since.
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let elapsed = now - AVAudioTime.seconds(forHostTime: render.hostTime)
        let heard = Double(time.sampleTime) / format.sampleRate + (elapsed - latency) * rate
        // Let the clock continue through a timestamp gap or the end of input.
        guard heard < Double(frames) / format.sampleRate else { return nil }
        return origin + max(0, heard)
    }

    /// Queued audio from the next unheard sample on, to carry over to another graph.
    func unplayed() throws -> (pts: Double, pairs: [(music: AVAudioPCMBuffer, vocals: AVAudioPCMBuffer)]) {
        let played = playedFrames
        let pairs = try scheduled.filter { $0.end > played }.map { pair in
            let skip = Int(max(0, played - pair.start))
            return (music: try suffix(pair.music, skipping: skip), vocals: try suffix(pair.vocals, skipping: skip))
        }
        return ((origin ?? 0) + Double(played) / format.sampleRate, pairs)
    }

    // Bypassed time-pitch adds latency; re-prime nodes from same next sample after reconnecting (no seek/model run).
    private func changePitchPath(rate: Double) throws {
        let queue = try unplayed()
        graph.stop()
        clearSchedule()
        #if DEBUG
        if probe != nil { mix.removeTap(onBus: 0) }
        #endif
        graph.disconnectNodeOutput(mix)
        if let pitch { graph.detach(pitch) }
        pitch = nil
        if rate == 1 {
            graph.connect(mix, to: graph.mainMixerNode, format: format)
        } else {
            let node = AVAudioUnitTimePitch()
            node.rate = Float(rate)
            graph.attach(node)
            graph.connect(mix, to: node, format: format)
            graph.connect(node, to: graph.mainMixerNode, format: format)
            pitch = node
        }
        graph.prepare()
        try startGraph()
        #if DEBUG
        probe?.install(on: mix)
        #endif
        try reschedule(queue)
    }

    /// Stops both nodes, which starts their timelines again from zero.
    private func clearSchedule() {
        backing.stop()
        voice.stop()
        started = false
        frames = 0
        lastPlayed = 0
        consumed = OSAllocatedUnfairLock(initialState: 0)
        scheduled.removeAll(keepingCapacity: true)
    }

    private func reschedule(_ queue: (pts: Double, pairs: [(music: AVAudioPCMBuffer, vocals: AVAudioPCMBuffer)])) throws {
        if origin != nil { origin = queue.pts }
        for pair in queue.pairs {
            guard schedule(pair.music, pair.vocals, pts: queue.pts) else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    private func suffix(_ buffer: AVAudioPCMBuffer, skipping count: Int) throws -> AVAudioPCMBuffer {
        guard count > 0 else { return buffer }
        let length = buffer.frameLength - AVAudioFrameCount(count)
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
              let source = buffer.floatChannelData, let target = copy.floatChannelData else {
            throw CocoaError(.fileReadCorruptFile)
        }
        copy.frameLength = length
        for c in 0..<Int(format.channelCount) {
            target[c].update(from: source[c] + count, count: Int(length))
        }
        return copy
    }
}

/// Session/app events; tokens set once, handlers arrive on posting thread and must hop to renderer.
final class MusicSessionObservation {
    enum Event: Sendable { case interrupted, reset, background(Bool) }
    private var tokens = [NSObjectProtocol]()

    init(notify: @escaping @Sendable (Event) -> Void) {
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if type == AVAudioSession.InterruptionType.began.rawValue { notify(.interrupted) }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { _ in
                notify(.reset)
            },
            // Locking the screen also sends the app to the background.
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
                notify(.background(true))
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
                notify(.background(false))
            }
        ]
    }

    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}

extension SystemAudioRenderer {
    /// Takes the unused sample renderer off the clock before the music engine plays. While it is attached,
    /// every clock change restarts the session's AirPlay stream, which can then stay silent.
    func removeIdleRenderer() async {
        guard let renderer, !isRendererRemoved else { return }
        if await synchronizer.removeRenderer(renderer, at: .invalid) { isRendererRemoved = true }
    }

    /// Puts the renderer back on the clock before anything is queued on it.
    func restoreIdleRenderer() {
        guard let renderer, isRendererRemoved else { return }
        isRendererRemoved = false
        synchronizer.addRenderer(renderer)
    }

    /// Chooses music engine for this timeline; failed start falls back to PCM until next flush.
    func scheduleMusic(_ pairs: [(AVAudioPCMBuffer, AVAudioPCMBuffer?, Double)], canStart: Bool) -> Bool {
        guard !vocals.engineUnavailable, let format = pairs.first?.0.format else { return false }
        guard !format.isInterleaved, format.commonFormat == .pcmFormatFloat32,
              (1...2).contains(format.channelCount) else {
            disableMusicEngine()
            return false
        }
        if vocals.engine == nil {
            guard canStart else { return false }
            do {
                vocals.engine = try makeMusicEngine(format)
                followStemFade()
            } catch {
                disableMusicEngine()
                NSLog("Karaoke engine unavailable: %@", error.localizedDescription)
                return false
            }
        }
        guard let engine = vocals.engine else { return false }
        for (music, voice, pts) in pairs {
            #if DEBUG
            if let voice { vocals.probe?.mark(music, voice) }
            #endif
            guard engine.schedule(music, voice, pts: pts) else {
                disableMusicEngine()
                return false
            }
        }
        applyMusicTransport()
        return vocals.engine != nil
    }

    private func makeMusicEngine(_ format: AVAudioFormat) throws -> KaraokeEngine {
        observeMusicSession()
        let engine = try KaraokeEngine(format: format, inBackground: vocals.inBackground) { [weak self] in
            Task {
                // Disconnecting headphones also pauses the player; let that land before recovering so nothing plays.
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    return
                }
                await self?.recoverMusic()
            }
        }
        engine.master = vocals.master
        engine.voice.volume = vocals.gain
        #if DEBUG
        if let probe = vocals.probe {
            engine.probe = probe
            engine.master = 0
            probe.install(on: engine.mix)
        }
        #endif
        return engine
    }

    private func observeMusicSession() {
        guard vocals.session == nil else { return }
        vocals.session = MusicSessionObservation { [weak self] event in
            Task { await self?.handle(event) }
        }
    }

    private func handle(_ event: MusicSessionObservation.Event) {
        switch event {
        case .interrupted:
            // The player pauses. Starting again now would fail, so wait for the next play.
            if vocals.engine != nil { vocals.recoversOnPlay = true }
        case .reset:
            recoverMusic(always: true)
        case .background(let inBackground):
            vocals.inBackground = inBackground
            replaceEngineIfSuspendable()
            vocals.engine?.inBackground = inBackground
        }
    }

    /// System stops graph on format change/interruption/media reset; restarting alone plays silence, so carry queue.
    private func recoverMusic(always: Bool = false) {
        guard let old = vocals.engine, !vocals.recoversOnPlay, always || old.isHalted else { return }
        // Activating the session while paused would stop another app's audio.
        guard karaokeTransport.withLock({ $0.playing }) else {
            vocals.recoversOnPlay = true
            return
        }
        do {
            let queue = try old.unplayed()
            old.stop()
            try AVAudioSession.sharedInstance().setActive(true)
            let engine = try makeMusicEngine(old.format)
            for pair in queue.pairs {
                guard engine.schedule(pair.music, pair.vocals, pts: queue.pts) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            vocals.engine = engine
            applyMusicTransport()
        } catch {
            NSLog("Karaoke engine did not recover: %@", error.localizedDescription)
            disableMusicEngine()
        }
    }

    /// iOS suspends backgrounded paused apps and deactivates their session (unannounced since iOS 16), risking silence.
    private func replaceEngineIfSuspendable() {
        guard vocals.inBackground, vocals.engine != nil, !karaokeTransport.withLock({ $0.playing }) else { return }
        vocals.recoversOnPlay = true
    }

    /// Follows transport changes; playing performs any deferred recovery.
    func musicTransportChanged() {
        if vocals.recoversOnPlay, karaokeTransport.withLock({ $0.playing }) {
            vocals.recoversOnPlay = false
            recoverMusic(always: true)
        } else {
            applyMusicTransport()
            replaceEngineIfSuspendable()
        }
    }

    func applyMusicTransport() {
        guard let engine = vocals.engine, !vocals.recoversOnPlay else { return }
        let state = karaokeTransport.withLock { $0 }
        do {
            try engine.transport(playing: state.playing, rate: state.rate)
            if engine.awaitsRender, !vocals.retriesStart {
                vocals.retriesStart = true
                Task {
                    do { try await Task.sleep(for: .milliseconds(3)) } catch {}
                    vocals.retriesStart = false
                    applyMusicTransport()
                }
            }
        } catch {
            NSLog("Karaoke playback failed: %@", error.localizedDescription)
            disableMusicEngine()
        }
    }

    private func disableMusicEngine() {
        vocals.engine?.stop()
        vocals.engine = nil
        vocals.engineUnavailable = true
        vocals.stopObserving()
        vocals.gain = vocals.target
    }
}
#endif
