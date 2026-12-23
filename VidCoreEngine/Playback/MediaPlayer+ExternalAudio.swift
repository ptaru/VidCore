import Foundation

/// Audio from a separate file, listed after the container's audio tracks.
struct ExternalAudioTrack: Sendable {
    var info: AudioTrackInfo
    var url: URL { info.sourceURL! }
    var streamIndex: Int { info.streamIndex }
    /// Seconds the track is delayed relative to the video. Negative plays it earlier.
    var offset: Double = 0
}

extension MediaPlayer {
    static let externalAudioOffsetRange = -600.0...600.0

    func externalAudioTrack(at index: Int) -> ExternalAudioTrack? {
        let externalIndex = index - (videoInfo?.audioTracks.count ?? 0)
        return externalAudioTracks.indices.contains(externalIndex) ? externalAudioTracks[externalIndex] : nil
    }

    var selectedExternalAudioTrack: ExternalAudioTrack? {
        externalAudioTrack(at: selectedAudioTrackIndex)
    }

    /// Adds `urls`' audio streams and selects the first added; returns descriptions of files that failed to open.
    public func loadExternalAudio(_ urls: [URL]) async -> [String] {
        guard let decoder else { return [] }
        let generation = loadGeneration
        var failures: [String] = []
        var added: [ExternalAudioTrack] = []
        let existing = Set(externalAudioTracks.map { $0.url.standardizedFileURL })
        for url in urls where !existing.contains(url.standardizedFileURL) {
            guard !Task.isCancelled, self.decoder === decoder, loadGeneration == generation else { return [] }
            let tracks: [ExternalAudioSource.Track]
            do {
                tracks = try await Task.detached { try ExternalAudioSource.audioTracks(in: url) }.value
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                continue
            }
            guard !tracks.isEmpty else {
                failures.append("\(url.lastPathComponent): The file has no audio.")
                continue
            }
            for track in tracks {
                let name = url.deletingPathExtension().lastPathComponent
                let title = [name, track.title].compactMap { $0?.isEmpty == false ? $0 : nil }
                    .joined(separator: " – ")
                let id = -2 - externalAudioTracks.count - added.count
                added.append(ExternalAudioTrack(info: AudioTrackInfo(
                    id: id, streamIndex: track.streamIndex, language: track.language, title: title,
                    codecName: track.codecName, sampleRate: track.sampleRate, channels: track.channels,
                    sourceURL: url)))
            }
        }
        guard !Task.isCancelled, self.decoder === decoder, loadGeneration == generation else { return [] }
        guard !added.isEmpty else { return failures }
        let firstIndex = audioTracks.count
        externalAudioTracks.append(contentsOf: added)
        await selectAudioTrack(at: firstIndex)
        return failures
    }

    func selectExternalAudioTrack(
        _ track: ExternalAudioTrack, at index: Int, decoder: MediaDecoder, position: Double
    ) async {
        externalAudioResyncTask?.cancel()
        startScrub()
        let generation = scrubGeneration
        await scrubPreparationTask?.value
        guard scrubGeneration == generation, self.decoder === decoder else { return }
        do {
            let source = try await Task.detached {
                try ExternalAudioSource(url: track.url, streamIndex: track.streamIndex)
            }.value
            guard scrubGeneration == generation, self.decoder === decoder else {
                await source.close()
                return
            }
            let switched = await decoder.useExternalAudio(source, offset: track.offset)
            guard scrubGeneration == generation, self.decoder === decoder else {
                if !switched {
                    await source.close()
                }
                return
            }
            if switched {
                selectedAudioTrackIndex = index
                hasAudio = true
            } else {
                await source.close()
            }
        } catch {
            guard scrubGeneration == generation, self.decoder === decoder else { return }
            NSLog("MediaPlayer: could not open external audio %@: %@",
                  track.url.lastPathComponent, error.localizedDescription)
        }
        refreshStemSeparation(restartingAudio: true)
        await stemMixUpdate?.value
        guard scrubGeneration == generation, self.decoder === decoder else { return }
        scrubTarget = position
        await completeScrub()
    }

    /// Sync offset of the selected external audio track, or nil when the container's audio plays.
    public var externalAudioOffset: Double? {
        selectedExternalAudioTrack?.offset
    }

    public func setExternalAudioOffset(_ offset: Double) {
        let externalIndex = selectedAudioTrackIndex - (videoInfo?.audioTracks.count ?? 0)
        guard externalAudioTracks.indices.contains(externalIndex) else { return }
        let clamped = min(max(offset, Self.externalAudioOffsetRange.lowerBound),
                          Self.externalAudioOffsetRange.upperBound)
        guard externalAudioTracks[externalIndex].offset != clamped else { return }
        externalAudioTracks[externalIndex].offset = clamped

        // Coalesce rapid adjustments into one realignment.
        externalAudioResyncTask?.cancel()
        externalAudioResyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            // Wait out a seek or track switch already in progress.
            while !Task.isCancelled, let self, !self.canSwitchTracks {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, let self else { return }
            await self.realignExternalAudio()
        }
    }

    private func realignExternalAudio() async {
        guard let track = selectedExternalAudioTrack, let decoder, canSwitchTracks else { return }
        let position = currentTime
        await beginScrub()
        guard self.decoder === decoder, decoder.usesExternalAudio else {
            await completeScrub()
            return
        }
        // Read the latest value: it may have changed while playback stopped.
        decoder.setExternalAudioOffset(selectedExternalAudioTrack?.offset ?? track.offset)
        scrubTarget = position
        await completeScrub()
    }
}
