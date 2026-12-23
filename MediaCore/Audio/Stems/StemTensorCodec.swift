import Accelerate
import Foundation

/// Converts audio chunks to/from model tensors (`Float`, contiguous, batch axis omitted).
/// Not `Sendable`: owns a `SpectralTransform`; each separator has its own.
public final class StemTensorCodec {
    public let geometry: StemModelGeometry
    private let transform: SpectralTransform?

    public init(geometry: StemModelGeometry) {
        self.geometry = geometry
        let manifest = geometry.manifest
        transform = manifest.stft.map {
            SpectralTransform(stft: $0, samples: manifest.chunk.samples, bins: geometry.bins, frames: geometry.frames)
        }
    }

    /// Mix as the model sees it, kept for decoding.
    public struct Encoded {
        public let input: [Float]
        let mix: [[Float]]
        let spectrograms: [Spectrogram]
    }

    /// `manifest.channels` arrays of `chunk.samples` samples; shorter input is zero-padded.
    public func encode(_ channels: [[Float]]) -> Encoded {
        let manifest = geometry.manifest
        let samples = manifest.chunk.samples
        let mix = channels.map { channel -> [Float] in
            channel.count >= samples ? Array(channel.prefix(samples)) : channel + [Float](repeating: 0, count: samples - channel.count)
        }
        let spectrograms = transform.map { t in mix.map { t.forward($0) } } ?? []
        let input: [Float]
        switch manifest.input.domain {
        case .waveform:
            input = mix.flatMap { $0 }
        case .complexSpectrogram:
            input = pack(spectrograms, packing: manifest.input.packing ?? .channelReIm, axes: manifest.input.axes)
        case .magnitudeSpectrogram:
            input = packMagnitudes(spectrograms, axes: manifest.input.axes)
        }
        return Encoded(input: input, mix: mix, spectrograms: spectrograms)
    }

    /// Stem name → per-channel `chunk.samples` arrays; residual excluded.
    public func decode(_ outputs: [String: [Float]], encoded: Encoded) throws -> [String: [[Float]]] {
        let manifest = geometry.manifest
        let channels = manifest.channels
        let samples = manifest.chunk.samples
        var stems: [String: [[Float]]] = [:]
        for output in manifest.outputs {
            guard let tensor = outputs[output.name] else {
                throw StemManifestError.mismatch("The model returned no \(output.name).")
            }
            for (s, stem) in output.stems.enumerated() {
                switch output.kind {
                case .waveform:
                    stems[stem] = (0..<channels).map { c in
                        let start = (s * channels + c) * samples
                        return Array(tensor[start..<(start + samples)])
                    }
                default:
                    guard let transform else { throw StemManifestError.invalid("Spectrogram outputs need stft.") }
                    stems[stem] = (0..<channels).map { c in
                        transform.inverse(spectrogram(from: tensor, output: output, stem: s, channel: c,
                                                      mix: encoded.spectrograms[c]))
                    }
                }
            }
        }
        return stems
    }

    // MARK: Packing

    private var planeSize: Int { geometry.bins * geometry.frames }

    private func storePlane(_ plane: [Float], into tensor: inout [Float], at index: Int, axes: StemModelManifest.SpectrogramAxes?) {
        let size = planeSize
        tensor.withUnsafeMutableBufferPointer { out in
            let dst = out.baseAddress! + index * size
            if axes == .frameBin {
                vDSP_mtrans(plane, 1, dst, 1, vDSP_Length(geometry.frames), vDSP_Length(geometry.bins))
            } else {
                plane.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: size) }
            }
        }
    }

    private func loadPlane(_ tensor: [Float], at index: Int, axes: StemModelManifest.SpectrogramAxes?) -> [Float] {
        let size = planeSize
        return tensor.withUnsafeBufferPointer { src in
            let start = src.baseAddress! + index * size
            if axes == .frameBin {
                var plane = [Float](repeating: 0, count: size)
                vDSP_mtrans(start, 1, &plane, 1, vDSP_Length(geometry.bins), vDSP_Length(geometry.frames))
                return plane
            }
            return Array(UnsafeBufferPointer(start: start, count: size))
        }
    }

    private func complexIndex(channel: Int, part: Int, packing: StemModelManifest.ComplexPacking) -> Int {
        switch packing {
        case .channelReIm: channel * 2 + part
        case .reImChannel: part * geometry.manifest.channels + channel
        }
    }

    private func pack(_ spectrograms: [Spectrogram], packing: StemModelManifest.ComplexPacking, axes: StemModelManifest.SpectrogramAxes?) -> [Float] {
        var tensor = [Float](repeating: 0, count: spectrograms.count * 2 * planeSize)
        for (c, spectrogram) in spectrograms.enumerated() {
            storePlane(spectrogram.real, into: &tensor, at: complexIndex(channel: c, part: 0, packing: packing), axes: axes)
            storePlane(spectrogram.imaginary, into: &tensor, at: complexIndex(channel: c, part: 1, packing: packing), axes: axes)
        }
        return tensor
    }

    private func packMagnitudes(_ spectrograms: [Spectrogram], axes: StemModelManifest.SpectrogramAxes?) -> [Float] {
        var tensor = [Float](repeating: 0, count: spectrograms.count * planeSize)
        for (c, spectrogram) in spectrograms.enumerated() {
            storePlane(Self.magnitude(spectrogram), into: &tensor, at: c, axes: axes)
        }
        return tensor
    }

    static func magnitude(_ spectrogram: Spectrogram) -> [Float] {
        var magnitude = [Float](repeating: 0, count: spectrogram.real.count)
        spectrogram.real.withUnsafeBufferPointer { re in
            spectrogram.imaginary.withUnsafeBufferPointer { im in
                var split = DSPSplitComplex(realp: UnsafeMutablePointer(mutating: re.baseAddress!),
                                            imagp: UnsafeMutablePointer(mutating: im.baseAddress!))
                vDSP_zvabs(&split, 1, &magnitude, 1, vDSP_Length(magnitude.count))
            }
        }
        return magnitude
    }

    private func spectrogram(
        from tensor: [Float], output: StemModelManifest.Output, stem: Int, channel: Int, mix: Spectrogram
    ) -> Spectrogram {
        let channels = geometry.manifest.channels
        var result = Spectrogram(bins: geometry.bins, frames: geometry.frames)
        let count = vDSP_Length(planeSize)
        switch output.kind {
        case .complexMask, .complexSpectrogram:
            let packing = output.packing ?? .channelReIm
            let base = stem * channels * 2
            let a = loadPlane(tensor, at: base + complexIndex(channel: channel, part: 0, packing: packing), axes: output.axes)
            let b = loadPlane(tensor, at: base + complexIndex(channel: channel, part: 1, packing: packing), axes: output.axes)
            if output.kind == .complexSpectrogram {
                result.real = a
                result.imaginary = b
            } else {
                // (re + i·im)(a + i·b) = (re·a − im·b) + i(re·b + im·a)
                var p = [Float](repeating: 0, count: planeSize), q = p
                vDSP_vmul(mix.real, 1, a, 1, &p, 1, count)
                vDSP_vmul(mix.imaginary, 1, b, 1, &q, 1, count)
                vDSP_vsub(q, 1, p, 1, &result.real, 1, count)
                vDSP_vmul(mix.real, 1, b, 1, &p, 1, count)
                vDSP_vmul(mix.imaginary, 1, a, 1, &q, 1, count)
                vDSP_vadd(p, 1, q, 1, &result.imaginary, 1, count)
            }
        case .magnitudeMask:
            let m = loadPlane(tensor, at: stem * channels + channel, axes: output.axes)
            vDSP_vmul(mix.real, 1, m, 1, &result.real, 1, count)
            vDSP_vmul(mix.imaginary, 1, m, 1, &result.imaginary, 1, count)
        case .magnitudeSpectrogram:
            // The stem's magnitude with the mix's phase: scale the mix by |stem| / |mix|.
            let target = loadPlane(tensor, at: stem * channels + channel, axes: output.axes)
            let magnitude = Self.magnitude(mix)
            var floored = [Float](repeating: 0, count: planeSize), ratio = floored
            var floor: Float = 1e-8
            vDSP_vsadd(magnitude, 1, &floor, &floored, 1, count)
            vDSP_vdiv(floored, 1, target, 1, &ratio, 1, count)
            vDSP_vmul(mix.real, 1, ratio, 1, &result.real, 1, count)
            vDSP_vmul(mix.imaginary, 1, ratio, 1, &result.imaginary, 1, count)
        case .waveform:
            break
        }
        return result
    }
}
