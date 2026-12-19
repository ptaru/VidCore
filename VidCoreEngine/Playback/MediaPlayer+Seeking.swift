import Foundation

extension MediaPlayer {
    public var canStepFrame: Bool {
        guard canSeek, !isSwitchingVideoTrack, !isScrubbing, (videoInfo?.width ?? 0) > 0, (videoInfo?.height ?? 0) > 0 else {
            return false
        }
        switch state {
        case .ready, .playing, .paused, .finished: return true
        default: return false
        }
    }

    public func stepFrame(_ direction: FrameStepDirection) async {
        guard canStepFrame, !Task.isCancelled else { return }
        startScrub(keepsFrameStepBuffer: true)
        wasPlayingBeforeScrub = false
        await completeScrub(frameStep: direction)
    }

    public func stepFramePreview(_ direction: FrameStepDirection) {
        guard !isSwitchingVideoTrack, let decoder,
            (videoInfo?.width ?? 0) > 0, (videoInfo?.height ?? 0) > 0
        else { return }

        if frameStepUpdates == nil {
            guard !isScrubbing else { return }
            switch state {
            case .ready, .playing, .paused, .finished, .scrubbing: break
            default: return
            }
            guard let initialFrame = renderer?.presentedFrame ?? currentFrame,
                initialFrame.sourcePresentationTime.isFinite
            else { return }

            let initialSourcePTS = initialFrame.sourcePresentationTime
            renderer?.flush()
            startScrub(keepsFrameStepBuffer: true)
            wasPlayingBeforeScrub = false

            let (updates, continuation) = AsyncStream.makeStream(
                of: FrameStepDirection.self, bufferingPolicy: .bufferingNewest(1)
            )
            frameStepUpdates = continuation
            let preparation = scrubPreparationTask
            let generation = scrubGeneration
            currentSeekTask = Task { [weak self] in
                await preparation?.value
                guard !Task.isCancelled else { return }
                await self?.previewFrameStep(
                    updates, from: initialSourcePTS, decoder: decoder, generation: generation
                )
            }
        }

        pendingFrameStepDirection = direction
        frameStepUpdates?.yield(direction)
    }

    public func endFrameStepPreview() async {
        guard !isSwitchingVideoTrack, isScrubbing else { return }
        let fallbackDirection = scrubTarget == nil ? pendingFrameStepDirection : nil
        pendingFrameStepDirection = nil
        if fallbackDirection == nil, frameStepBuffer != nil {
            // Stay on the stepped picture; the next play rebuilds the playback queues.
            scrubTarget = nil
            await completeScrub(holdsSteppedFrame: true)
        } else {
            await completeScrub(frameStep: fallbackDirection)
        }
    }

    // MARK: - Public Scrubbing API

    /// Pauses playback, stops the decode loop and prepares for rapid coalesced seeking; use `scrub(to:)` to update.
    public func beginScrub() async {
        guard !isSwitchingVideoTrack else { return }
        startScrub()
        await scrubPreparationTask?.value
    }

    public func startScrub(prefersBufferedVideo: Bool = false, keepsFrameStepBuffer: Bool = false) {
        guard canSeek, let decoder, !isScrubbing else { return }
        if !keepsFrameStepBuffer { frameStepBuffer = nil }
        cancelPlaybackTransitions()
        let reverseTask = reversePlaybackTask
        reverseTask?.cancel()
        let previousPreparation = scrubPreparationTask
        let previousSeek = currentSeekTask
        previousSeek?.cancel()
        scrubUpdates?.finish()
        scrubUpdates = nil
        frameStepUpdates?.finish()
        frameStepUpdates = nil
        pendingFrameStepDirection = nil
        currentSeekTask = nil
        scrubGeneration &+= 1
        let generation = scrubGeneration
        isScrubbing = true
        sliderRequests = ScrubTraversal()
        scrubTarget = nil
        activeScrubSession = nil
        // Controls refresh at up to 100 ms, and system video/Metal can show different frames at handoff.
        let visible = prefersBufferedVideo ? renderer?.thumbnailFrame : nil
        let origin: Double
        if state == .playing, let visible, let time = clampedScrubTime(visible.presentationTime) {
            // Start inside the visible frame so equal movements in either
            // direction cross the same number of frame boundaries.
            let fps = decoder.videoInfo.frameRate
            let step = fps.isFinite && fps > 0 ? 1 / fps : 0
            origin = clampedScrubTime(visible.presentationTime + step / 2) ?? time
        } else {
            origin = currentTime
        }
        surfaceScrub = prefersBufferedVideo ? SurfaceScrub(decoder: decoder, time: origin) : nil
        if let surfaceScrub, let surfaceHistory {
            surfaceScrub.history = surfaceHistory
            surfaceHistory.attach(to: surfaceScrub, decoder: decoder)
        }
        bufferedScrubLastPositionUpdate = nil
        isSliderScrub = !prefersBufferedVideo
        if let target = renderer as? VideoPresentationTarget {
            if let surfaceScrub {
                surfaceScrub.window.insert(target.metal.surfaceSeed())
                if let visible { surfaceScrub.window.insert([visible]) }
            }
            target.beginScrubPresentation(
                window: surfaceScrub?.window, slider: isSliderScrub && !keepsFrameStepBuffer
            )
        }
        if state != .scrubbing {
            wasPlayingBeforeScrub = (state == .playing)
        }
        state = .scrubbing
        pendingPlay = false
        stopTimeUpdates()

        let preparation = Task { [weak self] in
            await reverseTask?.value
            _ = await previousSeek?.result
            await previousPreparation?.value
            guard let self, scrubGeneration == generation else { return }
            await playbackClock.pause()
            guard scrubGeneration == generation else { return }
            audioOutput.setPlaybackState(isPlaying: false, rate: playbackRate)
            await stopTasks()
            guard scrubGeneration == generation else { return }
            // Every scrub seek flushes the decoder, which switches it to low latency.
            await decoder.videoDecoderActor?.setPrefersLowLatency(true)
            guard scrubGeneration == generation else { return }
            if let surfaceScrub, let target = renderer as? VideoPresentationTarget {
                surfaceScrub.window.insert(target.metal.surfaceSeed())
                target.metal.discardPlaybackQueue()
            } else {
                renderer?.flush()
            }
            // Previews can still use decoded cues at their new timestamps.
            cancelSubtitleRendering()
        }
        scrubPreparationTask = preparation
    }

    /// Designed for frequent calls (slider drags); the preview worker keeps only the latest pending position.
    public func scrub(to time: Double) {
        scrub(to: time, fromSlider: true)
    }

    @_spi(Benchmark) public func scrubSurface(to time: Double) {
        scrub(to: time, fromSlider: false, previewUpdateInterval: .milliseconds(50))
    }

    func scrub(to time: Double, fromSlider: Bool, previewUpdateInterval: Duration = .zero) {
        guard !isSwitchingVideoTrack, isScrubbing, let decoder, let target = clampedScrubTime(time) else { return }
        let modeChanged = isSliderScrub != fromSlider
        isSliderScrub = fromSlider
        guard target != scrubTarget || modeChanged else { return }
        if modeChanged {
            sliderRequests = ScrubTraversal()
            (renderer as? VideoPresentationTarget)?.endScrubPresentation()
        }
        if fromSlider {
            sliderRequests.append(target)
            if modeChanged {
                surfaceScrub = nil
                (renderer as? VideoPresentationTarget)?.beginScrubPresentation(slider: true)
            }
        } else {
            if surfaceScrub == nil {
                surfaceScrub = SurfaceScrub(decoder: decoder, time: scrubTarget ?? currentTime)
                activeScrubSession = nil
            }
            if modeChanged { (renderer as? VideoPresentationTarget)?.beginScrubPresentation(window: surfaceScrub?.window) }
            surfaceScrub?.window.move(to: target)
            if let surfaceScrub, !surfaceScrub.window.frames.isEmpty {
                publishSurface(surfaceScrub)
            }
            let now = ContinuousClock.now
            if bufferedScrubLastPositionUpdate.map({ now - $0 >= previewUpdateInterval }) ?? true {
                currentTime = target
                updateSubtitles(for: target)
                bufferedScrubLastPositionUpdate = now
            }
        }
        scrubTarget = target
        if scrubUpdates == nil {
            let previousTask: Task<Void, Never>?
            if frameStepUpdates != nil {
                frameStepUpdates?.finish()
                frameStepUpdates = nil
                pendingFrameStepDirection = nil
                previousTask = currentSeekTask
                previousTask?.cancel()
            } else {
                previousTask = nil
            }
            let (updates, continuation) = AsyncStream.makeStream(
                of: Double.self, bufferingPolicy: .bufferingNewest(1)
            )
            scrubUpdates = continuation
            let preparation = scrubPreparationTask
            let generation = scrubGeneration
            currentSeekTask = Task { [weak self] in
                _ = await previousTask?.result
                await preparation?.value
                guard !Task.isCancelled else { return }
                await self?.previewScrub(updates, decoder: decoder, generation: generation)
            }
        }
        scrubUpdates?.yield(target)
    }

    public func endScrub() async {
        guard !isSwitchingVideoTrack else { return }
        await completeScrub()
    }

    func completeScrub(frameStep: FrameStepDirection? = nil, holdsSteppedFrame: Bool = false) async {
        guard isScrubbing else { return }

        let generation = scrubGeneration
        isScrubbing = false
        if !isSliderScrub, scrubTarget == nil { scrubTarget = currentTime }
        let history = wasPlayingBeforeScrub ? [] : surfaceScrub?.window.pausedHistory() ?? []
        surfaceScrub = nil
        scrubUpdates?.finish()
        scrubUpdates = nil
        frameStepUpdates?.finish()
        frameStepUpdates = nil
        pendingFrameStepDirection = nil

        // The release seek's flush restores frame threading for playback. A release that
        // continues the scrub's decode keeps low latency until the next seek.
        let target = scrubTarget
        await decoder?.videoDecoderActor?.setPrefersLowLatency(false)
        guard scrubGeneration == generation else { return }
        if target != nil || frameStep != nil {
            launchCommittedSeek(to: target, frameStep: frameStep)
        } else if !holdsSteppedFrame {
            currentSeekTask?.cancel()
        }
        scrubTarget = nil
        let seek = currentSeekTask
        await scrubPreparationTask?.value
        _ = await seek?.result
        guard scrubGeneration == generation else { return }
        (renderer as? VideoPresentationTarget)?.endScrubPresentation()
        scrubPreparationTask = nil
        currentSeekTask = nil

        await worker.resetQueues()
        guard scrubGeneration == generation else { return }

        let hasErrorState: Bool = {
            if case .error = state { return true }
            return false
        }()
        if !hasErrorState {
            if wasPlayingBeforeScrub, playbackDirection == .backward {
                startReversePlayback(restartAtBoundary: false)
            } else if wasPlayingBeforeScrub {
                let clampedRate = max(0.1, min(playbackRate, 32.0))
                state = .playing
                pendingPlay = false
                audioOutput.setPlaybackState(isPlaying: true, rate: clampedRate)
                let primeVideo = (videoInfo?.width ?? 0) > 0 && (videoInfo?.height ?? 0) > 0
                await worker.start(primeVideo: primeVideo, primeAudio: hasAudio)
                await worker.waitForPrime(timeout: .milliseconds(150))
                guard scrubGeneration == generation, state == .playing, playbackDirection == .forward,
                    !Task.isCancelled else {
                    return
                }
                await playbackClock.play(rate: clampedRate)
                startTimeUpdates()
            } else {
                state = .paused
                if !holdsSteppedFrame, frameStep == nil { prepareSurfaceHistory(cached: history) }
            }
        }
    }

    // MARK: - Internal Workers

    func clampedScrubTime(_ time: Double) -> Double? {
        guard time.isFinite else { return nil }
        guard duration > 0 else { return max(0, time) }
        let range = playbackRange
        return max(range.lowerBound, min(time, range.upperBound))
    }

    private func publishSurface(_ surface: SurfaceScrub) {
        guard isScrubbing, surfaceScrub === surface, !isSliderScrub else { return }
        if let target = renderer as? VideoPresentationTarget {
            target.beginScrubPresentation()
            target.metal.publishSurface(surface.window)
        } else if let frame = surface.window.picture(at: surface.window.target) {
            renderer?.display(frame)
        }
    }

    private func previewScrub(
        _ updates: AsyncStream<Double>, decoder: MediaDecoder, generation: UInt64
    ) async {
        defer {
            if Task.isCancelled { decoder.clearDemuxAbort() }
        }
        await withTaskCancellationHandler {
            var displayedPTS = (renderer?.presentedFrame ?? currentFrame)?.presentationTime
            for await latestRequest in updates {
                guard scrubGeneration == generation, isScrubbing, !Task.isCancelled else { return }
                if !isSliderScrub {
                    guard let surface = surfaceScrub else { continue }
                    publishSurface(surface)
                    do {
                        try await surface.fill { self.publishSurface(surface) }
                    } catch is CancellationError {
                        return
                    } catch {
                        // Retain the last picture. Reposition on the next gesture sample.
                        if surfaceScrub === surface { surfaceScrub = nil }
                    }
                    continue
                }
                let turn = sliderRequests.turn
                guard scrubTarget == latestRequest else { continue }
                let target = latestRequest

                if activeScrubSession == nil {
                    activeScrubSession = decoder.makeScrubSession(retainAudioForCommit: hasAudio && !decoder.usesExternalAudio)
                }
                let session = activeScrubSession
                do {
                    // Refine until the target changes; a held scrub keeps decoding toward it.
                    repeat {
                        let frame: VideoFrame?
                        let progress: VideoFrame?
                        var needsMore = false
                        if let session {
                            let preparing = sliderRequests.preparingRelease
                            let skipsUnreferenced = !preparing && !sliderRequests.steady
                            switch try await decoder.scrubPreview(
                                to: target, session: session,
                                skipsUnreferenced: skipsUnreferenced,
                                reportsProgress: !exactScrubBenchmark,
                                moving: sliderRequests.isMoving()
                            ) {
                            case .frame(let result):
                                frame = result
                                progress = nil
                            case .needsMore(let result):
                                frame = nil
                                progress = result
                                needsMore = true
                            }
                        } else {
                            frame = nil
                            progress = nil
                        }

                        guard !Task.isCancelled, isScrubbing, scrubGeneration == generation else { return }
                        if !isSliderScrub || sliderRequests.turn != turn { break }
                        if let session { cacheScrubSubtitles(session.takeSubtitleFrames()) }
                        let latest = scrubTarget ?? target
                        if let picture = frame ?? progress {
                            let exact = frame != nil && latest == target
                            if picture.presentationTime == displayedPTS {
                                if exact {
                                    currentTime = target
                                    updateSubtitles(for: target)
                                }
                            } else if exact || shouldDisplayScrubProgress(
                                picture, toward: latest, replacing: displayedPTS
                            ) {
                                await renderFrame(
                                    picture, playbackTime: latest, isPreview: true
                                )
                                displayedPTS = picture.presentationTime
                                sliderRequests.notePreview(composited: picture.enhancement != nil)
                                scrubPreviewSubmitted?(picture.presentationTime, progress != nil)
                            }
                        } else if decoder.videoInfo.width == 0 {
                            currentTime = latest
                            updateSubtitles(for: latest)
                        }
                        if !needsMore {
                            if let session, frame != nil, session.benefitsFromShortSlices,
                                sliderRequests.reversing, sliderRequests.steady,
                                sliderRequests.isMoving(), scrubTarget == target, sliderRequests.turn == turn,
                                isScrubbing, scrubGeneration == generation {
                                repeat {
                                    try await decoder.prefetchSliderReverse(near: target, session: session)
                                } while session.reverseTarget != nil && scrubTarget == target
                                    && sliderRequests.isMoving() && sliderRequests.turn == turn
                                    && isScrubbing && scrubGeneration == generation && !Task.isCancelled
                            }
                            break
                        }
                    } while scrubTarget == target && isScrubbing && scrubGeneration == generation
                } catch is CancellationError {
                    return
                } catch {
                    session?.invalidate()
                }
            }
        } onCancel: {
            decoder.requestDemuxAbort()
        }
    }

    private func previewFrameStep(
        _ updates: AsyncStream<FrameStepDirection>,
        from initialSourcePTS: Double,
        decoder: MediaDecoder,
        generation: UInt64
    ) async {
        defer {
            if Task.isCancelled { decoder.clearDemuxAbort() }
        }
        await withTaskCancellationHandler {
            guard let buffer = reusableFrameStepBuffer(for: decoder) ?? MediaDecoder.FrameStepBuffer(decoder: decoder)
            else { return }
            frameStepBuffer = buffer
            var currentSourcePTS = initialSourcePTS
            // Steps come from this copy, also while the buffer decodes further in their direction.
            var runway: [FFmpegVideoFrame] = []
            var prefetching = false
            var runwayDirection = FrameStepDirection.backward
            for await direction in updates {
                guard scrubGeneration == generation, isScrubbing, !Task.isCancelled else { break }
                do {
                    let frame: VideoFrame?
                    let local = direction == .backward
                        ? runway.last(where: { $0.presentationTime < currentSourcePTS })
                        : runway.first(where: { $0.presentationTime > currentSourcePTS })
                    if let local {
                        frame = decoder.makeVideoFrame(local)
                    } else {
                        runway = []
                        let result = try await buffer.step(direction, from: currentSourcePTS)
                        guard !Task.isCancelled, isScrubbing, scrubGeneration == generation else { break }
                        cacheScrubSubtitles(result.subtitles)
                        frame = result.frame
                    }
                    if let frame {
                        currentSourcePTS = frame.sourcePresentationTime
                        scrubTarget = frame.sourcePresentationTime
                        await renderFrame(frame)
                    } else if scrubTarget == nil {
                        scrubTarget = currentSourcePTS
                    }
                    if direction != runwayDirection {
                        runway = []
                        runwayDirection = direction
                    }
                    let remaining = direction == .backward
                        ? runway.prefix { $0.presentationTime < currentSourcePTS }.count
                        : runway.reversed().prefix { $0.presentationTime > currentSourcePTS }.count
                    if remaining == 0 || !prefetching
                        && remaining <= MediaDecoder.DecodedScrubSession.backwardPrefetchLead
                    {
                        (runway, prefetching) = await buffer.runway(direction, near: currentSourcePTS)
                    }
                } catch {
                    if error is CancellationError { break }
                }
            }
            // The commit that follows needs the demuxer.
            await buffer.finishPrefetch(cancelling: Task.isCancelled)
        } onCancel: {
            decoder.requestDemuxAbort()
        }
    }

    func reusableFrameStepBuffer(for decoder: MediaDecoder) -> MediaDecoder.FrameStepBuffer? {
        guard let buffer = frameStepBuffer, buffer.videoDecoder === decoder.videoDecoderActor else { return nil }
        return buffer
    }

    /// Steps from the decoded pictures kept since the last step, decoding only on a miss.
    /// Returns false when the step needs an accurate seek instead.
    func stepFromFrameStepBuffer(
        _ direction: FrameStepDirection, from sourceTime: Double, decoder: MediaDecoder
    ) async throws -> Bool {
        guard let buffer = reusableFrameStepBuffer(for: decoder) ?? MediaDecoder.FrameStepBuffer(decoder: decoder)
        else { return false }
        frameStepBuffer = buffer
        defer {
            if Task.isCancelled { decoder.clearDemuxAbort() }
        }
        let result: (frame: VideoFrame?, subtitles: [SubtitleFrame])
        do {
            result = try await withTaskCancellationHandler {
                try await buffer.step(direction, from: sourceTime)
            } onCancel: {
                decoder.requestDemuxAbort()
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            frameStepBuffer = nil
            return false
        }
        try Task.checkCancellation()
        cacheScrubSubtitles(result.subtitles)
        // Without a picture in that direction the current one stays on screen.
        // Stepping stops at the ends of the trimmed span.
        guard let frame = result.frame, playbackRange.contains(frame.presentationTime) else { return true }
        try await displayScrubFrame(frame, at: frame.presentationTime)
        return true
    }

    func displayScrubFrame(_ frame: VideoFrame, at target: Double) async throws {
        try Task.checkCancellation()
        let clockTime = seekClockTime(for: frame, at: target)
        await playbackClock.seek(to: clockTime)
        try Task.checkCancellation()
        (renderer as? VideoPresentationTarget)?.endScrubPresentation()
        await renderFrame(frame, playbackTime: clockTime)
    }

    /// Resume from the frame's own timestamp when it is the target's frame;
    /// otherwise hold it on screen until playback reaches its successors.
    private func seekClockTime(for frame: VideoFrame, at target: Double) -> Double {
        let useNaturalPTS = target != playbackRange.lowerBound && frame.presentationTime.isFinite
            && frame.presentationTime >= target && frame.presentationTime - target < 0.5
        return useNaturalPTS ? frame.presentationTime : target
    }

    /// Shows a discrete seek's picture as soon as decoded, before the concurrent clock pause
    /// and audio flush finish (stopping audio takes tens of ms; `display` holds regardless of
    /// clock). Worker is quiesced, renderer flushed. Returns the clock time to seek to after.
    private func showDiscreteSeekFrame(_ frame: VideoFrame, at target: Double) async throws -> Double {
        try Task.checkCancellation()
        let clockTime = seekClockTime(for: frame, at: target)
        (renderer as? VideoPresentationTarget)?.endScrubPresentation()
        await renderFrame(frame, playbackTime: clockTime)
        return clockTime
    }

    func performDiscreteSeek(to seconds: Double, forceDecode: Bool = false) async {
        guard canSeek else { return }
        guard !isSwitchingVideoTrack, !Task.isCancelled, let decoder,
            let target = clampedScrubTime(seconds)
        else { return }

        if isScrubbing {
            seekRequestGeneration &+= 1
            let request = seekRequestGeneration
            await beginScrub()
            guard isScrubbing, seekRequestGeneration == request else { return }
            if !Task.isCancelled { scrubTarget = target }
            await endScrub()
            return
        }

        seekRequestGeneration &+= 1
        scrubGeneration &+= 1
        let generation = scrubGeneration
        cancelPlaybackTransitions()
        let reverseTask = reversePlaybackTask
        reverseTask?.cancel()
        let previousSeek = currentSeekTask
        let previousPreparation = scrubPreparationTask
        previousSeek?.cancel()
        activeScrubSession = nil
        frameStepBuffer = nil
        scrubTarget = nil
        if state != .seeking {
            wasPlayingBeforeScrub = (state == .playing)
        }
        state = .seeking
        pendingPlay = false
        stopTimeUpdates()
        renderer?.flush()
        cancelSubtitleRendering()

        let requested = ContinuousClock.now
        // Pause the clock now: it waits for the audio device (tens of ms) and is queued after
        // earlier pauses; each seek checks its generation before playing.
        let clock = playbackClock
        let previousPause = seekClockPause
        let clockPause = Task {
            await previousPause?.value
            await clock.pause()
        }
        seekClockPause = clockPause
        let task = Task { [weak self] in
            await reverseTask?.value
            _ = await previousSeek?.result
            await previousPreparation?.value
            guard let self, scrubGeneration == generation, !Task.isCancelled else { return }
            var timing = SeekTiming(target: target, path: .decoded)
            timing.waitMilliseconds = requested.millisecondsElapsed
            var stageStart = ContinuousClock.now

            audioOutput.setPlaybackState(isPlaying: false, rate: playbackRate)
            if await worker.hasActiveTasks {
                await worker.quiesceForSeek()
            }
            // Audio flush and clock pause run beside the decoder seek, awaited after the target
            // picture shows (see `showDiscreteSeekFrame`). Scope exit awaits both, so a cancelled
            // seek can't pause the clock after the next starts; worker is quiesced meanwhile.
            async let audioStopped: Void = Self.stopAudioForSeek(clockPause: clockPause, audio: audioOutput)
            guard scrubGeneration == generation, !Task.isCancelled else { return }

            do {
                let primeVideo = (videoInfo?.width ?? 0) > 0 && (videoInfo?.height ?? 0) > 0
                if playbackDirection == .forward, !forceDecode, target > currentTime,
                    let bufferedFrame = try await worker.tryBufferedForwardSeek(to: target, hasAudio: hasAudio)
                {
                    timing.path = .buffered
                    timing.quiesceMilliseconds = stageStart.millisecondsElapsed
                    stageStart = ContinuousClock.now
                    guard scrubGeneration == generation, !Task.isCancelled else { return }
                    let clockTime = try await showDiscreteSeekFrame(bufferedFrame, at: target)
                    timing.displayMilliseconds = stageStart.millisecondsElapsed
                    timing.firstFrameMilliseconds = requested.millisecondsElapsed
                    stageStart = ContinuousClock.now
                    await audioStopped
                    timing.audioStopWaitMilliseconds = stageStart.millisecondsElapsed
                    guard scrubGeneration == generation, !Task.isCancelled else { return }
                    await playbackClock.seek(to: clockTime)
                    stageStart = ContinuousClock.now
                    guard scrubGeneration == generation, !Task.isCancelled else { return }
                    defer { if scrubGeneration == generation { finishSeekTiming(&timing, requested: requested) } }
                    if wasPlayingBeforeScrub {
                        let clampedRate = max(0.1, min(playbackRate, 32.0))
                        state = .playing
                        audioOutput.setPlaybackState(isPlaying: true, rate: clampedRate)
                        await worker.resumeFromSeek(resetQueues: false, primeVideo: primeVideo, primeAudio: hasAudio)
                        await worker.waitForPrime(timeout: .milliseconds(150))
                        timing.resumeMilliseconds = stageStart.millisecondsElapsed
                        guard scrubGeneration == generation, state == .playing, playbackDirection == .forward,
                            !Task.isCancelled else { return }
                        await playbackClock.play(rate: clampedRate)
                        startTimeUpdates()
                    } else {
                        await worker.stop()
                        await worker.resetQueues()
                        state = .paused
                        prepareSurfaceHistory()
                    }
                    return
                }

                await worker.resetQueues()
                timing.quiesceMilliseconds = stageStart.millisecondsElapsed
                guard scrubGeneration == generation, !Task.isCancelled else { return }

                stageStart = ContinuousClock.now
                // Start the independent history read alongside a paused seek.
                // A superseding seek or play transition drops its owner.
                if !wasPlayingBeforeScrub { prepareSurfaceHistory(at: target) }
                let (frame, previous) = try await decoder.seekWithHistory(
                    to: target, keepHistory: surfaceHistory != nil
                )
                timing.decoderMilliseconds = stageStart.millisecondsElapsed
                if let breakdown = decoder.withLock({ decoder.lastSeekBreakdown }) {
                    timing.subtitlePrerollMilliseconds = breakdown.subtitlePrerollMilliseconds
                    timing.anchorMilliseconds = breakdown.anchorMilliseconds
                    timing.enhancementAnchorMilliseconds = breakdown.enhancementAnchorMilliseconds
                    timing.decodeMilliseconds = breakdown.decodeMilliseconds
                    timing.decodedFrames = breakdown.decodedFrames
                    timing.skippedFrames = breakdown.skippedFrames
                    timing.anchorDistance = breakdown.anchorDistance
                }
                stageStart = ContinuousClock.now
                try await rebuildSubtitles(afterSeeking: decoder)
                timing.subtitleRebuildMilliseconds = stageStart.millisecondsElapsed
                guard scrubGeneration == generation, !Task.isCancelled else { return }

                stageStart = ContinuousClock.now
                var clockTime = target
                if let frame {
                    clockTime = try await showDiscreteSeekFrame(frame, at: target)
                } else {
                    currentTime = target
                    updateSubtitles(for: target)
                }
                timing.displayMilliseconds = stageStart.millisecondsElapsed
                timing.firstFrameMilliseconds = requested.millisecondsElapsed
                stageStart = ContinuousClock.now
                await audioStopped
                timing.audioStopWaitMilliseconds = stageStart.millisecondsElapsed
                guard scrubGeneration == generation, !Task.isCancelled else { return }
                await playbackClock.seek(to: clockTime)
                stageStart = ContinuousClock.now

                guard scrubGeneration == generation, !Task.isCancelled else { return }
                defer { if scrubGeneration == generation { finishSeekTiming(&timing, requested: requested) } }
                if wasPlayingBeforeScrub, playbackDirection == .backward {
                    startReversePlayback(restartAtBoundary: false)
                } else if wasPlayingBeforeScrub {
                    let clampedRate = max(0.1, min(playbackRate, 32.0))
                    state = .playing
                    audioOutput.setPlaybackState(isPlaying: true, rate: clampedRate)
                    await worker.resumeFromSeek(resetQueues: false, primeVideo: primeVideo, primeAudio: hasAudio)
                    await worker.waitForPrime(timeout: .milliseconds(150))
                    timing.resumeMilliseconds = stageStart.millisecondsElapsed
                    guard scrubGeneration == generation, state == .playing, playbackDirection == .forward,
                        !Task.isCancelled else { return }
                    await playbackClock.play(rate: clampedRate)
                    startTimeUpdates()
                } else {
                    await worker.stop()
                    await worker.resetQueues()
                    state = .paused
                    guard scrubGeneration == generation, !Task.isCancelled else { return }
                    surfaceHistory?.seedIfPending(previous)
                }
            } catch is CancellationError {
                return
            } catch {
                guard scrubGeneration == generation, !Task.isCancelled else { return }
                await worker.stop()
                await worker.resetQueues()
                clearSubtitleFrames()
                state = .error(.seekFailed)
            }
        }
        currentSeekTask = task
        _ = await task.result
        if scrubGeneration == generation {
            scrubPreparationTask = nil
            currentSeekTask = nil
        }
    }

    private nonisolated static func stopAudioForSeek(
        clockPause: Task<Void, Never>, audio: AudioRendering
    ) async {
        async let flushed: Void = audio.flush()
        await clockPause.value
        await flushed
    }

    private func finishSeekTiming(_ timing: inout SeekTiming, requested: ContinuousClock.Instant) {
        timing.totalMilliseconds = requested.millisecondsElapsed
        lastSeekTiming = timing
    }
}
