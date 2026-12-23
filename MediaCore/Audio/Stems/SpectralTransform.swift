import Accelerate
import Foundation

/// One channel's spectrogram, bin-major: element `bin × frames + frame`, scaled as `torch.stft` returns it.
public struct Spectrogram: Sendable {
    public var real: [Float]
    public var imaginary: [Float]
    public let bins: Int
    public let frames: Int

    public init(bins: Int, frames: Int) {
        self.bins = bins
        self.frames = frames
        real = [Float](repeating: 0, count: bins * frames)
        imaginary = real
    }
}

/// Matches `torch.stft`/`torch.istft`. Not `Sendable`: reuses vDSP setups; each separator owns one.
public final class SpectralTransform {
    public let nFFT: Int
    public let hop: Int
    public let bins: Int
    public let frames: Int
    /// Samples transformed and returned by `inverse`.
    public let samples: Int
    private let padding: StemModelManifest.Padding
    private let padLeft: Int
    private let window: [Float]
    private let windowEven: [Float]
    private let windowOdd: [Float]
    private let forwardScale: Float
    private let inverseScale: Float
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup
    /// 1 / Σ window² at each output sample (0 where nothing covers it).
    private let envelope: [Float]

    public init(stft: StemModelManifest.STFT, samples: Int, bins: Int, frames: Int) {
        let n = stft.nFFT
        nFFT = n
        hop = stft.hop
        self.bins = bins
        self.frames = frames
        self.samples = samples
        padding = stft.padding
        padLeft = stft.padding == .centreReflect ? n / 2 : (stft.padLeft ?? 0)
        let window = Self.window(stft.window, count: n)
        self.window = window
        windowEven = stride(from: 0, to: n, by: 2).map { window[$0] }
        windowOdd = stride(from: 1, to: n, by: 2).map { window[$0] }
        // vDSP's real forward DFT returns twice the DFT; its inverse returns N times the signal.
        let normal = (stft.normalised ?? false) ? 1 / Float(n).squareRoot() : 1
        forwardScale = 0.5 * normal
        inverseScale = 1 / (Float(n) * normal)
        forwardSetup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(n), .FORWARD)!
        inverseSetup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(n), .INVERSE)!

        let total = (frames - 1) * stft.hop + n
        var sum = [Float](repeating: 0, count: total)
        let squared = window.map { $0 * $0 }
        sum.withUnsafeMutableBufferPointer { s in
            for frame in 0..<frames {
                let start = s.baseAddress! + frame * stft.hop
                vDSP_vadd(start, 1, squared, 1, start, 1, vDSP_Length(n))
            }
        }
        let lead = padLeft
        envelope = (0..<samples).map { i in
            let index = lead + i
            guard index < total, sum[index] > 1e-11 else { return 0 }
            return 1 / sum[index]
        }
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    public static func window(_ kind: StemModelManifest.Window, count n: Int) -> [Float] {
        (0..<n).map { i -> Float in
            let x = Double(i)
            let value = switch kind {
            case .hannPeriodic: 0.5 - 0.5 * cos(2 * .pi * x / Double(n))
            case .hannSymmetric: 0.5 - 0.5 * cos(2 * .pi * x / Double(n - 1))
            case .hannInterior: 0.5 - 0.5 * cos(2 * .pi * (x + 1) / Double(n + 1))
            }
            return Float(value)
        }
    }

    /// Chunk (`samples` long, zero-padded) with padding, long enough for every frame.
    private func padded(_ signal: [Float]) -> [Float] {
        let total = (frames - 1) * hop + nFFT
        var out = [Float](repeating: 0, count: max(total, padLeft + samples))
        let count = min(signal.count, samples)
        out.withUnsafeMutableBufferPointer { o in
            signal.withUnsafeBufferPointer { s in
                (o.baseAddress! + padLeft).update(from: s.baseAddress!, count: count)
            }
        }
        if padding == .centreReflect {
            // torch reflect padding: x[padLeft - i] = x[i] mirrored about the first and last samples.
            let last = padLeft + samples - 1
            for i in 1...padLeft {
                out[padLeft - i] = out[padLeft + min(i, samples - 1)]
                if last + i < out.count { out[last + i] = out[max(padLeft, last - i)] }
            }
        }
        return out
    }

    public func forward(_ signal: [Float]) -> Spectrogram {
        let half = nFFT / 2
        let input = padded(signal)
        var spectrogram = Spectrogram(bins: bins, frames: frames)
        var inReal = [Float](repeating: 0, count: half), inImag = inReal
        var outReal = inReal, outImag = inReal
        var scale = forwardScale
        let keepsNyquist = bins > half
        input.withUnsafeBufferPointer { x in
            spectrogram.real.withUnsafeMutableBufferPointer { re in
                spectrogram.imaginary.withUnsafeMutableBufferPointer { im in
                    for frame in 0..<frames {
                        let start = x.baseAddress! + frame * hop
                        vDSP_vmul(start, 2, windowEven, 1, &inReal, 1, vDSP_Length(half))
                        vDSP_vmul(start + 1, 2, windowOdd, 1, &inImag, 1, vDSP_Length(half))
                        vDSP_DFT_Execute(forwardSetup, inReal, inImag, &outReal, &outImag)
                        let nyquist = outImag[0]
                        outImag[0] = 0
                        // Scatter bins 0 ..< half into column `frame`.
                        vDSP_vsmul(outReal, 1, &scale, re.baseAddress! + frame, frames, vDSP_Length(half))
                        vDSP_vsmul(outImag, 1, &scale, im.baseAddress! + frame, frames, vDSP_Length(half))
                        if keepsNyquist {
                            re[half * frames + frame] = nyquist * scale
                            im[half * frames + frame] = 0
                        }
                    }
                }
            }
        }
        return spectrogram
    }

    /// Signal for a spectrogram (`samples` long), overlap-added and normalised by Σ window².
    public func inverse(_ spectrogram: Spectrogram) -> [Float] {
        let half = nFFT / 2
        let total = (frames - 1) * hop + nFFT
        var y = [Float](repeating: 0, count: total)
        var inReal = [Float](repeating: 0, count: half), inImag = inReal
        var outReal = inReal, outImag = inReal
        let keepsNyquist = bins > half
        var scale = inverseScale
        var one: Float = 1
        var frameOut = [Float](repeating: 0, count: nFFT)
        spectrogram.real.withUnsafeBufferPointer { re in
            spectrogram.imaginary.withUnsafeBufferPointer { im in
                for frame in 0..<frames {
                    vDSP_vsmul(re.baseAddress! + frame, frames, &one, &inReal, 1, vDSP_Length(half))
                    vDSP_vsmul(im.baseAddress! + frame, frames, &one, &inImag, 1, vDSP_Length(half))
                    // Packed: the imaginary part of bin 0 carries the (real) Nyquist bin.
                    inImag[0] = keepsNyquist ? re[half * frames + frame] : 0
                    vDSP_DFT_Execute(inverseSetup, inReal, inImag, &outReal, &outImag)
                    frameOut.withUnsafeMutableBufferPointer { f in
                        vDSP_vmul(outReal, 1, windowEven, 1, f.baseAddress!, 2, vDSP_Length(half))
                        vDSP_vmul(outImag, 1, windowOdd, 1, f.baseAddress! + 1, 2, vDSP_Length(half))
                    }
                    y.withUnsafeMutableBufferPointer { out in
                        let start = out.baseAddress! + frame * hop
                        vDSP_vsma(frameOut, 1, &scale, start, 1, start, 1, vDSP_Length(nFFT))
                    }
                }
            }
        }
        var result = [Float](repeating: 0, count: samples)
        y.withUnsafeBufferPointer { src in
            vDSP_vmul(src.baseAddress! + padLeft, 1, envelope, 1, &result, 1, vDSP_Length(samples))
        }
        return result
    }
}
