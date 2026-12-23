import Foundation

extension MediaPlayer {
    public var videoTracks: [VideoTrackInfo] {
        (videoInfo?.videoTracks ?? []).flatMap { source in
            var track = source
            track.dolbyVisionFEL = dolbyVisionEnhancementLayers[track.streamIndex]
            track.hasHDR10Plus = hdr10PlusStreams.contains(track.streamIndex)
            guard track.metalPresentationName != nil else { return [track] }
            var entries: [VideoTrackInfo] = [track]
            if track.doviProfile == 7, track.dolbyVisionFEL == true {
                var mel = track
                mel.presentation = .melCompatibility
                entries.append(mel)
            }
            if track.doviProfile > 0, track.hasHDR10Plus {
                var hdr10Plus = track
                hdr10Plus.presentation = .hdr10Plus
                entries.append(hdr10Plus)
            }
            var metal = track
            metal.presentation = .baseLayer
            entries.append(metal)
            return entries
        }
    }

    func updateDolbyVisionEnhancementLayer(from frame: VideoFrame) {
        if !hasBlackBarMetadata, frame.activeArea != nil { hasBlackBarMetadata = true }
        if frame.isHDR10Plus, let stream = decoder?.selectedVideoStreamIndex {
            hdr10PlusStreams.insert(stream)
        }
        guard let isFEL = frame.dolbyVisionFEL, let stream = decoder?.selectedVideoStreamIndex,
              dolbyVisionEnhancementLayers[stream] == nil || (isFEL && dolbyVisionEnhancementLayers[stream] == false) else { return }
        dolbyVisionEnhancementLayers[stream] = isFEL
    }

    /// Switch video while preserving the selected audio and subtitle streams and playback position.
    public func selectVideoTrack(at index: Int) async {
        guard canSwitchTracks, let previous = decoder, videoTracks.indices.contains(index),
            index != selectedVideoTrackIndex, !Task.isCancelled
        else { return }

        let url = previous.url
        let titleID = previous.selectedTitleID
        let track = videoTracks[index]
        let externalAudio = selectedExternalAudioTrack
        let audioStream = externalAudio == nil && audioTracks.indices.contains(selectedAudioTrackIndex)
            ? audioTracks[selectedAudioTrackIndex].streamIndex : -1
        let subtitleStream = embeddedSubtitleStream(at: selectedSubtitleTrackIndex)
        let secondarySubtitleStream = embeddedSubtitleStream(at: selectedSecondarySubtitleTrackIndex)
        let position = currentTime

        isSwitchingVideoTrack = true
        defer { isSwitchingVideoTrack = false }
        startScrub()
        let generation = scrubGeneration
        await scrubPreparationTask?.value
        guard scrubGeneration == generation, decoder === previous else { return }

        let replacement: MediaDecoder
        let frame: VideoFrame
        let target: Double
        do {
            replacement = try await Task.detached {
                try MediaDecoder(
                    url: url, videoStreamIndex: track.streamIndex,
                    presentation: track.presentation, titleID: titleID, nativePlanarPlayback: true
                )
            }.value
            do {
                if let externalAudio {
                    let source = try await Task.detached {
                        try ExternalAudioSource(url: externalAudio.url, streamIndex: externalAudio.streamIndex)
                    }.value
                    guard await replacement.useExternalAudio(source, offset: externalAudio.offset) else {
                        await source.close()
                        throw MediaPlayerError.seekFailed
                    }
                } else if audioStream >= 0, await replacement.selectedAudioStreamIndex() != audioStream {
                    guard await replacement.switchAudioTrack(to: audioStream) else {
                        throw MediaPlayerError.seekFailed
                    }
                }
                guard await replacement.selectSubtitleStreams(
                    primary: subtitleStream, secondary: secondarySubtitleStream
                ) else { throw MediaPlayerError.seekFailed }
                guard scrubGeneration == generation, !Task.isCancelled else {
                    throw CancellationError()
                }
                let newDuration = replacement.videoInfo.duration
                target = newDuration > 0 ? min(position, newDuration) : position
                guard let decoded = try await replacement.seek(to: target) else {
                    throw MediaPlayerError.seekFailed
                }
                frame = decoded
            } catch {
                replacement.close()
                throw error
            }
        } catch {
            if scrubGeneration == generation, decoder === previous {
                scrubTarget = position
                await completeScrub()
            }
            return
        }

        guard scrubGeneration == generation, decoder === previous else {
            replacement.close()
            return
        }

        let info = replacement.videoInfo
        let resolvedBuffers = buffers.resolved(isHardwareAccelerated: info.isHardwareAccelerated)
        if packetQueue.maxSize != resolvedBuffers.packetQueueSize {
            packetQueue = PacketQueue(maxSize: resolvedBuffers.packetQueueSize)
            await worker.updatePacketQueue(packetQueue)
            guard scrubGeneration == generation, decoder === previous else {
                replacement.close()
                return
            }
        }

        let switchesPresentation = track.streamIndex == previous.selectedVideoStreamIndex
        decoder = replacement
        previous.close()
        clearSubtitleFrames()
        frameQueueCapacity = resolvedBuffers.frameBufferSize
        if switchesPresentation {
            renderer?.switchPresentation(
                for: info, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: track.usesBaseLayer)
        } else {
            renderer?.clear()
            renderer?.configure(for: info, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: track.usesBaseLayer)
        }
        videoInfo = info
        applyDisplayGeometry()
        selectedVideoTrackID = track.id
        duration = info.duration
        chapters = replacement.chapters.filter { duration <= 0 || $0.startTime < duration }
        if let range = editRange, duration > 0, range.upperBound > duration { setEditRange(range) }
        updateDisplayLinkFrameRate()
        await worker.updateDecoder(replacement)
        guard scrubGeneration == generation, decoder === replacement else { return }
        await playbackClock.seek(to: target)
        guard scrubGeneration == generation, decoder === replacement else { return }
        await primeSubtitles(from: replacement)
        guard scrubGeneration == generation, decoder === replacement else { return }
        await renderFrame(frame, playbackTime: target)
        guard scrubGeneration == generation, decoder === replacement else { return }
        await completeScrub()
    }

    public var canSwitchTracks: Bool {
        guard canSeek, !isSwitchingVideoTrack, !isScrubbing else { return false }
        return switch state {
        case .ready, .playing, .paused, .finished: true
        default: false
        }
    }

    // MARK: - Audio Track Selection

    /// All available audio tracks: container's, then external files'.
    public var audioTracks: [AudioTrackInfo] {
        (videoInfo?.audioTracks ?? []) + externalAudioTracks.map(\.info)
    }

    /// Switches audio at current position with an accurate seek to resync.
    public func selectAudioTrack(at index: Int) async {
        guard canSwitchTracks, let decoder else { return }
        guard index >= 0 && index < audioTracks.count else { return }
        guard index != selectedAudioTrackIndex else { return }

        let track = audioTracks[index]
        let position = currentTime
        if let external = externalAudioTrack(at: index) {
            await selectExternalAudioTrack(external, at: index, decoder: decoder, position: position)
            return
        }
        externalAudioResyncTask?.cancel()
        startScrub()
        let generation = scrubGeneration
        await scrubPreparationTask?.value
        guard scrubGeneration == generation, self.decoder === decoder else { return }
        let switched = await decoder.switchAudioTrack(to: track.streamIndex)
        guard scrubGeneration == generation, self.decoder === decoder else { return }
        if switched {
            selectedAudioTrackIndex = index
            videoInfo = decoder.videoInfo
        }
        scrubTarget = position
        refreshStemSeparation(restartingAudio: true)
        await stemMixUpdate?.value
        guard scrubGeneration == generation, self.decoder === decoder else { return }
        await completeScrub()
    }

    // MARK: - Subtitle Track Selection

    /// Use -1 to switch off the requested subtitle slot.
    public func selectSubtitleTrack(at index: Int, secondary: Bool = false) async {
        guard canSwitchTracks, let decoder, index == -1 || subtitleTrack(at: index) != nil else { return }
        let oldPrimary = selectedSubtitleTrackIndex
        let oldSecondary = selectedSecondarySubtitleTrackIndex
        let primary = secondary ? oldPrimary : index
        let second = secondary ? index : oldSecondary
        guard (primary, second) != (oldPrimary, oldSecondary), primary < 0 || primary != second else { return }

        let oldStreams = (embeddedSubtitleStream(at: oldPrimary), embeddedSubtitleStream(at: oldSecondary))
        let streams = (embeddedSubtitleStream(at: primary), embeddedSubtitleStream(at: second))
        if streams != oldStreams {
            let position = currentTime
            startScrub()
            let generation = scrubGeneration
            await scrubPreparationTask?.value
            guard scrubGeneration == generation, self.decoder === decoder else { return }
            let switched = await decoder.selectSubtitleStreams(primary: streams.0, secondary: streams.1)
            guard scrubGeneration == generation, self.decoder === decoder else { return }
            if switched {
                selectedSubtitleTrackIndex = primary
                selectedSecondarySubtitleTrackIndex = second
            }
            updateDisplayLinkFrameRate()
            scrubTarget = position
            await completeScrub()
        } else {
            selectedSubtitleTrackIndex = primary
            selectedSecondarySubtitleTrackIndex = second
            updateDisplayLinkFrameRate()
            syncTimeUpdateMode()
            refreshSubtitles()
        }
    }
}
