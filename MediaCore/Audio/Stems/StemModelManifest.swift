import Foundation

/// Source-separation model description read from `<Model>.stems.json` beside `<Model>.mlpackage`/`.mlmodelc`;
/// `StemModelGeometry` validates it against the model's shapes (bins/Nyquist, frames, packed channels).
public struct StemModelManifest: Codable, Hashable, Sendable {
    public static let currentFormat = 1

    public var format: Int
    public var title: String
    public var version: String
    public var summary: String?
    public var license: String?
    /// Model sample rate; audio is resampled to it and back.
    public var sampleRate: Double
    /// Model channels: 2 (stereo) or 1 (mono).
    public var channels: Int
    public var chunk: Chunk
    public var input: Input
    public var stft: STFT?
    public var outputs: [Output]
    /// Residual stem name (e.g. `instrumental`); never modelled or stored, derived by playback.
    public var residual: String?
    /// Preferred compute units; viewer can override.
    public var computeUnits: StemComputeUnits?

    public struct Chunk: Codable, Hashable, Sendable {
        /// Samples per chunk at `sampleRate`.
        public var samples: Int
        /// Fraction of each chunk shared with its neighbours and crossfaded, 0 ..< 0.5.
        public var overlap: Double

        public init(samples: Int, overlap: Double) {
            self.samples = samples
            self.overlap = overlap
        }
    }

    public struct Input: Codable, Hashable, Sendable {
        public var name: String
        public var domain: Domain
        /// Real/imaginary channel packing; only for `complexSpectrogram`.
        public var packing: ComplexPacking?
        /// Order of the last two tensor axes (bins/frames).
        public var axes: SpectrogramAxes?

        public init(name: String, domain: Domain, packing: ComplexPacking? = nil, axes: SpectrogramAxes? = nil) {
            self.name = name
            self.domain = domain
            self.packing = packing
            self.axes = axes
        }
    }

    public enum Domain: String, Codable, Hashable, Sendable {
        /// `[1, channels, samples]`.
        case waveform
        /// `[1, channels × 2, bins, frames]` (see `ComplexPacking`).
        case complexSpectrogram
        /// `[1, channels, bins, frames]`; output phase comes from the mix.
        case magnitudeSpectrogram
    }

    public struct Output: Codable, Hashable, Sendable {
        public var name: String
        public var kind: OutputKind
        /// Stems in channel-axis order (stem-major).
        public var stems: [String]
        public var packing: ComplexPacking?
        public var axes: SpectrogramAxes?

        public init(
            name: String, kind: OutputKind, stems: [String], packing: ComplexPacking? = nil,
            axes: SpectrogramAxes? = nil
        ) {
            self.name = name
            self.kind = kind
            self.stems = stems
            self.packing = packing
            self.axes = axes
        }
    }

    public enum OutputKind: String, Codable, Hashable, Sendable {
        /// Complex ratio multiplied into the mix's spectrogram.
        case complexMask
        /// Real ratio multiplied into the mix's spectrogram (keeps the mix's phase).
        case magnitudeMask
        /// The stem's spectrogram.
        case complexSpectrogram
        /// The stem's magnitude, with the mix's phase.
        case magnitudeSpectrogram
        /// The stem's samples, `[1, stems × channels, samples]`.
        case waveform

        var isComplex: Bool { self == .complexMask || self == .complexSpectrogram }
    }

    public enum ComplexPacking: String, Codable, Hashable, Sendable {
        /// Channel index `channel × 2 + part` (part 0 real, 1 imaginary): L re, L im, R re, R im.
        case channelReIm
        /// Channel index `part × channels + channel`: L re, R re, L im, R im.
        case reImChannel
    }

    public enum SpectrogramAxes: String, Codable, Hashable, Sendable {
        /// `[…, bins, frames]` (as `torch.stft` returns).
        case binFrame
        /// `[…, frames, bins]`.
        case frameBin
    }

    public struct STFT: Codable, Hashable, Sendable {
        public var nFFT: Int
        public var hop: Int
        public var window: Window
        public var padding: Padding
        /// Zero samples before the chunk with `zeros` padding; frames continue past its end as needed.
        public var padLeft: Int?
        /// `torch.stft(normalized=True)`: forward scaled by 1/√nFFT.
        public var normalised: Bool?

        public init(nFFT: Int, hop: Int, window: Window, padding: Padding, padLeft: Int? = nil, normalised: Bool? = nil) {
            self.nFFT = nFFT
            self.hop = hop
            self.window = window
            self.padding = padding
            self.padLeft = padLeft
            self.normalised = normalised
        }
    }

    public enum Window: String, Codable, Hashable, Sendable {
        /// `torch.hann_window(N)`: 0.5 − 0.5 cos(2πn/N).
        case hannPeriodic
        /// `torch.hann_window(N, periodic=False)`: 0.5 − 0.5 cos(2πn/(N−1)).
        case hannSymmetric
        /// A Hann window of N + 2 points without its two zeros: 0.5 − 0.5 cos(2π(n+1)/(N+1)).
        case hannInterior
    }

    public enum Padding: String, Codable, Hashable, Sendable {
        /// `torch.stft(center=True)`: nFFT/2 reflected samples at each end; frames = samples/hop + 1.
        case centreReflect
        /// `padLeft` zeros before the chunk and zeros after it; frames come from the model.
        case zeros
    }

    public init(
        format: Int = StemModelManifest.currentFormat, title: String, version: String, summary: String? = nil,
        license: String? = nil, sampleRate: Double, channels: Int, chunk: Chunk, input: Input, stft: STFT?,
        outputs: [Output], residual: String?, computeUnits: StemComputeUnits?
    ) {
        self.format = format
        self.title = title
        self.version = version
        self.summary = summary
        self.license = license
        self.sampleRate = sampleRate
        self.channels = channels
        self.chunk = chunk
        self.input = input
        self.stft = stft
        self.outputs = outputs
        self.residual = residual
        self.computeUnits = computeUnits
    }

    /// All stems in order, residual last.
    public var stemNames: [String] { outputs.flatMap(\.stems) + (residual.map { [$0] } ?? []) }

    public static func manifestURL(forModel modelURL: URL) -> URL {
        modelURL.deletingPathExtension().appendingPathExtension("stems.json")
    }

    public static func load(from url: URL) throws -> StemModelManifest {
        let manifest = try JSONDecoder().decode(StemModelManifest.self, from: Data(contentsOf: url))
        try manifest.validate()
        return manifest
    }

    /// Checks manifest fields that do not need the model.
    public func validate() throws {
        func fail(_ reason: String) -> StemManifestError { .invalid(reason) }
        guard format <= Self.currentFormat else { throw StemManifestError.unsupportedFormat(format) }
        guard sampleRate >= 8_000, sampleRate <= 192_000 else { throw fail("sampleRate must be 8000–192000.") }
        guard channels == 1 || channels == 2 else { throw fail("channels must be 1 or 2.") }
        guard chunk.samples >= 1_024 else { throw fail("chunk.samples is too small.") }
        guard chunk.overlap >= 0, chunk.overlap < 0.5 else { throw fail("chunk.overlap must be at least 0 and under 0.5.") }
        guard !outputs.isEmpty else { throw fail("There are no outputs.") }
        let names = stemNames
        guard Set(names).count == names.count, !names.contains(where: \.isEmpty) else {
            throw fail("Stem names must be unique and not empty.")
        }
        let needsSTFT = input.domain != .waveform || outputs.contains { $0.kind != .waveform }
        if needsSTFT {
            guard let stft else { throw fail("Spectrogram inputs and outputs need stft.") }
            guard stft.nFFT >= 16, stft.nFFT.nonzeroBitCount == 1 else { throw fail("stft.nFFT must be a power of two.") }
            guard stft.hop > 0, stft.hop <= stft.nFFT else { throw fail("stft.hop must be 1 … nFFT.") }
            guard (stft.padLeft ?? 0) >= 0 else { throw fail("stft.padLeft must not be negative.") }
            if stft.padding == .centreReflect {
                guard chunk.samples > stft.nFFT / 2 else { throw fail("chunk.samples must exceed nFFT/2.") }
            }
        }
        if input.domain == .complexSpectrogram, input.packing == nil {
            throw fail("A complexSpectrogram input needs packing.")
        }
        for output in outputs where output.kind.isComplex && output.packing == nil {
            throw fail("Output \(output.name) needs packing.")
        }
    }
}

public enum StemComputeUnits: String, Codable, Hashable, Sendable, CaseIterable {
    case all
    case neuralEngine
    case gpu
    case cpu
}

public enum StemManifestError: LocalizedError, Equatable {
    case unsupportedFormat(Int)
    case invalid(String)
    case mismatch(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let format): "Manifest format \(format) needs a newer version of VidCore."
        case .invalid(let reason): "The manifest is invalid: \(reason)"
        case .mismatch(let reason): "The manifest does not match the model: \(reason)"
        }
    }
}

public struct StemModelGeometry: Hashable, Sendable {
    public let manifest: StemModelManifest
    /// Frequency bins per frame (nFFT/2, or nFFT/2 + 1 with Nyquist), or 0 without STFT.
    public let bins: Int
    /// STFT frames per chunk, or 0 without STFT.
    public let frames: Int
    public let inputShape: [Int]
    public let outputShapes: [String: [Int]]

    /// Validates model shapes (batch first) against the manifest.
    public init(manifest: StemModelManifest, inputShape: [Int], outputShapes: [String: [Int]]) throws {
        func fail(_ reason: String) -> StemManifestError { .mismatch(reason) }
        let channels = manifest.channels
        let samples = manifest.chunk.samples

        func spectrogramSize(_ shape: [Int], axes: StemModelManifest.SpectrogramAxes?) -> (bins: Int, frames: Int)? {
            guard shape.count == 4, shape[0] == 1 else { return nil }
            return axes == .frameBin ? (shape[3], shape[2]) : (shape[2], shape[3])
        }
        func packed(_ domainIsComplex: Bool) -> Int { domainIsComplex ? channels * 2 : channels }

        var bins = 0, frames = 0
        if let stft = manifest.stft {
            switch manifest.input.domain {
            case .waveform:
                // Frames come from the first spectrogram output.
                guard let first = manifest.outputs.first(where: { $0.kind != .waveform }),
                    let shape = outputShapes[first.name], let size = spectrogramSize(shape, axes: first.axes)
                else { throw fail("No spectrogram output gives the frame count.") }
                (bins, frames) = size
            case .complexSpectrogram, .magnitudeSpectrogram:
                guard let size = spectrogramSize(inputShape, axes: manifest.input.axes) else {
                    throw fail("Input \(manifest.input.name) must have 4 dimensions with batch 1.")
                }
                (bins, frames) = size
            }
            guard bins == stft.nFFT / 2 || bins == stft.nFFT / 2 + 1 else {
                throw fail("\(bins) frequency bins do not fit nFFT \(stft.nFFT).")
            }
            switch stft.padding {
            case .centreReflect:
                guard frames == samples / stft.hop + 1 else {
                    throw fail("centreReflect needs \(samples / stft.hop + 1) frames; the model has \(frames).")
                }
            case .zeros:
                guard (frames - 1) * stft.hop + stft.nFFT >= (stft.padLeft ?? 0) + samples else {
                    throw fail("\(frames) frames do not cover padLeft + \(samples) samples.")
                }
            }
        }

        switch manifest.input.domain {
        case .waveform:
            guard inputShape == [1, channels, samples] else {
                throw fail("Input \(manifest.input.name) should be [1, \(channels), \(samples)], not \(inputShape).")
            }
        case .complexSpectrogram, .magnitudeSpectrogram:
            let expected = packed(manifest.input.domain == .complexSpectrogram)
            guard inputShape[1] == expected else {
                throw fail("Input \(manifest.input.name) should have \(expected) channels, not \(inputShape[1]).")
            }
        }

        for output in manifest.outputs {
            guard let shape = outputShapes[output.name] else { throw fail("The model has no output \(output.name).") }
            switch output.kind {
            case .waveform:
                let expected = [1, output.stems.count * channels, samples]
                guard shape == expected else { throw fail("Output \(output.name) should be \(expected), not \(shape).") }
            default:
                guard let size = spectrogramSize(shape, axes: output.axes), size.bins == bins, size.frames == frames,
                    shape[1] == output.stems.count * packed(output.kind.isComplex)
                else {
                    throw fail("Output \(output.name) has shape \(shape), which does not fit \(output.stems.count) stems of \(bins) bins × \(frames) frames.")
                }
            }
        }

        self.manifest = manifest
        self.bins = bins
        self.frames = frames
        self.inputShape = inputShape
        self.outputShapes = outputShapes
    }
}
