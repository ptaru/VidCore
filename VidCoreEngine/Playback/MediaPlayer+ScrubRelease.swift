import Foundation

extension MediaPlayer {
    func launchCommittedSeek(to time: Double?, frameStep: FrameStepDirection?) {
        let released = ContinuousClock.now
        scrubReleaseStages = [:]
        let previousTask = currentSeekTask
        let preparation = scrubPreparationTask
        let generation = scrubGeneration
        previousTask?.cancel()
        currentSeekTask = Task { [weak self] in
            _ = await previousTask?.result
            await preparation?.value
            guard !Task.isCancelled, let self, scrubGeneration == generation else { return }
            scrubReleaseStages["waitMs"] = released.millisecondsElapsed
            await commitScrub(to: time, frameStep: frameStep)
        }
    }

    private func commitScrub(to time: Double?, frameStep: FrameStepDirection?) async {
        guard let decoder else { return }
        do {
            let target: Double
            if frameStep != nil {
                let frame = renderer?.presentedFrame ?? currentFrame
                guard let frame, frame.sourcePresentationTime.isFinite else { return }
                target = frame.sourcePresentationTime
                if let frameStep, try await stepFromFrameStepBuffer(frameStep, from: target, decoder: decoder) {
                    return
                }
                renderer?.flush()
            } else {
                guard let time, let clamped = clampedScrubTime(time) else {
                    throw MediaPlayerError.seekFailed
                }
                target = clamped
            }

            frameStepBuffer = nil
            let session = activeScrubSession
            activeScrubSession = nil
            if frameStep == nil, let session,
                let fastFrame = try await decoder.commitScrubSession(session, at: target)
            {
                try Task.checkCancellation()
                scrubReleaseStages["cachedCommit"] = 1
                try await displayScrubFrame(fastFrame, at: target)
                return
            }

            // The preview task has stopped. Keep the clock paused while the full seek
            // rebuilds the decoder runway, audio and subtitles behind the cached picture.
            if frameStep == nil, let session,
                let cached = decoder.releasePreview(session, at: target, displayedPTS: renderer?.presentedFrame?.sourcePresentationTime)
            {
                try Task.checkCancellation()
                await renderFrame(cached, playbackTime: target, isPreview: true)
                try Task.checkCancellation()
            }

            if frameStep == nil, isSliderScrub, let session {
                let start = ContinuousClock.now
                if let resumed = try await decoder.finishSliderDecode(session, at: target) {
                    try Task.checkCancellation()
                    scrubReleaseStages["continuedMs"] = start.millisecondsElapsed
                    try await displayScrubFrame(resumed, at: target)
                    return
                }
            }

            let frame = try await decoder.seek(to: target, preview: false, frameStep: frameStep)
            try Task.checkCancellation()
            if let timing = decoder.withLock({ decoder.lastSeekBreakdown }) {
                scrubReleaseStages["anchorMs"] = timing.anchorMilliseconds
                scrubReleaseStages["decodeMs"] = timing.decodeMilliseconds
                scrubReleaseStages["frames"] = timing.decodedFrames.map(Double.init)
                scrubReleaseStages["anchorDistance"] = timing.anchorDistance
                scrubReleaseStages["subtitlePrerollMs"] = timing.subtitlePrerollMilliseconds
            }
            let rebuild = ContinuousClock.now
            try await rebuildSubtitles(afterSeeking: decoder)
            try Task.checkCancellation()
            scrubReleaseStages["rebuildMs"] = rebuild.millisecondsElapsed
            if let frame {
                let displayTime = frameStep == nil ? target : frame.presentationTime
                try await displayScrubFrame(frame, at: displayTime)
            } else {
                currentTime = target
                updateSubtitles(for: target)
                await playbackClock.seek(to: target)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            clearSubtitleFrames()
            state = .error(.seekFailed)
        }
    }
}

extension MediaDecoder {
    /// Preview task has exited and cleared its I/O abort; continue only a dense decode close to the target with usable playback preroll.
    func finishSliderDecode(_ session: DecodedScrubSession, at target: Double) async throws -> VideoFrame? {
        guard let active = session.activeSegment, active.isCommitClean, !active.isSparse,
            !active.atEnd, let last = active.frames.last?.presentationTime,
            target >= last, target - last <= DecodedScrubSession.reverseAudioSeconds,
            session.cachedFrame(at: target) == nil, withLock({ subtitleDecoders.isEmpty })
        else { return nil }

        if !usesExternalAudio, videoInfo.audioCodecName != nil {
            let preroll = await demuxerActor.audioSeekPreroll()
            guard session.retainsAudioForCommit, let floor = active.audioFloor,
                floor <= target - preroll + 0.001 else { return nil }
        }
        // Avoid continuing across a cheaper random access point.
        if target - last > 0.25, let next = await demuxerActor.nextKeyframeTime(after: last), next <= target {
            return nil
        }
        do {
            let deadline = ContinuousClock.now + .milliseconds(650)
            while ContinuousClock.now < deadline {
                let result = try await scrubPreview(to: target, session: session)
                if case .frame = result {
                    return try await commitScrubSession(session, at: target)
                }
            }
        } catch {
            // A failed preview can fall back to a normal seek, never after cancellation or takeover.
            try Task.checkCancellation()
        }
        return nil
    }
}
