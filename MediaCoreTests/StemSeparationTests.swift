import MediaCore
import XCTest

final class StemSeparationTests: XCTestCase {
    func testKaraokeReturnStartsImmediatelyAtCurrentGain() {
        for start: Float in [0, 0.064, 0.512, 1] {
            let fade = StemFade(target: 1, from: start, delay: 0)
            XCTAssertEqual(fade.gain(at: 0), start)
            XCTAssertEqual(fade.end, StemFade.duration)
            let midpoint = (1 + cbrtf(start)) / 2
            XCTAssertEqual(fade.gain(at: fade.end / 2), midpoint * midpoint * midpoint, accuracy: 1e-6)
            XCTAssertEqual(fade.gain(at: fade.end), 1)
        }
    }

    func testKaraokeFadePreservesAccompaniment() {
        let fade = StemFade(target: 0.064)
        let times = [0, StemFade.delay, StemFade.delay + StemFade.duration / 2, StemFade.delay + StemFade.duration]
        let gains: [Float] = [1, 1, 0.343, 0.064]
        assertClose(times.map { fade.gain(at: $0) }, gains, tolerance: 1e-6)

        // Original samples contain 0.6 vocals and 0.4 accompaniment, with backing set to half.
        for vocalsAreResidual in [false, true] {
            var mix = [Float](repeating: 1, count: times.count)
            let output = [Float](repeating: vocalsAreResidual ? 0.4 : 0.6, count: times.count)
            output.withUnsafeBufferPointer { samples in
                StemMix.applyFade(to: &mix, count: times.count, residualGain: vocalsAreResidual ? 0.064 : 0.5,
                                  stems: [(vocalsAreResidual ? 0.436 : -0.436, samples.baseAddress!)],
                                  index: vocalsAreResidual ? nil : 0, wet: { _ in 1 },
                                  gain: { fade.gain(at: times[$0]) })
            }
            assertClose(mix, gains.map { 0.2 + 0.6 * $0 }, tolerance: 1e-6)
        }
    }

    private func signal(_ count: Int, seed: UInt64 = 7) -> [Float] {
        var state = seed
        return (0..<count).map { i in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let noise = Float(Int64(bitPattern: state >> 11) % 1000) / 4000
            return 0.5 * sinf(Float(i) * 0.031) + noise
        }
    }

    private func assertClose(_ a: [Float], _ b: [Float], tolerance: Float, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, file: file, line: line)
        let worst = zip(a, b).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(worst, tolerance, file: file, line: line)
    }

    /// SC-Former framing (kept by VocalSplit): zero-pad 3072 left, Nyquist dropped; 8 s = 348 frames.
    private let scformer = StemModelManifest.STFT(nFFT: 4096, hop: 1024, window: .hannInterior, padding: .zeros, padLeft: 3072)

    func testRoundTripZeroPaddingWithoutNyquist() {
        let samples = 352_800
        let transform = SpectralTransform(stft: scformer, samples: samples, bins: 2048, frames: 348)
        let x = signal(samples)
        // Dropping Nyquist changes the signal slightly; a band-limited signal survives almost exactly.
        assertClose(transform.inverse(transform.forward(x)), x, tolerance: 2e-2)
    }

    func testRoundTripCentreReflectWithNyquist() {
        let stft = StemModelManifest.STFT(nFFT: 2048, hop: 512, window: .hannPeriodic, padding: .centreReflect)
        let samples = 44_100
        let transform = SpectralTransform(stft: stft, samples: samples, bins: 1025, frames: samples / 512 + 1)
        let x = signal(samples)
        assertClose(transform.inverse(transform.forward(x)), x, tolerance: 1e-4)
    }

    func testForwardMatchesDFT() {
        // One frame, rectangular-ish check: bin k of a cosine at bin 8 is N/2 · window-weighted peak.
        let stft = StemModelManifest.STFT(nFFT: 64, hop: 64, window: .hannPeriodic, padding: .zeros, padLeft: 0)
        let transform = SpectralTransform(stft: stft, samples: 64, bins: 33, frames: 1)
        let x = (0..<64).map { Float(cos(2 * Double.pi * 8 * Double($0) / 64)) }
        let spectrum = transform.forward(x)
        let window = SpectralTransform.window(.hannPeriodic, count: 64)
        for k in [0, 7, 8, 9, 32] {
            var re = 0.0, im = 0.0
            for n in 0..<64 {
                let v = Double(x[n] * window[n])
                re += v * cos(2 * .pi * Double(k * n) / 64)
                im -= v * sin(2 * .pi * Double(k * n) / 64)
            }
            XCTAssertEqual(Double(spectrum.real[k]), re, accuracy: 1e-3, "bin \(k)")
            XCTAssertEqual(Double(spectrum.imaginary[k]), im, accuracy: 1e-3, "bin \(k)")
        }
    }

    func testGeometryAcceptsSCFormerAndRejectsWrongBins() throws {
        let manifest = scformerManifest()
        let geometry = try StemModelGeometry(
            manifest: manifest, inputShape: [1, 4, 2048, 348], outputShapes: ["mask": [1, 4, 2048, 348]])
        XCTAssertEqual(geometry.bins, 2048)
        XCTAssertEqual(geometry.frames, 348)
        XCTAssertThrowsError(try StemModelGeometry(
            manifest: manifest, inputShape: [1, 4, 2000, 348], outputShapes: ["mask": [1, 4, 2000, 348]]))
        XCTAssertThrowsError(try StemModelGeometry(
            manifest: manifest, inputShape: [1, 4, 2048, 300], outputShapes: ["mask": [1, 4, 2048, 300]]))
    }

    /// VocalSplit's 4 s chunk: 176 frames cover the left padding and 176 400 samples.
    func testFourSecondFraming() throws {
        var manifest = scformerManifest()
        manifest.chunk = .init(samples: 176_400, overlap: 0.18)
        let shape = [1, 4, 2048, 176]
        let geometry = try StemModelGeometry(manifest: manifest, inputShape: shape, outputShapes: ["mask": shape])
        XCTAssertEqual(geometry.frames, 176)
        let short = [1, 4, 2048, 172]
        XCTAssertThrowsError(try StemModelGeometry(manifest: manifest, inputShape: short, outputShapes: ["mask": short]))

        // An identity mask returns the whole chunk, up to its last sample.
        let codec = StemTensorCodec(geometry: geometry)
        let left = signal(176_400, seed: 1), right = signal(176_400, seed: 2)
        let encoded = codec.encode([left, right])
        XCTAssertEqual(encoded.input.count, 4 * 2048 * 176)
        var mask = [Float](repeating: 0, count: 4 * 2048 * 176)
        for c in 0..<2 { for i in 0..<(2048 * 176) { mask[(c * 2) * 2048 * 176 + i] = 1 } }
        let stems = try codec.decode(["mask": mask], encoded: encoded)
        assertClose(stems["vocals"]![0], left, tolerance: 2e-2)
        assertClose(stems["vocals"]![1], right, tolerance: 2e-2)
    }

    func testManifestDecodesAndValidates() throws {
        let json = """
        {"format":1,"title":"SC-Former Small","version":"1.0","sampleRate":44100,"channels":2,
         "chunk":{"samples":352800,"overlap":0.25},
         "input":{"name":"spec","domain":"complexSpectrogram","packing":"channelReIm"},
         "stft":{"nFFT":4096,"hop":1024,"window":"hannInterior","padding":"zeros","padLeft":3072},
         "outputs":[{"name":"mask","kind":"complexMask","stems":["vocals"],"packing":"channelReIm"}],
         "residual":"instrumental","computeUnits":"neuralEngine"}
        """
        let manifest = try JSONDecoder().decode(StemModelManifest.self, from: Data(json.utf8))
        XCTAssertNoThrow(try manifest.validate())
        XCTAssertEqual(manifest.stemNames, ["vocals", "instrumental"])

        var bad = manifest
        bad.outputs[0].packing = nil
        XCTAssertThrowsError(try bad.validate())
        bad = manifest
        bad.format = 2
        XCTAssertThrowsError(try bad.validate())
    }

    func testCodecIdentityMask() throws {
        let geometry = try StemModelGeometry(
            manifest: scformerManifest(), inputShape: [1, 4, 2048, 348], outputShapes: ["mask": [1, 4, 2048, 348]])
        let codec = StemTensorCodec(geometry: geometry)
        let left = signal(352_800, seed: 1), right = signal(352_800, seed: 2)
        let encoded = codec.encode([left, right])
        XCTAssertEqual(encoded.input.count, 4 * 2048 * 348)
        var mask = [Float](repeating: 0, count: 4 * 2048 * 348)
        for c in 0..<2 { for i in 0..<(2048 * 348) { mask[(c * 2) * 2048 * 348 + i] = 1 } }
        let stems = try codec.decode(["mask": mask], encoded: encoded)
        assertClose(stems["vocals"]![0], left, tolerance: 2e-2)
        assertClose(stems["vocals"]![1], right, tolerance: 2e-2)
    }

    func testChunkPlanSeparatesAWholeFileFromThePlayhead() {
        // Ten-second chunks every 7.5 s: eight of them start within a minute.
        let grid = StemChunkGrid(samples: 441_000, sampleRate: 44_100, overlap: 0.25)
        var done: Set<Int> = []
        var order: [Int] = []
        while let next = grid.plan(
            playhead: 31, duration: 60, behind: 20, ahead: 60, wholeFile: true, isDone: { done.contains($0) }
        ).next {
            done.insert(next)
            order.append(next)
        }
        XCTAssertEqual(order, [3, 4, 5, 6, 7, 0, 1, 2])
        XCTAssertEqual(grid.storageBytes(duration: 60, sampleRate: 44_100, channels: 2, stems: 1), 8 * 441_000 * 4)
    }

    func testChunkPlanKeepsAWindowOfALongFile() {
        let grid = StemChunkGrid(samples: 441_000, sampleRate: 44_100, overlap: 0.25)
        let plan = grid.plan(
            playhead: 300, duration: 3_600, behind: 20, ahead: 60, wholeFile: false, isDone: { _ in false })
        XCTAssertEqual(plan.keep, 37...48)
        XCTAssertEqual(plan.next, 39)
    }

    func testChunkGridCoverageAndWeights() {
        let grid = StemChunkGrid(samples: 352_800, sampleRate: 44_100, overlap: 0.25)
        XCTAssertEqual(grid.duration, 8, accuracy: 1e-9)
        XCTAssertEqual(grid.stride, 6, accuracy: 1e-9)
        XCTAssertEqual(grid.chunks(covering: 0, 1), 0...0)
        XCTAssertEqual(grid.chunks(covering: 6.5, 7), 0...1)
        XCTAssertEqual(grid.chunks(covering: 8.5, 9), 1...1)
        XCTAssertEqual(grid.chunk(at: 13), 2)
        XCTAssertEqual(grid.weight(at: 4), 1)
        XCTAssertGreaterThan(grid.weight(at: 0), 0)
        let t = 7.0
        XCTAssertEqual(grid.weight(at: t) + grid.weight(at: t - 6), 1, accuracy: 1e-5)
    }

    /// Exporting separates chunks in order and writes each span before the next chunk exists.
    func testFinishedSpansNeverNeedTheNextChunk() {
        for (samples, overlap) in [(88_200, 0.1), (352_800, 0.25), (485_100, 0.13), (131_072, 0.0), (261_120, 0.33)] {
            for rate in [44_100.0, 48_000, 96_000, 22_050] {
                let grid = StemChunkGrid(samples: samples, sampleRate: 44_100, overlap: overlap)
                var from = 0
                for chunk in 0..<500 {
                    // As `StemSeparator.separateFile` does, with the previous chunk still held.
                    let until = Int((grid.start(of: chunk + 1) * rate).rounded())
                    guard let needed = grid.chunks(coveringSamples: from, count: until - from, rate: rate) else {
                        return XCTFail("No chunks")
                    }
                    XCTAssertLessThanOrEqual(needed.upperBound, chunk)
                    XCTAssertGreaterThanOrEqual(needed.lowerBound, chunk - 1)
                    from = until
                }
            }
        }
    }

    func testMixMutesVocalsWithResidual() {
        var mix: [Float] = [1, 1, 1, 1]
        let vocals: [Float] = [0.25, 0.25, 0.25, 0.25]
        vocals.withUnsafeBufferPointer { v in
            mix.withUnsafeMutableBufferPointer { m in
                StemMix.apply(to: m.baseAddress!, count: 4, residualGain: 1,
                              stems: [(delta: -1, samples: v.baseAddress!)], wet: { $0 < 2 ? 0 : 1 })
            }
        }
        XCTAssertEqual(mix, [1, 1, 0.75, 0.75])
    }

    private func scformerManifest() -> StemModelManifest {
        StemModelManifest(
            title: "SC-Former Small", version: "1.0", sampleRate: 44_100, channels: 2,
            chunk: .init(samples: 352_800, overlap: 0.25),
            input: .init(name: "spec", domain: .complexSpectrogram, packing: .channelReIm),
            stft: scformer,
            outputs: [.init(name: "mask", kind: .complexMask, stems: ["vocals"], packing: .channelReIm)],
            residual: "instrumental", computeUnits: .neuralEngine)
    }
}
