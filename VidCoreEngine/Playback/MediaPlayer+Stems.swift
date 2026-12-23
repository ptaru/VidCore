import Foundation
import MediaCore

/// A quick reversal can be queued while the opening fade is still audible.
struct StemPresentation {
    let timeline: StemFadeTimeline
    let preceding: StemFadeTimeline?
    let initialGain: Float

    func gain(at time: Double) -> Float? {
        if let sample = timeline.sample(at: time) {
            return sample.finished ? nil : sample.gain
        }
        return preceding?.sample(at: time)?.gain ?? initialGain
    }
}

extension MediaPlayer {
    public func hasStemFade(_ stem: String) -> Bool {
        stemPresentation?.timeline.stem == stem
    }

    /// Gain at synchronizer's current media time, independent of decoder read-ahead.
    public func presentedStemGain(_ stem: String) -> Float? {
        guard hasStemFade(stem) else { return nil }
        return stemPresentation?.gain(at: playbackClock.getCurrentTime())
    }

    public var stemUnavailableReason: String? {
        guard decoder != nil, audioTracks.indices.contains(selectedAudioTrackIndex) else { return "No audio track." }
        if externalAudioTrack(at: selectedAudioTrackIndex) != nil {
            return "Stems aren’t available for added audio files."
        }
        guard let stemModel else { return "Choose a separation model in Settings ▸ Add-ons." }
        guard stemModel.isUsable else { return stemModel.problem }
        return nil
    }

    public var isSeparatingStems: Bool { stemSeparator != nil }

    public func setStemModel(_ model: StemModelInfo?) {
        guard model != stemModel else { return }
        let prepared = preparesKaraoke
        let separating = isSeparatingStems
        stemModel = model
        refreshStemSeparation()
        if !separating, !isSeparatingStems, prepared != preparesKaraoke, isPlaying || state == .paused {
            // The setting changed during playback. Switch once here, never on a karaoke tap.
            resumeDecodedAudioPath()
        }
    }

    /// Keep local mono/stereo music on one PCM path while karaoke is enabled; keep system/receiver routing
    /// for video and spatial.
    var preparesKaraoke: Bool {
        guard stemModel != nil, stemUnavailableReason == nil, let decoder,
              decoder.selectedVideoStreamIndex < 0, decoder.url.isFileURL else { return false }
        let track = audioTracks[selectedAudioTrackIndex]
        return (1...2).contains(track.channels) && !track.hasJointObjectCoding
    }

    /// Sets the stem levels. Levels that are all 1 stop separation and play the file as decoded.
    public func setStemLevels(_ levels: StemLevels, fadingIn stem: String? = nil) {
        guard levels != stemLevels else { return }
        stemLevels = levels
        refreshStemSeparation(fadingIn: stem)
    }

    /// Return one stem to full volume without disturbing other mixer settings.
    public func restoreStem(_ stem: String) {
        guard stemLevels.gain(stem) < 1 else { return }
        var levels = stemLevels
        levels.gains[stem] = 1
        guard isPlaying, stemProgress?.phase == .running, let separator = stemSeparator else {
            setStemLevels(levels)
            return
        }
        let initialGain = stemLevels.gain(stem)
        stemLevels = levels
        // Keep the mixer alive until the return reaches the speakers; other non-neutral stems keep it running.
        if levels.isNeutral { stemReturn = (UUID(), .infinity) }
        pushStemMix(StemMixConfiguration(store: separator.store, levels: levels,
                                         residual: stemModel?.manifest?.residual, fadingIn: stem), initialGain: initialGain)
    }

    public func dismissStemError() {
        stemError = nil
    }

    func refreshStemSeparation(fadingIn stem: String? = nil, restartingAudio: Bool = false) {
        stemReturn = nil
        let wanted = !stemLevels.isNeutral && stemUnavailableReason == nil
        guard wanted, let decoder, let model = stemModel, let manifest = model.manifest else {
            let wasActive = stemSeparator != nil
            stopStemSeparation()
            if !restartingAudio && wasActive && !preparesKaraoke { resumeDecodedAudioPath() }
            return
        }
        let track = audioTracks[selectedAudioTrackIndex]
        let url = track.sourceURL ?? decoder.url
        let key = "\(url.absoluteString)#\(track.streamIndex)#\(model.name)#\(reducesLoudSounds)"
        if key != stemSourceKey {
            let wasActive = stemSeparator != nil
            stopStemSeparation()
            let separator: StemSeparator
            do {
                separator = try StemSeparator(
                    model: model, url: url, audioStreamIndex: track.streamIndex,
                    reducesLoudSounds: reducesLoudSounds)
            } catch {
                stemError = error.localizedDescription
                return
            }
            stemError = nil
            stemSeparator = separator
            stemSourceKey = key
            stemTask = Task { [weak self] in
                do {
                    try await separator.run(
                        playhead: { [weak self] in await MainActor.run { self?.currentTime ?? 0 } },
                        report: { [weak self] progress in
                            await MainActor.run {
                                guard let self, self.stemSeparator === separator else { return }
                                self.stemProgress = progress
                            }
                        })
                } catch is CancellationError {
                } catch {
                    guard let self, self.stemSeparator === separator else { return }
                    let message = error.localizedDescription
                    self.stopStemSeparation()
                    self.stemError = message
                    if !self.preparesKaraoke { self.resumeDecodedAudioPath() }
                }
            }
            pushStemMix(StemMixConfiguration(store: separator.store, levels: stemLevels, residual: manifest.residual, fadingIn: stem))
            // Audio already queued may be passing through the system decoder; start again from here decoded.
            if !restartingAudio && !wasActive && !preparesKaraoke { resumeDecodedAudioPath() }
        } else if let separator = stemSeparator {
            pushStemMix(StemMixConfiguration(store: separator.store, levels: stemLevels, residual: manifest.residual, fadingIn: stem))
        }
    }

    /// Briefly defers karaoke start/resume at `currentTime` until stems cover it; bounded by `stemHold`,
    /// never waits for first model load.
    func holdForStems(while wanted: () -> Bool) async {
        guard preparesKaraoke else { return }
        await stemMixUpdate?.value
        guard let separator = stemSeparator, separator.isModelLoaded else { return }
        let start = currentTime
        var end = start + Self.stemHoldCoverage
        if duration > 0 { end = max(start + 0.01, min(end, duration - 0.01)) }
        Task { await separator.wake() }
        let deadline = ContinuousClock.now + Self.stemHold
        while !separator.store.covers(start, end) {
            guard ContinuousClock.now < deadline, !Task.isCancelled, stemSeparator === separator, wanted() else { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await worker.startFromStems()
    }

    private static var stemHold: Duration { .milliseconds(500) }
    /// Enough for the audio queued before the clock starts.
    private static var stemHoldCoverage: Double { 0.5 }

    func stopStemSeparation() {
        stemReturn = nil
        stemTask?.cancel()
        stemTask = nil
        stemSeparator = nil
        stemSourceKey = nil
        stemProgress = nil
        pushStemMix(nil)
    }

    /// Hands the mix to the worker in order, so the latest levels win.
    private func pushStemMix(_ configuration: StemMixConfiguration?, initialGain: Float = 1) {
        let preceding = stemPresentation?.timeline
        stemPresentation = configuration?.timeline.map { timeline in
            StemPresentation(timeline: timeline, preceding: preceding?.stem == timeline.stem ? preceding : nil,
                             initialGain: initialGain)
        }
        let clock = preparesKaraoke ? playbackClock : nil
        let returnID = stemReturn?.id
        let previous = stemMixUpdate
        stemMixUpdate = Task {
            await previous?.value
            let queuedEnd = await worker.updateStemMix(configuration, clock: clock)
            guard let returnID, stemReturn?.id == returnID else { return }
            stemReturn?.end = max(currentTime, queuedEnd ?? currentTime) + StemFade.duration
        }
    }

    /// Re-seeks to the playhead so audio switches between system decoding and decoding here cleanly.
    func resumeDecodedAudioPath() {
        guard decoder != nil, state != .loading, state != .idle else { return }
        let update = stemMixUpdate
        let position = currentTime
        let generation = scrubGeneration
        let load = loadGeneration
        Task { [weak self] in
            await update?.value
            guard let self, generation == scrubGeneration, load == loadGeneration else { return }
            await seek(to: position)
        }
    }
}

extension MediaPlayer {
    /// The playback clock now, unlike `currentTime`, which updates less often (for diagnostics).
    public var clockTime: Double { playbackClock.getCurrentTime() }

    public func stemsReady(at time: Double) -> Bool {
        guard let store = stemSeparator?.store,
            let range = store.grid.chunks(covering: time, time + 0.01)
        else { return false }
        return range.allSatisfy { store.contains($0) }
    }

    /// How long the current separator's model took to load; nil while loading or with none.
    public func stemModelLoadSeconds() async -> Double? { await stemSeparator?.modelLoadSeconds }

    public func stemChunkTimings() async -> [StemChunkTiming] {
        await stemSeparator?.chunkTimings ?? []
    }
}
