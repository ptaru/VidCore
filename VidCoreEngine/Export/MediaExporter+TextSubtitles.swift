import Foundation
import MediaCore

/// A text subtitle track ready to mux, its cues in source time.
struct ExportTextTrack: Sendable {
    struct Cue: Sendable, Equatable {
        var start: Double
        var end: Double
        var text: String
    }

    /// ISO 639-2, as containers store it.
    var language: String?
    var title: String
    var cues: [Cue]

    /// Cues inside `range`, clipped to it and moved so `origin` (source time) is output time zero.
    func cues(in range: ClosedRange<Double>, origin: Double) -> [Cue] {
        cues.compactMap { cue in
            let start = max(cue.start, range.lowerBound)
            let end = min(cue.end, range.upperBound)
            guard end - start >= 0.05, !cue.text.isEmpty else { return nil }
            return Cue(start: start - origin, end: end - origin, text: cue.text)
        }
    }

    /// Cues from recognised pictures, whose end may be missing: until the next starts, at most 7 s.
    static func cues(from recognised: [SubtitleSearchCue]) -> [Cue] {
        let sorted = recognised.sorted { $0.startTime < $1.startTime }
        return sorted.indices.map { i in
            let cue = sorted[i]
            let next = i + 1 < sorted.count ? sorted[i + 1].startTime : cue.startTime + 7
            let end = cue.endTime ?? min(next, cue.startTime + 7)
            return Cue(start: cue.startTime, end: max(end, cue.startTime + 0.1), text: cue.text)
        }
    }
}

/// Writes prepared text tracks into a muxer interleaved with its other streams. Owned by one
/// export (inside the `MediaExporter` actor); not shared.
final class ExportTextSubtitleWriter {
    private struct Stream {
        let index: Int
        let cues: [ExportTextTrack.Cue]
        var next = 0
    }

    private let tracks: [ExportTextTrack]
    private let range: ClosedRange<Double>
    private var streams: [Stream] = []

    init(tracks: [ExportTextTrack], range: ClosedRange<Double>) {
        self.tracks = tracks
        self.range = range
    }

    /// Adds the streams; call before the header. `origin` is the source time written as output zero.
    func add(to muxer: FFmpegMuxer, origin: Double) throws {
        for track in tracks {
            let index = try muxer.addTextSubtitleStream(language: track.language, title: track.title)
            streams.append(Stream(index: index.intValue, cues: track.cues(in: range, origin: origin)))
        }
    }

    /// Writes cues starting at or before `outputTime`, so they interleave with packets written up to it.
    func write(through outputTime: Double, to muxer: FFmpegMuxer) throws {
        for s in streams.indices {
            while streams[s].next < streams[s].cues.count, streams[s].cues[streams[s].next].start <= outputTime {
                let cue = streams[s].cues[streams[s].next]
                try muxer.writeTextSubtitle(
                    cue.text, start: cue.start, duration: cue.end - cue.start, stream: streams[s].index)
                streams[s].next += 1
            }
        }
    }

    func finish(_ muxer: FFmpegMuxer) throws {
        try write(through: .infinity, to: muxer)
    }
}

extension MediaExporter {
    /// Makes the requested text tracks before any video is written: from the playback caches
    /// where they hold the range, otherwise transcribing or recognising just the range.
    func prepareTextSubtitles(
        decoder: MediaDecoder, range: ClosedRange<Double>, progress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> [ExportTextTrack] {
        var tracks: [ExportTextTrack] = []
        for text in settings.textSubtitles {
            try Task.checkCancellation()
            switch text.source {
            case .speech(let index):
                guard #available(macOS 26, iOS 26, *) else {
                    throw ExportError.invalidSettings([ExportProblem.speechNeedsNewerSystem.message])
                }
                tracks.append(try await transcribedTrack(
                    audioStreamIndex: index, decoder: decoder, range: range, progress: progress))
            case .recognised(let index):
                tracks.append(try await recognisedTrack(
                    subtitleStreamIndex: index, decoder: decoder, range: range, progress: progress))
            }
        }
        return tracks
    }

    @available(macOS 26, iOS 26, *)
    private func transcribedTrack(
        audioStreamIndex: Int, decoder: MediaDecoder, range: ClosedRange<Double>,
        progress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportTextTrack {
        let audio = decoder.videoInfo.audioTracks.first { $0.streamIndex == audioStreamIndex }
        guard let locale = await SpeechSubtitleGenerator.locale(forTrackLanguage: audio?.language) else {
            let code = audio?.language ?? ""
            let name = Locale.current.localizedString(forLanguageCode: code) ?? "this language"
            throw SpeechSubtitleError.unsupportedLanguage(name)
        }
        var options = settings.speech
        options.schedule = .wholeFile
        options.range = range
        let generator = SpeechSubtitleGenerator(
            url: sourceURL, audioStreamIndex: audioStreamIndex, locale: locale, options: options,
            hardware: settings.hardware)
        let latest = LatestCues()
        try await generator.run(
            playhead: { range.lowerBound },
            publish: { [weak self] cues, update in
                if let cues { await latest.set(cues) }
                let (title, detail, fraction) = Self.speechStatus(update)
                await self?.report(.preparing("\(title) · \(detail)"), fraction: fraction, progress: progress)
            })
        let cues = await latest.cues.map { ExportTextTrack.Cue(start: $0.start, end: $0.end, text: $0.lines.joined(separator: "\n")) }
        return ExportTextTrack(
            language: locale.language.languageCode?.identifier(.alpha3),
            title: "\(locale.languageDisplayName) (Generated)", cues: cues)
    }

    private static func speechStatus(_ update: SpeechSubtitleProgress) -> (String, String, Double) {
        switch update.phase {
        case .preparingLanguage(let downloaded):
            return ("Downloading speech model", update.language, downloaded ?? 0)
        case .transcribing, .finished:
            let share = update.duration > 0 ? min(1, update.covered / update.duration) : 0
            return ("Generating subtitles", "\(update.language) · \(Int((share * 100).rounded(.down)))%", share)
        }
    }

    private func recognisedTrack(
        subtitleStreamIndex: Int, decoder: MediaDecoder, range: ClosedRange<Double>,
        progress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportTextTrack {
        guard let track = decoder.videoInfo.subtitleTracks.first(where: {
            $0.streamIndex == subtitleStreamIndex && $0.sourceURL == nil
        }) else {
            throw ExportError.invalidSettings([ExportProblem.noBitmapSubtitleToRecognise(subtitleStreamIndex).message])
        }
        let name = track.language.flatMap { Locale.current.localizedString(forLanguageCode: $0) }
        let title = "\(track.title ?? name ?? "Subtitles") (Recognised)"
        let accuracy = SubtitleOCRAccuracy.current
        let key = SubtitleOCRCache.cacheKey(
            fileURL: sourceURL, streamIndex: subtitleStreamIndex, codecName: track.codecName,
            titleID: decoder.selectedTitleID, accuracy: accuracy)
        if let cached = SubtitleOCRCache.load(key: key) {
            return ExportTextTrack(language: track.language, title: title, cues: ExportTextTrack.cues(from: cached))
        }

        report(.preparing("Reading subtitle pictures"), fraction: 0, progress: progress)
        let frames = try await MediaPlayer.extractEmbeddedBitmapFrames(
            url: sourceURL, streamIndex: subtitleStreamIndex, codecName: track.codecName,
            titleID: decoder.selectedTitleID, videoDuration: decoder.videoInfo.duration)
        // Only the pictures the export shows; the whole track is recognised (and cached) only when it is all exported.
        let shown = frames.filter { ($0.endTime ?? $0.startTime + 7) > range.lowerBound && $0.startTime < range.upperBound }
        var cues: [SubtitleSearchCue] = []
        for try await update in SubtitleOCR.recognizeStream(
            frames: shown, language: track.language, accuracy: accuracy) {
            try Task.checkCancellation()
            let fraction = update.total > 0 ? Double(update.completed) / Double(update.total) : 0
            report(.preparing("Recognising subtitles · \(update.completed) of \(update.total)"),
                   fraction: fraction, progress: progress)
            if update.isFinished { cues = update.cues }
        }
        if shown.count == frames.count { SubtitleOCRCache.save(cues, forKey: key) }
        return ExportTextTrack(language: track.language, title: title, cues: ExportTextTrack.cues(from: cues))
    }
}

/// The newest cues a transcription has published, read once it finishes.
private actor LatestCues {
    private(set) var cues: [TranscriptCue] = []
    func set(_ cues: [TranscriptCue]) { self.cues = cues }
}
