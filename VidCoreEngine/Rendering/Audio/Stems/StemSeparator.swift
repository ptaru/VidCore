@preconcurrency import AVFoundation
@preconcurrency import CoreML
import Foundation
import MediaCore
import os

public struct StemSeparationProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Loading (and on first use compiling) the model.
        case loading
        /// The model is loaded; separating the first chunk.
        case separating
        case running
    }

    public var phase: Phase
    public var modelTitle: String
    /// Seconds of audio separated per second of work, over the chunks so far.
    public var realtimeFactor: Double?
    /// Compute units the model was loaded with, for display ("Neural Engine", "GPU", …).
    public var computeUnits: String

    public init(phase: Phase, modelTitle: String, realtimeFactor: Double?, computeUnits: String) {
        self.phase = phase
        self.modelTitle = modelTitle
        self.realtimeFactor = realtimeFactor
        self.computeUnits = computeUnits
    }
}

/// Timings of one separated chunk for `--stem-test`/`--stem-timing`: overlapping pipeline steps make
/// `total` wall time added (< `read` + `separate`); `separate` sums `encode` (with resampling), `predict` and `decode`.
public struct StemChunkTiming: Sendable {
    public let index: Int
    public let read: Double
    public let separate: Double
    public let total: Double
    public let encode: Double
    public let predict: Double
    public let decode: Double
}

/// Separates audio around the playhead into a `StemStore` chunk by chunk, never writing to disk.
/// Whole files within `wholeFileBytes` separate in full; longer ones keep `behind`/`ahead` seconds around seeks.
public actor StemSeparator {
    static let logger = Logger(subsystem: "VidCore", category: "Stems")
    public static let ahead = 60.0
    public static let behind = 20.0
    /// The most memory a whole file's stems may take: about ten minutes of stereo vocals.
    #if os(iOS)
    static let wholeFileBytes = 160.0 * 1_048_576
    #else
    static let wholeFileBytes = 256.0 * 1_048_576
    #endif
    /// Models loaded once in this process, which load again from Core ML's cache in moments.
    private static let loadedModels = OSAllocatedUnfairLock(initialState: Set<String>())

    public nonisolated let store: StemStore
    private let info: StemModelInfo
    private let manifest: StemModelManifest
    private let url: URL
    private let streamIndex: Int
    private let preference: StemComputePreference
    /// As playback decodes, since its residual is taken from that signal.
    private let reducesLoudSounds: Bool
    private var timings: [StemChunkTiming] = []
    /// How long the model took to load, or nil while it is still loading.
    private(set) var modelLoadSeconds: Double?
    private var idle: Task<Void, Error>?
    /// Set by `wake`, so a seek during a pass is not slept on.
    private var woken = false
    /// Source rate and separated channel count, once a chunk has been read.
    private var layout: (rate: Double, channels: Int)?

    public init(
        model info: StemModelInfo, url: URL, audioStreamIndex: Int, preference: StemComputePreference = .automatic,
        reducesLoudSounds: Bool = false
    ) throws {
        guard let manifest = info.manifest else { throw StemManifestError.invalid(info.problem ?? "No manifest.") }
        self.info = info
        self.manifest = manifest
        self.url = url
        streamIndex = audioStreamIndex
        self.preference = preference
        self.reducesLoudSounds = reducesLoudSounds
        store = StemStore(
            grid: StemChunkGrid(samples: manifest.chunk.samples, sampleRate: manifest.sampleRate, overlap: manifest.chunk.overlap),
            stemNames: manifest.outputs.flatMap(\.stems))
    }

    public var chunkTimings: [StemChunkTiming] { timings }

    private nonisolated var modelKey: String { "\(info.name)#\(preference.rawValue)" }
    nonisolated var isModelLoaded: Bool { Self.loadedModels.withLock { $0.contains(modelKey) } }

    func wake() {
        woken = true
        idle?.cancel()
    }

    private func waitForPlayhead() async throws {
        guard !woken else { return }
        let sleep = Task { try await Task.sleep(for: .milliseconds(250)) }
        idle = sleep
        await withTaskCancellationHandler {
            _ = await sleep.result
        } onCancel: {
            sleep.cancel()
        }
        idle = nil
        try Task.checkCancellation()
    }

    private struct SeparatedChunk {
        let index: Int
        let format: AVAudioFormat
        let plan: StemChannelPlan
        let firstSample: Int
        let source: [[Float]]
    }

    private struct PreparedChunk {
        let chunk: SeparatedChunk
        /// One per channel group of the plan.
        let encoded: [StemTensorCodec.Encoded]
        let read: Double
        let encode: Double
    }

    private struct Pipeline {
        /// The model has run on this chunk; it is still to be decoded.
        var predicted: (prepared: PreparedChunk, outputs: [[String: [Float]]], seconds: Double)?
        /// The chunk read ahead, nil inside when it holds no audio. A seek can leave it unwanted.
        var ahead: (index: Int, prepared: PreparedChunk?)?
        /// Wall time not yet counted against a finished chunk.
        var busy = 0.0
    }

    /// Reuses read-ahead if present; nil when the chunk has no audio.
    private func prepared(
        _ index: Int, _ pipeline: inout Pipeline, reader: StemAudioReader, model: StemSeparationModel
    ) async throws -> PreparedChunk? {
        if let ahead = pipeline.ahead, ahead.index == index {
            pipeline.ahead = nil
            return ahead.prepared
        }
        let began = ContinuousClock.now
        let result = try await prepare(index, reader: reader, model: model)
        pipeline.busy += (ContinuousClock.now - began).seconds
        return result
    }

    private func prepare(
        _ index: Int, reader: StemAudioReader, model: StemSeparationModel
    ) async throws -> PreparedChunk? {
        let grid = store.grid
        let began = ContinuousClock.now
        guard let (format, firstSample, source) = try await reader.window(
            at: grid.start(of: index), duration: grid.duration, rateHint: manifest.sampleRate
        ) else { return nil }
        let plan = StemChannelPlan(format: format, modelChannels: manifest.channels)
        store.configure(sampleRate: format.sampleRate, plan: plan)
        layout = (format.sampleRate, plan.groups.joined().count)
        let read = ContinuousClock.now
        let encoded = encode(source, plan: plan, rate: format.sampleRate, model: model)
        return PreparedChunk(
            chunk: SeparatedChunk(index: index, format: format, plan: plan, firstSample: firstSample, source: source),
            encoded: encoded, read: (read - began).seconds, encode: (ContinuousClock.now - read).seconds)
    }

    /// Runs the model on `job`, decodes the previous chunk (calling `completed`) and reads/encodes `upcoming`.
    @discardableResult
    private func step(
        _ pipeline: inout Pipeline, job: PreparedChunk?, upcoming: Int?, reader: StemAudioReader,
        model: StemSeparationModel, completed: (SeparatedChunk) throws -> Void = { _ in }
    ) async throws -> Bool {
        let began = ContinuousClock.now
        let previous = pipeline.predicted
        pipeline.predicted = nil
        let predictor = model.predictor
        let inputs = job?.encoded.map(\.input) ?? []
        async let prediction = predictor.predict(inputs)

        var decode = 0.0
        if let previous {
            let chunk = previous.prepared.chunk
            let decoding = ContinuousClock.now
            let stems = try self.decode(previous.outputs, previous.prepared, model: model)
            try Task.checkCancellation()
            store.insert(
                StemStore.Chunk(firstSample: chunk.firstSample, count: chunk.source[0].count, stems: stems),
                index: chunk.index)
            decode = (ContinuousClock.now - decoding).seconds
            try completed(chunk)
        }
        if let upcoming, pipeline.ahead?.index != upcoming {
            pipeline.ahead = (upcoming, try await prepare(upcoming, reader: reader, model: model))
        }
        let (outputs, seconds) = try await prediction
        if let job { pipeline.predicted = (job, outputs, seconds) }

        pipeline.busy += (ContinuousClock.now - began).seconds
        guard let previous else { return false }
        let done = previous.prepared
        timings.append(StemChunkTiming(
            index: done.chunk.index, read: done.read, separate: done.encode + previous.seconds + decode,
            total: pipeline.busy, encode: done.encode, predict: previous.seconds, decode: decode))
        pipeline.busy = 0
        return true
    }

    /// Runs until cancelled, following `playhead` and reporting progress via `report`.
    public func run(
        playhead: @escaping @Sendable () async -> Double,
        report: @escaping @Sendable (StemSeparationProgress) async -> Void
    ) async throws {
        let unitsName = Self.describe(StemSeparationModel.computeUnits(preference, manifest: manifest))
        await report(StemSeparationProgress(phase: .loading, modelTitle: manifest.title, realtimeFactor: nil, computeUnits: unitsName))
        let began = ContinuousClock.now
        let model = try await StemSeparationModel.load(info, preference: preference)
        modelLoadSeconds = (ContinuousClock.now - began).seconds
        let key = modelKey
        Self.loadedModels.withLock { _ = $0.insert(key) }
        let reader = try await StemAudioReader(
            url: url, audioStreamIndex: streamIndex, reducesLoudSounds: reducesLoudSounds)
        defer { reader.close() }
        await report(StemSeparationProgress(phase: .separating, modelTitle: manifest.title, realtimeFactor: nil, computeUnits: unitsName))
        let grid = store.grid

        // Chunks with no audio, such as past a container's overstated end.
        var empty: Set<Int> = []
        var pipeline = Pipeline()

        while !Task.isCancelled {
            woken = false
            let now = await playhead()
            let duration = reader.duration
            let bytes = grid.storageBytes(
                duration: duration, sampleRate: layout?.rate ?? manifest.sampleRate,
                channels: layout?.channels ?? 2, stems: store.stemNames.count)
            let wholeFile = bytes <= Self.wholeFileBytes
            // A chunk the model has already run on counts as done: it is stored by the next step.
            func plan(besides running: Int?) -> StemChunkPlan {
                grid.plan(
                    playhead: now, duration: duration, behind: Self.behind, ahead: Self.ahead, wholeFile: wholeFile,
                    isDone: { store.contains($0) || empty.contains($0) || $0 == running })
            }
            let next = plan(besides: pipeline.predicted?.prepared.chunk.index)
            store.keep(next.keep)
            var job: PreparedChunk?
            var upcoming: Int?
            if let index = next.next {
                guard let found = try await prepared(index, &pipeline, reader: reader, model: model) else {
                    empty.insert(index)
                    continue
                }
                job = found
                upcoming = plan(besides: index).next
            } else if pipeline.predicted == nil {
                try await waitForPlayhead()
                continue
            }
            let finished = try await step(&pipeline, job: job, upcoming: upcoming, reader: reader, model: model)
            if finished {
                await report(StemSeparationProgress(
                    phase: .running, modelTitle: manifest.title, realtimeFactor: realtimeFactor, computeUnits: unitsName))
            }
        }
    }

    /// Seconds of audio separated per second of work so far.
    private var realtimeFactor: Double? {
        let work = timings.reduce(0) { $0 + $1.total }
        return work > 0 ? Double(timings.count) * store.grid.duration / work : nil
    }

    /// Separates `start ..< end` for stem export, passing finished spans' mix and stems to `write` (nothing kept).
    public func separateFile(
        from start: Double, to end: Double?,
        write: (AVAudioFormat, _ residualChannels: [Int], _ firstSample: Int, _ mix: [[Float]], _ stems: [String: [Int: [Float]]]) throws -> Void
    ) async throws -> (realtimeFactor: Double?, computeUnits: String) {
        let model = try await StemSeparationModel.load(info, preference: preference)
        let reader = try await StemAudioReader(
            url: url, audioStreamIndex: streamIndex, reducesLoudSounds: reducesLoudSounds)
        defer { reader.close() }
        let grid = store.grid
        let finish = min(end ?? .infinity, reader.duration > 0 ? reader.duration : .infinity)
        guard finish.isFinite, finish > start else { throw CocoaError(.fileReadCorruptFile) }
        guard let first = grid.chunks(covering: start, start + 0.001)?.lowerBound else { return (nil, "") }
        var written: Int?
        var index = first
        var pipeline = Pipeline()
        var ended = false
        while true {
            try Task.checkCancellation()
            var job: PreparedChunk?
            if !ended, grid.start(of: index) < finish {
                job = try await prepared(index, &pipeline, reader: reader, model: model)
                ended = job == nil
            }
            if job == nil, pipeline.predicted == nil { break }
            let upcoming = job != nil && grid.start(of: index + 1) < finish ? index + 1 : nil
            try await step(&pipeline, job: job, upcoming: upcoming, reader: reader, model: model) { chunk in
                let rate = chunk.format.sampleRate
                // Everything before the next chunk's start is final once this chunk is in.
                let from = written ?? Int((start * rate).rounded())
                let until = min(Int((grid.start(of: chunk.index + 1) * rate).rounded()), Int((finish * rate).rounded()))
                if until > from {
                    // A gap would shorten the file without a word.
                    guard let (_, stems) = store.stems(pts: Double(from) / rate, frames: until - from, format: chunk.format)
                    else { throw CocoaError(.fileReadCorruptFile) }
                    let offset = from - chunk.firstSample
                    let mix = chunk.source.map { Array($0[offset..<(offset + until - from)]) }
                    try write(chunk.format, chunk.plan.residual, from, mix, stems)
                    written = until
                }
                store.keep(chunk.index...chunk.index)
            }
            index += 1
        }
        return (realtimeFactor, Self.describe(model.computeUnits))
    }

    private func encode(
        _ source: [[Float]], plan: StemChannelPlan, rate: Double, model: StemSeparationModel
    ) -> [StemTensorCodec.Encoded] {
        let modelRate = manifest.sampleRate
        return plan.groups.map { group in
            var input = group.map { source[$0] }
            if manifest.channels == 2, input.count == 1 { input.append(input[0]) }
            if manifest.channels == 1, input.count == 2 {
                input = [zip(input[0], input[1]).map { ($0 + $1) / 2 }]
            }
            if rate != modelRate {
                input = Self.resample(input, from: rate, to: modelRate, count: manifest.chunk.samples)
            }
            return model.encode(input)
        }
    }

    /// Stem → source channel → samples at the source rate, from the model's outputs for each channel group.
    private func decode(
        _ outputs: [[String: [Float]]], _ prepared: PreparedChunk, model: StemSeparationModel
    ) throws -> [String: [Int: [Float]]] {
        let modelRate = manifest.sampleRate
        let chunk = prepared.chunk
        let rate = chunk.format.sampleRate
        var result: [String: [Int: [Float]]] = [:]
        for (position, group) in chunk.plan.groups.enumerated() {
            let separated = try model.decode(outputs[position], encoded: prepared.encoded[position])
            for (stem, channels) in separated {
                var output = channels
                if rate != modelRate {
                    output = Self.resample(output, from: modelRate, to: rate, count: chunk.source[0].count)
                }
                if group.count == 1 {
                    // A lone channel fed as a pair comes back as the mean of the pair.
                    let mono = output.count == 2 ? zip(output[0], output[1]).map { ($0 + $1) / 2 } : output[0]
                    result[stem, default: [:]][group[0]] = mono
                } else {
                    for (i, channel) in group.enumerated() { result[stem, default: [:]][channel] = output[i] }
                }
            }
        }
        return result
    }

    /// Resamples planar channels in one pass; `.normal` priming keeps sample alignment needed for subtraction.
    static func resample(_ channels: [[Float]], from source: Double, to target: Double, count: Int) -> [[Float]] {
        let layout = AVAudioChannelCount(channels.count)
        guard let inFormat = AVAudioFormat(standardFormatWithSampleRate: source, channels: layout),
            let outFormat = AVAudioFormat(standardFormatWithSampleRate: target, channels: layout),
            let converter = AVAudioConverter(from: inFormat, to: outFormat),
            let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(channels[0].count)),
            let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(count + 4_096))
        else { return channels.map { _ in [Float](repeating: 0, count: count) } }
        converter.primeMethod = .normal
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        input.frameLength = AVAudioFrameCount(channels[0].count)
        for (c, samples) in channels.enumerated() {
            samples.withUnsafeBufferPointer { input.floatChannelData![c].update(from: $0.baseAddress!, count: samples.count) }
        }
        var result = channels.map { _ in [Float]() }
        var supplied = false
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if supplied {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return input
            }
            for c in result.indices {
                result[c].append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![c], count: Int(output.frameLength)))
            }
            if status != .haveData { break }
        }
        return result.map { samples in
            samples.count >= count ? Array(samples.prefix(count)) : samples + [Float](repeating: 0, count: count - samples.count)
        }
    }

    static func describe(_ units: MLComputeUnits) -> String {
        switch units {
        case .cpuAndNeuralEngine: "Neural Engine"
        case .cpuAndGPU: "GPU"
        case .cpuOnly: "CPU"
        default: "All Units"
        }
    }
}

extension Duration {
    var seconds: Double {
        let (whole, attoseconds) = components
        return Double(whole) + Double(attoseconds) / 1e18
    }
}
