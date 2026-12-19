@preconcurrency import AVFoundation
import Accelerate
import Foundation
import MediaCore
import Speech

extension Locale {
    /// The language alone ("English", not "English (United Kingdom)"), for notices and track titles.
    var languageDisplayName: String {
        language.languageCode.flatMap { Locale.current.localizedString(forLanguageCode: $0.identifier) }
            ?? Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }
}

/// How subtitles are generated from a file's speech.
public struct SpeechSubtitleOptions: Sendable, Equatable {
    public enum Schedule: String, Sendable, CaseIterable {
        /// Read the whole file ahead of playback, starting at the playhead.
        case wholeFile
        /// Read only a little ahead of the playhead: for network shares and other slow sources.
        case aroundPlayhead
    }

    public var schedule: Schedule
    /// Pieces transcribed at once.
    public var jobs: Int
    /// Use the centre channel of surround tracks, where dialogue usually is.
    public var preferCentreChannel: Bool
    /// How far ahead of the playhead `aroundPlayhead` reads, in seconds.
    public var lookahead: Double
    /// `wholeFile` only: transcribe just this stretch (an export's range); progress counts within it.
    public var range: ClosedRange<Double>?

    public init(
        schedule: Schedule, jobs: Int, preferCentreChannel: Bool = true,
        lookahead: Double = 90, range: ClosedRange<Double>? = nil
    ) {
        self.schedule = schedule
        self.jobs = max(1, jobs)
        self.preferCentreChannel = preferCentreChannel
        self.lookahead = lookahead
        self.range = range
    }

    /// `aroundPlayhead` for files on network volumes, otherwise `wholeFile`.
    public static func automaticSchedule(for url: URL) -> Schedule {
        let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey])
        return values?.volumeIsLocal == false ? .aroundPlayhead : .wholeFile
    }

    /// Parallel jobs suited to this machine: more performance cores sustain more recognisers.
    public static var automaticJobs: Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        return cores >= 10 ? 4 : cores >= 8 ? 2 : 1
    }
}

/// Where subtitle generation has got to.
public struct SpeechSubtitleProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// Downloading the language's speech model; the fraction when known.
        case preparingLanguage(Double?)
        case transcribing
        case finished
    }

    public var phase: Phase
    /// Seconds of the file transcribed so far.
    public var covered: Double
    public var duration: Double
    /// Language in use, as a display name.
    public var language: String
    /// Reading only around the playhead: the work never ends while the file plays, so a progress notice means
    /// little, and is shown only while the language downloads.
    public var followsPlayhead = false

    /// Whether a progress notice is worth showing.
    public var showsNotice: Bool {
        if case .preparingLanguage = phase { return true }
        return !followsPlayhead
    }
}

public enum SpeechSubtitleError: LocalizedError, Equatable {
    case unsupported
    case unsupportedLanguage(String)
    case noAudio
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported: "Generating subtitles needs macOS 26 or later."
        case .unsupportedLanguage(let name): "Speech recognition isn’t available for \(name)."
        case .noAudio: "This video has no audio track to transcribe."
        case .failed(let reason): reason
        }
    }
}

/// Generates subtitles from a file's audio with the system speech model (`SpeechTranscriber`).
///
/// One reader decodes the audio track in order and cuts it into pieces at quiet moments; a pool of workers
/// transcribes pieces in parallel, each with its own `SpeechAnalyzer`. Finished words go into a
/// `GeneratedTranscript`, which is cached on disk and published as cues after every piece.
///
/// The reader starts at the playhead. `wholeFile` reads on to the end, then wraps round to fill in the start;
/// `aroundPlayhead` stays within `lookahead` of the playhead and restarts where the viewer seeks to.
@available(macOS 26, iOS 26, *)
actor SpeechSubtitleGenerator {
    struct Piece: Sendable {
        let start: Double
        let samples: [Float]
        var end: Double { start + Double(samples.count) / SpeechAudioReader.sampleRate }
        var range: ClosedRange<Double> { start...end }
    }

    typealias Playhead = @Sendable () async -> Double
    typealias Publish = @Sendable (_ cues: [TranscriptCue]?, _ progress: SpeechSubtitleProgress) async -> Void

    static let model = "apple-speechtranscriber-2"

    private let url: URL
    private let audioStreamIndex: Int
    private let locale: Locale
    private let options: SpeechSubtitleOptions
    private let hardware: HardwareCodecs?
    private let cacheKey: String
    private let languageName: String
    private var transcript: GeneratedTranscript

    private var queue: [Piece] = []
    /// Ranges queued or being transcribed; the reader treats them as done.
    private var claimed: [ClosedRange<Double>] = []
    /// Seconds heard so far of each piece being transcribed, by piece start, so progress moves within pieces.
    private var heard: [Double: Double] = [:]
    private var lastProgressPublish = ContinuousClock.now
    private var readerFinished = false
    private var liveWorkers = 0
    private var lastFailure: Error?

    init(url: URL, audioStreamIndex: Int, locale: Locale, options: SpeechSubtitleOptions, hardware: HardwareCodecs?) {
        self.url = url
        self.audioStreamIndex = audioStreamIndex
        self.locale = locale
        self.options = options
        self.hardware = hardware
        cacheKey = GeneratedSubtitleCache.key(
            fileURL: url, audioStreamIndex: audioStreamIndex, locale: locale.identifier, model: Self.model)
        languageName = locale.languageDisplayName
        transcript = GeneratedSubtitleCache.load(key: cacheKey) ?? GeneratedTranscript()
    }

    /// The best supported locale for a track's language (ISO 639 code), in the user's region where possible.
    static func locale(forTrackLanguage language: String?) async -> Locale? {
        var candidates: [Locale] = []
        if let language, !["und", "mis", "mul", "zxx"].contains(language.lowercased()) {
            let code = Locale.LanguageCode(language.lowercased())
            let short = code.identifier(.alpha2) ?? code.identifier
            if let region = Locale.current.region?.identifier {
                candidates.append(Locale(identifier: "\(short)-\(region)"))
            }
            candidates.append(Locale(identifier: short))
        } else {
            candidates.append(Locale.current)
        }
        for candidate in candidates {
            if let supported = await SpeechTranscriber.supportedLocale(equivalentTo: candidate) { return supported }
        }
        return nil
    }

    static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    // MARK: Running

    func run(playhead: @escaping Playhead, publish: @escaping Publish) async throws {
        let builder = Self.cueBuilder
        if !transcript.words.isEmpty {
            await publish(builder.cues(from: transcript.words), progress(isDone ? .finished : .transcribing))
        }
        if isDone { return }

        let preparing = progress(.preparingLanguage(nil))
        try await installAssets { fraction in
            var update = preparing
            update.phase = .preparingLanguage(fraction)
            await publish(nil, update)
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [Self.makeTranscriber(locale: locale)])
        else { throw SpeechSubtitleError.unsupportedLanguage(languageName) }

        let laneCount = options.schedule == .wholeFile ? options.jobs : 1
        for _ in 0..<laneCount {
            let reader = try await SpeechAudioReader(
                url: url, audioStreamIndex: audioStreamIndex, preferCentre: options.preferCentreChannel,
                hardware: hardware)
            lanes.append(Lane(reader: reader))
        }
        defer {
            for lane in lanes { lane.reader.close() }
            lanes.removeAll()
        }
        transcript.duration = lanes[0].reader.duration
        await publish(builder.cues(from: transcript.words), progress(.transcribing))

        liveWorkers = options.jobs
        let ignoreLimits = options.jobs > 1
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.readPieces(playhead: playhead) }
            for _ in 0..<options.jobs {
                group.addTask {
                    try await self.work(
                        format: format, ignoreLimits: ignoreLimits, playhead: playhead, publish: publish)
                }
            }
            try await group.waitForAll()
        }
        GeneratedSubtitleCache.save(transcript, key: cacheKey)
        await publish(builder.cues(from: transcript.words), progress(.finished))
    }

    /// Whether everything asked for (the range, or the whole file) is transcribed.
    private var isDone: Bool { transcript.isComplete(over: options.range) }

    private func progress(_ phase: SpeechSubtitleProgress.Phase) -> SpeechSubtitleProgress {
        let inFlight = heard.values.reduce(0, +)
        var covered = transcript.coveredSeconds + inFlight
        var duration = transcript.duration
        if let range = options.range {
            let end = duration > 0 ? min(range.upperBound, duration) : range.upperBound
            covered = transcript.coveredSeconds(in: range) + inFlight
            duration = max(0, end - range.lowerBound)
        }
        return SpeechSubtitleProgress(
            phase: phase, covered: covered, duration: duration, language: languageName,
            followsPlayhead: options.schedule == .aroundPlayhead)
    }

    static var cueBuilder: TranscriptCueBuilder {
        TranscriptCueBuilder()
    }

    private func installAssets(progress: @escaping @Sendable (Double?) async -> Void) async throws {
        let transcriber = Self.makeTranscriber(locale: locale)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        await progress(nil)
        let watcher = Task {
            while !Task.isCancelled {
                await progress(request.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { watcher.cancel() }
        try await request.downloadAndInstall()
    }

    // MARK: Reading

    /// Seconds per piece: short at a (re)start so the first cues come quickly, longer after.
    private func pieceLength(first: Bool) -> Double {
        if first { return 10 }
        return options.schedule == .aroundPlayhead ? 30 : 180
    }

    private func isClaimed(_ time: Double) -> ClosedRange<Double>? {
        transcript.coveredRange(containing: time) ?? claimed.first { $0.contains(time) }
    }

    /// The first time at or after `time` not yet transcribed or claimed, or nil if none remains before the end.
    private func firstOpen(from time: Double) -> Double? {
        var t = max(0, time)
        while let range = isClaimed(t) { t = range.upperBound + 0.001 }
        return t < transcript.duration - 0.5 ? t : nil
    }

    /// Start of the next done or claimed range after `time`.
    private func nextClaimedStart(after time: Double) -> Double? {
        (transcript.covered + claimed).map(\.lowerBound).filter { $0 > time }.min()
    }

    /// One reader and the audio it has read but not yet cut into a piece.
    struct Lane {
        let reader: SpeechAudioReader
        /// Audio read but not yet cut, starting at `carryStart`.
        var carry: [Float] = []
        var carryStart = 0.0
        /// Where the lane last (re)started.
        var restartedAt = -1.0
        var first = true
        var readHead: Double { carryStart + Double(carry.count) / SpeechAudioReader.sampleRate }
    }

    /// Readers, used only by the reading tasks: one around the playhead, one per job for the whole file.
    private var lanes: [Lane] = []
    /// Stretches of the file still to read in whole-file mode, nearest the playhead first.
    private var segments: [ClosedRange<Double>] = []
    private var activeLanes = 0

    private func restart(_ lane: Int, at time: Double) async throws {
        try await lanes[lane].reader.seek(to: time)
        lanes[lane].carry.removeAll(keepingCapacity: true)
        lanes[lane].carryStart = time
        lanes[lane].restartedAt = time
        lanes[lane].first = true
    }

    /// Splits what is still open into about `count` stretches, from the playhead to the end and then from the
    /// start, so each lane reads its own part of the file.
    private func planSegments(from playhead: Double, count: Int) -> [ClosedRange<Double>] {
        var open: [ClosedRange<Double>] = []
        var bounds = [(playhead, transcript.duration)]
        if playhead > 0 { bounds.append((0, playhead)) }
        if let range = options.range {
            bounds = [(max(0, range.lowerBound), min(range.upperBound, transcript.duration))]
        }
        for (from, to) in bounds {
            var t = from
            while t < to - 0.5 {
                if let done = transcript.coveredRange(containing: t) {
                    t = done.upperBound + 0.001
                    continue
                }
                let end = min(to, transcript.covered.map(\.lowerBound).filter { $0 > t }.min() ?? to)
                open.append(t...end)
                t = end
            }
        }
        let total = open.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        let target = max(60, total / Double(max(1, count)))
        var result: [ClosedRange<Double>] = []
        for range in open {
            var t = range.lowerBound
            while t < range.upperBound - 0.5 {
                let end = range.upperBound - t < target * 1.5 ? range.upperBound : t + target
                result.append(t...end)
                t = end
            }
        }
        return result
    }

    private func readPieces(playhead: Playhead) async throws {
        defer { readerFinished = true }
        guard !lanes.isEmpty else { return }
        if options.schedule == .aroundPlayhead {
            try await readAroundPlayhead(playhead: playhead)
            return
        }
        segments = planSegments(from: await playhead(), count: lanes.count)
        activeLanes = lanes.count
        try await withThrowingTaskGroup(of: Void.self) { group in
            for lane in lanes.indices {
                group.addTask { try await self.readSegments(lane: lane) }
            }
            try await group.waitForAll()
        }
    }

    /// Whole file: each lane takes the next stretch and reads it into pieces until none is left.
    private func readSegments(lane: Int) async throws {
        defer { activeLanes -= 1 }
        while !segments.isEmpty {
            let segment = segments.removeFirst()
            try await restart(lane, at: segment.lowerBound)
            while lanes[lane].readHead < segment.upperBound - 0.05 || !lanes[lane].carry.isEmpty {
                try Task.checkCancellation()
                if let lastFailure, liveWorkers == 0 { throw lastFailure }
                if queue.count >= options.jobs + lanes.count {
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                if lanes[lane].carry.isEmpty, let done = transcript.coveredRange(containing: lanes[lane].carryStart + 0.01) {
                    guard done.upperBound < segment.upperBound - 0.5 else { break }
                    try await restart(lane, at: done.upperBound)
                    continue
                }
                guard try await readPiece(lane: lane, until: segment.upperBound) else { break }
            }
        }
    }

    /// Around the playhead: one lane, kept within `lookahead` of the playhead and restarted on seeks.
    private func readAroundPlayhead(playhead: Playhead) async throws {
        guard let start = firstOpen(from: await playhead()) else { return }
        try await restart(0, at: start)

        while true {
            try Task.checkCancellation()
            if let lastFailure, liveWorkers == 0 { throw lastFailure }
            let time = await playhead()
            let readHead = lanes[0].readHead

            // A seek before what is being read, or past the window, restarts at the first open time there.
            if let open = firstOpen(from: time),
                open < lanes[0].restartedAt - 0.5 || open > readHead + options.lookahead
            {
                try await restart(0, at: open)
                continue
            }
            if readHead > time + options.lookahead || queue.count >= options.jobs {
                try await Task.sleep(for: .milliseconds(250))
                continue
            }
            // Skip what is already done.
            if lanes[0].carry.isEmpty, let done = isClaimed(lanes[0].carryStart + 0.01) {
                if let next = firstOpen(from: done.upperBound) {
                    try await restart(0, at: next)
                } else {
                    if transcript.isComplete { return }
                    try await Task.sleep(for: .milliseconds(500))
                }
                continue
            }
            if try await !readPiece(lane: 0, until: transcript.duration) {
                if transcript.isComplete { return }
                // End of the audio: wait for a seek back to somewhere still open.
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Reads and queues the lane's next piece, ending by `limit` and before anything already done or claimed.
    /// False at the end of the audio, which marks the rest of the file done.
    private func readPiece(lane: Int, until limit: Double) async throws -> Bool {
        let rate = SpeechAudioReader.sampleRate
        let carryStart = lanes[lane].carryStart
        var length = min(pieceLength(first: lanes[lane].first), limit - carryStart)
        let blocked = nextClaimedStart(after: carryStart)
        if let blocked { length = min(length, blocked - carryStart) }
        length = max(length, 0.05)
        let wanted = Int(length * rate)
        let have = lanes[lane].carry.count
        if have < wanted {
            let samples = try await lanes[lane].reader.read(seconds: Double(wanted - have) / rate)
            lanes[lane].carry += samples
        }
        var carry = lanes[lane].carry
        guard !carry.isEmpty else {
            // Nothing to hear after here, even if the video runs on.
            if carryStart < transcript.duration {
                transcript.merge([], over: carryStart...transcript.duration)
            }
            return false
        }

        // Cut at the quietest moment in the last quarter, unless this is the end or a boundary.
        var cut = min(carry.count, wanted)
        if carry.count >= wanted, wanted > Int(4 * rate), limit > carryStart + length + 0.1,
            blocked.map({ $0 > carryStart + length + 0.1 }) ?? true
        {
            let window = Int((length * 0.25) * rate)
            let windowStart = wanted - window
            let hop = 0.05
            let hopSamples = Int(hop * rate)
            var envelope: [Float] = []
            var i = windowStart
            carry.withUnsafeBufferPointer { samples in
                while i + hopSamples <= wanted {
                    var power: Float = 0
                    vDSP_measqv(samples.baseAddress! + i, 1, &power, vDSP_Length(hopSamples))
                    envelope.append(power)
                    i += hopSamples
                }
            }
            let time = SpeechPiecePlanner.quietestCut(
                envelope: envelope, origin: carryStart + Double(windowStart) / rate, hop: hop,
                from: carryStart + length * 0.75, to: carryStart + length)
            cut = min(carry.count, max(1, Int(((time - carryStart) * rate).rounded())))
        }
        let piece = Piece(start: carryStart, samples: Array(carry[..<cut]))
        carry.removeFirst(cut)
        lanes[lane].carry = carry
        lanes[lane].carryStart = piece.end
        lanes[lane].first = false
        claimed.append(piece.range)
        queue.append(piece)
        return true
    }

    // MARK: Transcribing

    private func nextPiece(playhead: Playhead) async throws -> Piece? {
        while true {
            try Task.checkCancellation()
            if !queue.isEmpty {
                // Nearest the playhead first, so a seek gets its subtitles soonest.
                let time = await playhead()
                guard !queue.isEmpty else { continue }
                let best = queue.indices.min {
                    Self.distance(queue[$0], to: time) < Self.distance(queue[$1], to: time)
                }!
                return queue.remove(at: best)
            }
            if readerFinished, queue.isEmpty { return nil }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func distance(_ piece: Piece, to time: Double) -> Double {
        piece.end < time ? 1e9 + time - piece.end : max(0, piece.start - time)
    }

    private func work(
        format: AVAudioFormat, ignoreLimits: Bool, playhead: Playhead, publish: @escaping Publish
    ) async throws {
        while let piece = try await nextPiece(playhead: playhead) {
            do {
                let words = try await Self.transcribe(
                    piece, locale: locale, format: format, ignoreLimits: ignoreLimits
                ) { seconds in
                    await self.hear(piece, seconds: seconds, publish: publish)
                }
                await complete(piece, words: words, publish: publish)
            } catch {
                heard[piece.start] = nil
                if Task.isCancelled { throw CancellationError() }
                // The recogniser failed, perhaps for lack of resources: hand the piece to another worker.
                queue.insert(piece, at: 0)
                lastFailure = error
                liveWorkers -= 1
                if liveWorkers == 0 {
                    throw SpeechSubtitleError.failed(error.localizedDescription)
                }
                return
            }
        }
    }

    /// Progress within a piece: publishes at most a few times a second, without new cues.
    private func hear(_ piece: Piece, seconds: Double, publish: Publish) async {
        guard claimed.contains(piece.range) else { return }
        heard[piece.start] = min(seconds, piece.end - piece.start)
        guard lastProgressPublish.duration(to: .now) > .milliseconds(250) else { return }
        lastProgressPublish = .now
        await publish(nil, progress(.transcribing))
    }

    private func complete(_ piece: Piece, words: [TranscribedWord], publish: Publish) async {
        heard[piece.start] = nil
        claimed.removeAll { $0 == piece.range }
        transcript.merge(words, over: piece.range)
        GeneratedSubtitleCache.save(transcript, key: cacheKey)
        lastProgressPublish = .now
        await publish(Self.cueBuilder.cues(from: transcript.words), progress(.transcribing))
    }

    /// Words in one piece, in media time.
    static func transcribe(
        _ piece: Piece, locale: Locale, format: AVAudioFormat, ignoreLimits: Bool,
        heard: @escaping @Sendable (Double) async -> Void
    ) async throws -> [TranscribedWord] {
        let transcriber = makeTranscriber(locale: locale)
        let analyzerOptions: SpeechAnalyzer.Options
        if #available(macOS 27, iOS 27, *) {
            // Our own worker count is the limit; failures beyond what the hardware sustains are recovered by `work`.
            analyzerOptions = SpeechAnalyzer.Options(
                priority: .utility, modelRetention: .processLifetime, ignoresResourceLimits: ignoreLimits)
        } else {
            analyzerOptions = SpeechAnalyzer.Options(priority: .utility, modelRetention: .processLifetime)
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: analyzerOptions)
        // Fed a second at a time, as a live or file source would be: one long buffer loses speech.
        let chunk = Int(SpeechAudioReader.sampleRate)
        var inputs: [AnalyzerInput] = []
        var offset = 0
        while offset < piece.samples.count {
            let end = min(piece.samples.count, offset + chunk)
            let buffer = try analyzerBuffer(Array(piece.samples[offset..<end]), format: format)
            inputs.append(AnalyzerInput(
                buffer: buffer,
                bufferStartTime: CMTime(value: CMTimeValue(offset), timescale: CMTimeScale(SpeechAudioReader.sampleRate))))
            offset = end
        }
        let stream = AsyncStream<AnalyzerInput> { continuation in
            for input in inputs { continuation.yield(input) }
            continuation.finish()
        }

        return try await withTaskCancellationHandler {
            async let collected: [TranscribedWord] = {
                var words: [TranscribedWord] = []
                for try await result in transcriber.results {
                    words += Self.words(in: result.text, offset: piece.start)
                    await heard(result.range.end.seconds)
                }
                return words
            }()
            if let last = try await analyzer.analyzeSequence(stream) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await collected
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// 16 kHz mono samples in the analyser's format (which, being sample-accurate, it never converts itself).
    static func analyzerBuffer(_ samples: [Float], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let source = AVAudioFormat(standardFormatWithSampleRate: SpeechAudioReader.sampleRate, channels: 1),
            let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(max(1, samples.count)))
        else { throw SpeechSubtitleError.failed("Couldn’t prepare audio for recognition.") }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer {
            buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count)
        }
        if format == source { return buffer }
        guard let converter = AVAudioConverter(from: source, to: format),
            let output = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(Double(samples.count) * format.sampleRate / source.sampleRate) + 1024)
        else { throw SpeechSubtitleError.failed("Couldn’t convert audio for recognition.") }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw error ?? SpeechSubtitleError.failed("Couldn’t convert audio for recognition.") }
        return output
    }

    static func words(in text: AttributedString, offset: Double) -> [TranscribedWord] {
        text.runs.compactMap { run in
            guard let range = run.audioTimeRange else { return nil }
            let word = String(text[run.range].characters)
            guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return TranscribedWord(
                text: word, start: range.start.seconds + offset, end: range.end.seconds + offset)
        }
    }
}
