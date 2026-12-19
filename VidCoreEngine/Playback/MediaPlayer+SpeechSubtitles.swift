import Foundation
import MediaCore

extension MediaPlayer {
    /// Whether subtitles can be generated from this file's speech (macOS 26 or later, with an audio track).
    public var canGenerateSubtitles: Bool {
        guard #available(macOS 26, iOS 26, *) else { return false }
        return decoder != nil && audioTracks.indices.contains(selectedAudioTrackIndex)
    }

    public var isGeneratingSubtitles: Bool { speechSubtitleProgress != nil }

    /// ID of the track generated from speech, if there is one.
    public var generatedSubtitleTrackID: Int? {
        externalSubtitleTracks.first { $0.metadata.sourceURL == GeneratedSubtitleCache.defaultDirectory }?.metadata.id
    }

    /// Number of cues in the generated track; changes as generation adds to it.
    public var generatedSubtitleCueCount: Int {
        externalSubtitleTracks.first { $0.metadata.sourceURL == GeneratedSubtitleCache.defaultDirectory }?
            .textCues.count ?? 0
    }

    /// Generates a subtitle track from the selected audio track's speech, in its language.
    ///
    /// The track appears as soon as the first piece is transcribed and fills in as generation goes on; finished
    /// parts are cached, so the same file and track open with them already there. The track is selected as
    /// soon as it exists.
    public func generateSubtitles(options: SpeechSubtitleOptions) {
        guard #available(macOS 26, iOS 26, *) else {
            speechSubtitleError = SpeechSubtitleError.unsupported.errorDescription
            return
        }
        guard let decoder, audioTracks.indices.contains(selectedAudioTrackIndex) else {
            speechSubtitleError = SpeechSubtitleError.noAudio.errorDescription
            return
        }
        cancelSubtitleGeneration()
        speechSubtitleError = nil
        let track = audioTracks[selectedAudioTrackIndex]
        let url = track.sourceURL ?? decoder.url
        speechSubtitleProgress = SpeechSubtitleProgress(
            phase: .preparingLanguage(nil), covered: 0, duration: videoInfo?.duration ?? 0,
            language: Self.languageName(track.language), followsPlayhead: options.schedule == .aroundPlayhead)
        selectsGeneratedSubtitles = true
        let marker = GeneratedSubtitleCache.defaultDirectory
        if let index = subtitleTracks.firstIndex(where: { $0.sourceURL == marker }) {
            // Already generated in part: show it now rather than when the first new piece arrives.
            selectsGeneratedSubtitles = false
            Task { await selectSubtitleTrack(at: index) }
        }

        speechSubtitleTask = Task { [weak self] in
            do {
                guard let locale = await SpeechSubtitleGenerator.locale(forTrackLanguage: track.language) else {
                    throw SpeechSubtitleError.unsupportedLanguage(Self.languageName(track.language))
                }
                let generator = SpeechSubtitleGenerator(
                    url: url, audioStreamIndex: track.streamIndex, locale: locale, options: options, hardware: nil)
                try await generator.run(
                    playhead: { [weak self] in
                        await MainActor.run { self?.currentTime ?? 0 }
                    },
                    publish: { [weak self] cues, progress in
                        await self?.applyGeneratedSubtitles(cues, progress: progress, for: decoder, locale: locale)
                    })
                self?.finishSubtitleGeneration(error: nil, for: decoder)
            } catch is CancellationError {
                // Cancelled by the viewer or by closing the file.
            } catch {
                self?.finishSubtitleGeneration(error: error, for: decoder)
            }
        }
    }

    public func cancelSubtitleGeneration() {
        speechSubtitleTask?.cancel()
        speechSubtitleTask = nil
        speechSubtitleProgress = nil
    }

    private func finishSubtitleGeneration(error: Error?, for decoder: MediaDecoder) {
        guard self.decoder === decoder, !Task.isCancelled else { return }
        speechSubtitleTask = nil
        speechSubtitleProgress = nil
        if let error {
            speechSubtitleError = error.localizedDescription
        }
    }

    public func dismissSubtitleGenerationError() {
        speechSubtitleError = nil
    }

    private static func languageName(_ code: String?) -> String {
        guard let code, !code.isEmpty, code != "und" else { return "this language" }
        return Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    /// Replaces the generated track's cues (adding the track the first time) and records progress.
    private func applyGeneratedSubtitles(
        _ cues: [TranscriptCue]?, progress: SpeechSubtitleProgress, for decoder: MediaDecoder, locale: Locale
    ) async {
        guard self.decoder === decoder, speechSubtitleTask != nil else { return }
        speechSubtitleProgress = progress
        // Progress only (nil) while preparing the language or part-way through a piece.
        guard let cues else { return }

        let marker = GeneratedSubtitleCache.defaultDirectory
        let existing = externalSubtitleTracks.firstIndex { $0.metadata.sourceURL == marker }
        let id = existing.map { externalSubtitleTracks[$0].metadata.id } ?? (-2 - externalSubtitleTracks.count)
        let language = locale.language.languageCode?.identifier(.alpha3) ?? locale.identifier
        let name = locale.languageDisplayName
        let info = SubtitleTrackInfo(
            streamIndex: id, language: language, title: "\(name) (Generated)", codecName: "subrip",
            sourceURL: marker)
        let frames = cues.map {
            SubtitleFrame(
                content: .text($0.lines.joined(separator: "\n")), startTime: $0.start, endTime: $0.end,
                streamIndex: id)
        }
        let textCues = cues.map {
            SubtitleTextCue(start: $0.start, end: $0.end, text: $0.lines.joined(separator: "\n"), isASS: false)
        }
        let track = ExternalSubtitleTrack(metadata: info, renderer: nil, frames: frames, textCues: textCues)

        if let existing {
            externalSubtitleTracks[existing] = track
        } else {
            externalSubtitleTracks.append(track)
        }
        if selectsGeneratedSubtitles, let index = subtitleTracks.firstIndex(where: { $0.id == id }) {
            selectsGeneratedSubtitles = false
            await selectSubtitleTrack(at: index)
        }
        refreshSubtitles()
    }
}
