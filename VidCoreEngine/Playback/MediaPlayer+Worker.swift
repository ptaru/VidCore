import Foundation

@MainActor
protocol PlaybackWorkerDelegate: AnyObject, Sendable {
    func workerDidRenderVideoFrame(_ frame: VideoFrame)
    func workerDidDecodeSubtitle(_ subtitle: SubtitleFrame)
    func workerDidChangeSpatialLayout(session: UUID) async
    func workerDidDetectAudio()
    func workerDidRouteAudio(decoded: Bool)
    func workerDidFailDemux(_ message: String)
    func workerDidSubmitEndOfStream(at time: Double?)
    func workerRefreshDebugStats(videoPTS: Double?) async
}

extension MediaPlayer: PlaybackWorkerDelegate {
    func workerDidRenderVideoFrame(_ frame: VideoFrame) {
        updateDolbyVisionEnhancementLayer(from: frame)
        if pendingPlay, playbackDirection == .forward {
            pendingPlay = false
            Task {
                guard state == .playing, playbackDirection == .forward else { return }
                await playbackClock.play(rate: playbackRate)
            }
        }
        if isDebugOverlayVisible || currentFrame == nil {
            currentFrame = frame
        }
    }

    func workerDidDecodeSubtitle(_ subtitle: SubtitleFrame) {
        guard let index = subtitle.streamIndex else { return }
        subtitles[index, default: []].append(subtitle)
        if let count = subtitles[index]?.count, count > 100 {
            subtitles[index]?.removeFirst(count - 100)
        }
    }

    func workerDidChangeSpatialLayout(session: UUID) async {
        let generation = seekRequestGeneration
        guard await worker.hasSpatialSession(session), generation == seekRequestGeneration,
              !isScrubbing, !isSwitchingVideoTrack, playbackDirection == .forward,
              state == .playing || state == .paused else { return }
        await performDiscreteSeek(to: currentTime, forceDecode: true)
    }

    func workerDidRouteAudio(decoded: Bool) {
        decodesAudio = decoded
    }

    func workerDidDetectAudio() {
        hasAudio = true
        // Audio may start before video (or be audio-only); start the clock then.
        if pendingPlay, playbackDirection == .forward {
            pendingPlay = false
            Task {
                guard state == .playing, playbackDirection == .forward else { return }
                await playbackClock.play(rate: playbackRate)
            }
        }
    }

    func workerDidFailDemux(_ message: String) {
        guard playbackDirection == .forward, state == .playing || state == .paused else { return }
        cancelPlaybackTransitions()
        state = .error(.decodingFailed(message))
        pendingPlay = false
        stopTimeUpdates()
        audioOutput.setPlaybackState(isPlaying: false, rate: playbackRate)
        Task { await playbackClock.pause() }
        Task { await audioOutput.flush() }
    }

    func workerDidSubmitEndOfStream(at time: Double?) {
        guard playbackDirection == .forward, state == .playing || state == .paused else { return }
        presentationEnd = time ?? playbackClock.getCurrentTime()
    }

    func finishIfPresentationEnded(at time: Double) async {
        guard state == .playing, let presentationEnd, time >= presentationEnd else { return }
        if let fallback = audioOutput as? AudioEngineRenderer {
            guard await fallback.hasPlayedQueuedAudio,
                state == .playing, self.presentationEnd == presentationEnd else { return }
        }
        self.presentationEnd = nil
        cancelPlaybackTransitions()
        state = .finished
        stopTimeUpdates()
        audioOutput.setPlaybackState(isPlaying: false, rate: playbackRate)
        await playbackClock.pause()
    }

    func workerRefreshDebugStats(videoPTS: Double?) async {
        await refreshDebugStats(videoPTS: videoPTS)
    }
}
