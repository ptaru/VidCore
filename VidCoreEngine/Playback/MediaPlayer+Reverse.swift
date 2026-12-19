import Foundation

public enum PlaybackDirection: Hashable, Sendable {
    case forward
    case backward
}

extension MediaPlayer {
    public var canReversePlayback: Bool {
        canStepFrame && duration.isFinite && duration > 0
    }

    /// Changes the direction at the playhead while preserving the play/pause state.
    public func setPlaybackDirection(_ direction: PlaybackDirection) async {
        guard !Task.isCancelled, direction != playbackDirection, canReversePlayback else { return }

        let wasPlaying = isPlaying
        let position = wasPlaying && playbackDirection == .forward
            ? min(duration, max(0, playbackClock.getCurrentTime()))
            : currentTime
        playbackDirection = direction
        // Selecting a direction at EOF should leave Replay available.
        guard state != .finished else { return }
        currentTime = position

        if direction == .forward {
            // The reverse decoder leaves demuxing ahead of the displayed picture.
            // An accurate seek restores the forward video, audio and subtitle queues.
            await performDiscreteSeek(to: position, forceDecode: true)
        } else if wasPlaying {
            startReversePlayback(restartAtBoundary: false)
        }
    }

    func startReversePlayback(restartAtBoundary: Bool = true) {
        guard let decoder else { return }
        cancelPlaybackTransitions()
        let previous = reversePlaybackTask
        previous?.cancel()
        let boundary = playbackRange.lowerBound
        let start = restartAtBoundary && currentTime <= boundary
            ? playbackRange.upperBound : currentTime
        let sourceStart = currentFrame.flatMap {
            $0.presentationTime == start ? $0.sourcePresentationTime : nil
        } ?? start

        state = .playing
        pendingPlay = false
        stopTimeUpdates()
        audioOutput.setPlaybackState(isPlaying: false, rate: playbackRate)

        reversePlaybackTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await playbackClock.pause()
            await stopTasks()
            guard !Task.isCancelled else { return }
            renderer?.flush()
            await worker.resetQueues()
            guard !Task.isCancelled else { return }
            await runReversePlayback(from: sourceStart, at: start, decoder: decoder)
        }
    }

    private func runReversePlayback(from sourceStart: Double, at start: Double, decoder: MediaDecoder) async {
        // Pictures decoded by earlier steps stay available, and stepping after a pause continues from these.
        guard let buffer = reusableFrameStepBuffer(for: decoder) ?? MediaDecoder.FrameStepBuffer(decoder: decoder) else {
            state = .paused
            return
        }
        frameStepBuffer = buffer
        defer {
            if Task.isCancelled { decoder.clearDemuxAbort() }
        }

        let clock = ContinuousClock()
        do {
            try await withTaskCancellationHandler {
                var lastTime = start
                var lastPresentation = clock.now
                var batch = try await buffer.fill(before: sourceStart, lowerBound: playbackRange.lowerBound)
                var presentedSinceWrap = false

                while true {
                    try Task.checkCancellation()
                    if let oldest = batch.frames.first {
                        let lowerBound = playbackRange.lowerBound
                        async let earlier = buffer.fill(before: oldest.sourcePresentationTime, lowerBound: lowerBound)
                        cacheScrubSubtitles(batch.subtitles)
                        while let frame = batch.frames.popLast() {
                            guard frame.sourcePresentationTime >= (playbackRange.lowerBound) else { break }
                            let interval = Duration.seconds(max(0, lastTime - frame.presentationTime) / playbackRate)
                            let deadline = lastPresentation + interval
                            try await clock.sleep(until: deadline)
                            try Task.checkCancellation()
                            await playbackClock.seek(to: frame.presentationTime)
                            try Task.checkCancellation()
                            await renderFrame(frame)
                            lastTime = frame.presentationTime
                            let now = clock.now
                            // Keep normal render overhead out of the cadence, but re-anchor after a stall.
                            lastPresentation = now > deadline + interval ? now : deadline
                            presentedSinceWrap = true
                        }
                        batch = try await earlier
                    } else if let range = loopRange, presentedSinceWrap || lastTime != range.upperBound {
                        lastTime = range.upperBound
                        lastPresentation = clock.now
                        presentedSinceWrap = false
                        batch = try await buffer.fill(before: lastTime, lowerBound: range.lowerBound)
                    } else {
                        let end = playbackRange.lowerBound
                        await playbackClock.seek(to: end)
                        try Task.checkCancellation()
                        currentTime = end
                        updateSubtitles(for: end)
                        state = .paused
                        return
                    }
                }
            } onCancel: {
                decoder.requestDemuxAbort()
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            state = .error(.decodingFailed(error.localizedDescription))
        }
    }
}
