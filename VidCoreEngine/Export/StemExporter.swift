@preconcurrency import AVFoundation
import Foundation
import MediaCore

/// Writes a song's vocals, or everything but its vocals, to an audio file with a separation model.
public struct StemExporter: Sendable {
    public enum Part: String, CaseIterable, Sendable {
        case instrumental
        case vocals

        public var title: String {
            switch self {
            case .instrumental: "Instrumental"
            case .vocals: "Vocals"
            }
        }
    }

    public enum Failure: LocalizedError {
        case noVocals
        case noAudio
        case formatChanged

        public var errorDescription: String? {
            switch self {
            case .noVocals: "This separation model doesn’t separate vocals."
            case .noAudio: "There is no audio to separate."
            case .formatChanged: "The audio format changes part-way through this file."
            }
        }
    }

    public struct Source: Hashable, Sendable {
        public let url: URL
        public let streamIndex: Int
        public let channels: Int
        /// Seconds, for progress.
        public let duration: Double

        public init(url: URL, streamIndex: Int, channels: Int, duration: Double) {
            self.url = url
            self.streamIndex = streamIndex
            self.channels = channels
            self.duration = duration
        }

        /// Apple Lossless takes only a few surround layouts, so surround is written as WAV.
        public var fileExtension: String { channels > 2 ? "wav" : "m4a" }
    }

    let source: Source
    let part: Part
    let model: StemModelInfo
    let preference: StemComputePreference

    public init(source: Source, part: Part, model: StemModelInfo, preference: StemComputePreference = .automatic) {
        self.source = source
        self.part = part
        self.model = model
        self.preference = preference
    }

    /// The model's separated vocals. The instrumental is the mix less these, whatever other stems it has.
    public static func vocalStem(of model: StemModelInfo) -> String? {
        model.manifest?.outputs.flatMap(\.stems).first { ["vocals", "vocal"].contains($0.lowercased()) }
    }

    /// Writes the whole stream to `output` in 24-bit, replacing any file there only once finished.
    /// `progress` gets fraction written after load and each chunk; false if tags/artwork failed, audio kept either way.
    @discardableResult
    public func run(
        to output: URL, copyingTags: Bool = false, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Bool {
        guard let vocals = Self.vocalStem(of: model) else { throw Failure.noVocals }
        guard !MediaExporter.isSameFile(source.url, output) else { throw ExportError.outputIsSource }
        let staging = try MediaExporter.makeStagingDirectory(for: output)
        defer { try? FileManager.default.removeItem(at: staging) }
        var staged = staging.appendingPathComponent("\(UUID().uuidString).\(output.pathExtension)")
        try await write(to: staged, vocals: vocals, progress: progress)
        var copied = true
        if copyingTags {
            do {
                let metadata = try await Self.metadata(of: source.url, part: part)
                if !metadata.isEmpty {
                    if output.pathExtension.lowercased() == "m4a" {
                        let tagged = staging.appendingPathComponent("\(UUID().uuidString).m4a")
                        try await Self.write(metadata, copying: staged, to: tagged)
                        staged = tagged
                    } else {
                        copied = false
                    }
                }
            } catch {
                copied = false
            }
        }
        try Task.checkCancellation()
        try MediaExporter.commit(staged, to: output)
        return copied
    }

    /// The file is complete once this returns and `file` is released.
    private func write(to url: URL, vocals: String, progress: @Sendable (Double) -> Void) async throws {
        let separator = try StemSeparator(
            model: model, url: source.url, audioStreamIndex: source.streamIndex, preference: preference)
        var file: AVAudioFile?
        _ = try await separator.separateFile(from: 0, to: nil) { format, _, firstSample, mix, stems in
            guard let frames = mix.first?.count, frames > 0 else { return }
            let target = try file ?? Self.makeFile(url, format: format)
            file = target
            guard target.processingFormat.sampleRate == format.sampleRate,
                Int(target.processingFormat.channelCount) == mix.count else { throw Failure.formatChanged }
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: target.processingFormat, frameCapacity: AVAudioFrameCount(frames)),
                let data = buffer.floatChannelData else { throw CocoaError(.fileWriteUnknown) }
            buffer.frameLength = AVAudioFrameCount(frames)
            for channel in mix.indices {
                let samples = Self.samples(part, mix: mix[channel], vocals: stems[vocals]?[channel])
                samples.withUnsafeBufferPointer { data[channel].update(from: $0.baseAddress!, count: frames) }
            }
            try target.write(from: buffer)
            if source.duration > 0 {
                progress(min(1, Double(firstSample + frames) / format.sampleRate / source.duration))
            }
        }
        guard file != nil else { throw Failure.noAudio }
    }

    /// Channels the model doesn't cover (surrounds, LFE) have no vocals, so they are all instrumental.
    static func samples(_ part: Part, mix: [Float], vocals: [Float]?) -> [Float] {
        switch part {
        case .vocals: vocals ?? [Float](repeating: 0, count: mix.count)
        case .instrumental: vocals.map { zip(mix, $0).map { $0 - $1 } } ?? mix
        }
    }

    private static func makeFile(_ url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        var settings = format.settings
        if url.pathExtension.lowercased() == "wav" {
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = 24
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = false
            settings[AVLinearPCMIsNonInterleaved] = false
        } else {
            settings = [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitDepthHintKey: 24,
            ]
        }
        return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }
}

extension MediaPlayer {
    /// What exporting stems would read: the selected track, when it is part of a local file.
    public var stemExportSource: StemExporter.Source? {
        guard let decoder, audioTracks.indices.contains(selectedAudioTrackIndex),
            externalAudioTrack(at: selectedAudioTrackIndex) == nil else { return nil }
        let track = audioTracks[selectedAudioTrackIndex]
        let url = track.sourceURL ?? decoder.url
        guard url.isFileURL, duration.isFinite, duration > 0 else { return nil }
        return StemExporter.Source(url: url, streamIndex: track.streamIndex, channels: track.channels, duration: duration)
    }
}
