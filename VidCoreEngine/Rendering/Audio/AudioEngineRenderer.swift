// PTS-based audio output for app extensions (e.g., Quick Look).

import AVFoundation
import Foundation
import os

public actor AudioEngineRenderer: AudioRendering {
    public nonisolated let isEnabled: Bool = true

    nonisolated private let engine = AVAudioEngine()
    nonisolated private let playerNode = AVAudioPlayerNode()
    nonisolated private let timePitch = AVAudioUnitTimePitch()
    private var configuredFormat: AVAudioFormat?
    private var isPlaying: Bool = false
    private var pendingPlay: Bool = false

    private var startPTS: Double?
    private var firstEnqueuedPTS: Double?

    private var enqueuedBufferCount: Int = 0
    private var queueGeneration = 0
    private var reachedEndOfInput = false

    private let minimumBufferCount: Int = 3

    var hasPlayedQueuedAudio: Bool { enqueuedBufferCount == 0 }

    public init() {
        engine.attach(playerNode)
        engine.attach(timePitch)
        timePitch.rate = 1.0
        engine.connect(playerNode, to: timePitch, format: nil)
        engine.connect(timePitch, to: engine.mainMixerNode, format: nil)
        startEngineIfNeeded()
    }

    public nonisolated var isReadyForMoreMediaData: Bool {
        // AVAudioPlayerNode has no backpressure; accept buffers freely.
        true
    }

    public func waitUntilReady() async -> Bool {
        return true
    }

    /// The latest requested volume; the actor hop applies this, not its argument, so
    /// out-of-order tasks still end at the latest value.
    private nonisolated let requestedVolume = OSAllocatedUnfairLock(initialState: Float(1))

    public nonisolated func setVolume(_ volume: Float) {
        requestedVolume.withLock { $0 = volume }
        Task { await applyRequestedVolume() }
    }

    private func applyRequestedVolume() {
        _setVolume(requestedVolume.withLock { $0 })
    }

    public func enqueue(_ buffer: sending AVAudioPCMBuffer, pts: Double, volume: Float) async {
        _enqueue(buffer, pts: pts, volume: volume)
    }

    public func enqueueBatch(_ frames: sending [(AVAudioPCMBuffer, Double)], volume: Float) async {
        for (buffer, pts) in frames {
            _enqueue(buffer, pts: pts, volume: volume)
        }
    }

    private func _setVolume(_ volume: Float) {
        playerNode.volume = max(0.0, min(volume, 1.0))
    }

    private func decrementBufferCount(generation: Int) {
        guard generation == queueGeneration else { return }
        enqueuedBufferCount -= 1
    }

    private func _enqueue(_ buffer: AVAudioPCMBuffer, pts: Double, volume: Float) {
        configureIfNeeded(for: buffer.format)
        startEngineIfNeeded()
        playerNode.volume = max(0.0, min(volume, 1.0))
        if firstEnqueuedPTS == nil {
            firstEnqueuedPTS = pts
        }

        let generation = queueGeneration
        enqueuedBufferCount += 1
        playerNode.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) {
            [weak self] _ in
            Task { await self?.decrementBufferCount(generation: generation) }
        }
        startNodeIfReady()
    }

    public func flushPending() async {
        reachedEndOfInput = true
        startNodeIfReady()
    }

    private func startNodeIfReady() {
        guard pendingPlay, !isPlaying, enqueuedBufferCount > 0,
            enqueuedBufferCount >= minimumBufferCount || startPTS != nil || reachedEndOfInput
        else { return }
        playerNode.play()
        isPlaying = true
        if startPTS == nil { startPTS = firstEnqueuedPTS }
    }

    public func flush() async {
        playerNode.stop()
        playerNode.reset()

        isPlaying = false
        pendingPlay = false
        queueGeneration &+= 1
        enqueuedBufferCount = 0
        reachedEndOfInput = false
        startPTS = nil
        firstEnqueuedPTS = nil
    }

    /// The latest requested playback state; the actor hop applies this, not its arguments, so
    /// out-of-order tasks still end at the latest state.
    private nonisolated let requestedPlaybackState = OSAllocatedUnfairLock(
        initialState: (isPlaying: false, rate: 1.0)
    )

    public nonisolated func setPlaybackState(isPlaying: Bool, rate: Double) {
        requestedPlaybackState.withLock { $0 = (isPlaying: isPlaying, rate: rate) }
        Task {
            await applyRequestedPlaybackState()
        }
    }

    private func applyRequestedPlaybackState() {
        let state = requestedPlaybackState.withLock { $0 }
        _setPlaybackState(isPlaying: state.isPlaying, rate: state.rate)
    }

    private func _setPlaybackState(isPlaying: Bool, rate: Double) {
        self.pendingPlay = isPlaying
        let clampedRate = max(0.25, min(rate, 4.0))
        self.timePitch.rate = Float(clampedRate)
        self.startEngineIfNeeded()

        if isPlaying {
            startNodeIfReady()
        } else if self.isPlaying {
            self.playerNode.pause()
            self.isPlaying = false
        }
    }

    private func configureIfNeeded(for format: AVAudioFormat) {
        if let configured = configuredFormat, formatsMatch(configured, format) {
            return
        }

        queueGeneration &+= 1
        enqueuedBufferCount = 0
        firstEnqueuedPTS = nil
        startPTS = nil
        isPlaying = false
        engine.stop()
        playerNode.stop()
        playerNode.reset()
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(timePitch)
        engine.connect(playerNode, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        configuredFormat = format
        startEngineIfNeeded()
    }

    nonisolated private func startEngineIfNeeded() {
        if engine.isRunning { return }
        do {
            try engine.start()
        } catch {
        }
    }

    private func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }

    public func currentPlaybackPTS() async -> Double? {
        guard isPlaying, enqueuedBufferCount > 0, let startPTS = startPTS else {
            return nil
        }

        // playerTime(forNodeTime:) gives the most accurate samples played since play().
        guard let lastRenderTime = playerNode.lastRenderTime,
            let playerTime = playerNode.playerTime(forNodeTime: lastRenderTime)
        else {
            return startPTS
        }

        let elapsedSeconds = Double(playerTime.sampleTime) / playerTime.sampleRate
        let currentPTS = startPTS + elapsedSeconds

        return currentPTS
    }
}
