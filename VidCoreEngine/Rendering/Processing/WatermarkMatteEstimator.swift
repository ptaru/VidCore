// Estimates a static translucent watermark's alpha matte, colour and compositing gamma from
// sampled frames in a user-selected ROI: temporal median spatial gradients (rejecting moving
// content) -> 2D FFT Poisson shape M in [0, 1] -> joint (gamma, alphaMax, C) blend fit.

import Accelerate
import CoreVideo
import Foundation
import simd

/// Solved translucent watermark matte ready for the Metal `removeWatermark` kernel.
public struct WatermarkMatte: Sendable, Equatable {
    public let id: UUID
    /// Normalized [0, 1] ROI in top-left-origin video coordinates.
    public let normalizedROI: CGRect
    /// Pixel origin of the ROI in the source-resolution picture.
    public let origin: SIMD2<UInt32>
    /// Pixel dimensions of the ROI (matches `alpha.count == size.x * size.y`).
    public let size: SIMD2<UInt32>
    /// Per-pixel effective opacity `alpha(x, y)` in [0, 1).
    public let alpha: [Float]
    /// Per-pixel outline ribbon weight in [0, 1] for 1–2 px codec ringing cleanup.
    public let edgeRibbon: [Float]
    /// Watermark colour in the working space.
    public let color: SIMD3<Float>
    /// Working-space gamma (2.2 for linear-light compositing, 1.0 for signal space).
    public let gamma: Float
    /// User correction on the fitted opacity (1 = as estimated), for over- or under-fits.
    public var strength: Float = 1
    public static let strengthRange: ClosedRange<Float> = 0.5...1.5

    public init(
        id: UUID = UUID(),
        normalizedROI: CGRect,
        origin: SIMD2<UInt32>,
        size: SIMD2<UInt32>,
        alpha: [Float],
        edgeRibbon: [Float] = [],
        color: SIMD3<Float>,
        gamma: Float
    ) {
        self.id = id
        self.normalizedROI = normalizedROI
        self.origin = origin
        self.size = size
        self.alpha = alpha
        self.edgeRibbon = edgeRibbon.count == alpha.count
            ? edgeRibbon
            : [Float](repeating: 0, count: alpha.count)
        self.color = color
        self.gamma = gamma
    }
}

public enum WatermarkMatteEstimator {
    /// Samples `sampleCount` frames across `url` and estimates a translucent watermark inside
    /// `normalizedROI` (top-left origin, [0, 1] in both axes).
    @concurrent
    public static func estimate(
        url: URL,
        normalizedROI: CGRect,
        sampleCount: Int = 30,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> WatermarkMatte? {
        let clampedROI = normalizedROI.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard clampedROI.width >= 0.01, clampedROI.height >= 0.01 else { return nil }

        let decoder = try MediaDecoder(url: url, hardware: .preferences(forExport: true))
        // Closed on every exit, cancellation included.
        defer { decoder.close() }
        let info = decoder.videoInfo
        let duration = info.duration
        let videoWidth = info.width
        let videoHeight = info.height
        guard videoWidth > 0, videoHeight > 0 else { return nil }

        _ = await decoder.demuxerActor.selectAudioStream(-1)
        _ = await decoder.demuxerActor.selectSubtitleStreams(primary: -1, secondary: -1)

        let roiX = max(0, min(videoWidth - 2, Int((clampedROI.minX * Double(videoWidth)).rounded())))
        let roiY = max(0, min(videoHeight - 2, Int((clampedROI.minY * Double(videoHeight)).rounded())))
        let roiW = max(2, min(videoWidth - roiX, Int((clampedROI.width * Double(videoWidth)).rounded())))
        let roiH = max(2, min(videoHeight - roiY, Int((clampedROI.height * Double(videoHeight)).rounded())))

        let isFullRange = info.colorRange == 2
        let count = max(8, sampleCount)
        let startT = duration > 2 ? duration * 0.05 : 0
        let endT = duration > 2 ? duration * 0.90 : max(0, duration)
        let step = count > 1 ? (endT - startT) / Double(count - 1) : 0

        let matrix = YCbCrMatrix(colorSpace: info.colorSpace, height: videoHeight)
        var rgbFrames: [[Float]] = []
        rgbFrames.reserveCapacity(count)

        for i in 0..<count {
            try Task.checkCancellation()
            let t = startT + Double(i) * step
            do {
                // Keyframe-only sampling: seek to nearest keyframe and decode just the first
                // picture instead of decoding every frame up to exact `t`.
                try await decoder.demuxerActor.seek(to: t)
                await decoder.videoDecoderActor?.flushCodecBuffers()
                var sampled: VideoFrame?
                for _ in 0..<12 {
                    let packets = try await decoder.demuxNextPackets(maxCount: 4)
                    if packets.isEmpty { break }
                    for packet in packets where packet.isVideo {
                        for case .video(let frame) in await decoder.decodePacket(packet) {
                            sampled = frame
                            break
                        }
                        if sampled != nil { break }
                    }
                    if sampled != nil { break }
                }
                if let frame = sampled,
                   let rgb = extractRGBCrop(
                    from: frame.pixelBuffer,
                    roiX: roiX, roiY: roiY, roiW: roiW, roiH: roiH,
                    isFullRange: isFullRange,
                    matrix: matrix
                   ) {
                    rgbFrames.append(rgb)
                }
            } catch {
                // Skip individual timestamps that fail to seek (e.g. near EOF) rather than aborting.
            }
            onProgress?(Double(i + 1) / Double(count) * 0.85)
        }

        decoder.close()
        try Task.checkCancellation()
        guard rgbFrames.count >= 6 else { return nil }

        onProgress?(0.90)
        return estimate(
            fromRGBFrames: rgbFrames,
            width: roiW,
            height: roiH,
            normalizedROI: clampedROI,
            origin: SIMD2(UInt32(roiX), UInt32(roiY))
        )
    }

    /// Pure-math estimator from interleaved RGB float frames (`[r, g, b, ...]`, values in `[0, 1]`).
    public static func estimate(
        fromRGBFrames frames: [[Float]],
        width: Int,
        height: Int,
        normalizedROI: CGRect,
        origin: SIMD2<UInt32>
    ) -> WatermarkMatte? {
        let pixelCount = width * height
        guard frames.allSatisfy({ $0.count == pixelCount * 3 }) else { return nil }
        var lumas: [[Float]] = []
        lumas.reserveCapacity(frames.count)
        var channels: [[[Float]]] = [[], [], []]
        for frame in frames {
            var yBuf = [Float](repeating: 0, count: pixelCount)
            var planes = [[Float]](repeating: [Float](repeating: 0, count: pixelCount), count: 3)
            for p in 0..<pixelCount {
                let i = p * 3
                planes[0][p] = frame[i]
                planes[1][p] = frame[i + 1]
                planes[2][p] = frame[i + 2]
                yBuf[p] = (frame[i] + frame[i + 1] + frame[i + 2]) * (1.0 / 3.0)
            }
            lumas.append(yBuf)
            for c in 0..<3 { channels[c].append(planes[c]) }
        }
        return estimate(
            fromLumaFrames: lumas,
            width: width,
            height: height,
            normalizedROI: normalizedROI,
            origin: origin,
            channels: channels
        )
    }

    /// Pure-math estimator from luma float frames (`[y, ...]` in `[0, 1]`). `channels`, when given,
    /// holds per-channel stacks (`channels[c][frame][pixel]`) in the removal kernel's space
    /// (R'G'B') for the blend fit; Y'/averages are not power-law and can fit a tinted gamma.
    public static func estimate(
        fromLumaFrames lumas: [[Float]],
        width: Int,
        height: Int,
        normalizedROI: CGRect,
        origin: SIMD2<UInt32>,
        channels: [[[Float]]]? = nil
    ) -> WatermarkMatte? {
        let n = lumas.count
        let pixelCount = width * height
        guard n >= 4, width >= 4, height >= 4, lumas.allSatisfy({ $0.count == pixelCount }) else {
            return nil
        }

        var medGx = [Float](repeating: 0, count: pixelCount)
        var medGy = [Float](repeating: 0, count: pixelCount)
        var gxSamples = [Float](repeating: 0, count: n)
        var gySamples = [Float](repeating: 0, count: n)

        let mid = n / 2
        for y in 0..<height {
            let row = y * width
            let prevRow = max(0, y - 1) * width
            for x in 0..<width {
                let idx = row + x
                let prevX = row + max(0, x - 1)
                let prevY = prevRow + x
                for k in 0..<n {
                    let l = lumas[k]
                    gxSamples[k] = l[idx] - l[prevX]
                    gySamples[k] = l[idx] - l[prevY]
                }
                // vDSP sort: the generic sort dominates estimation time in unoptimised builds.
                vDSP_vsort(&gxSamples, vDSP_Length(n), 1)
                vDSP_vsort(&gySamples, vDSP_Length(n), 1)
                let gx = n % 2 == 1 ? gxSamples[mid] : 0.5 * (gxSamples[mid - 1] + gxSamples[mid])
                let gy = n % 2 == 1 ? gySamples[mid] : 0.5 * (gySamples[mid - 1] + gySamples[mid])
                let mag = hypot(gx, gy)
                if mag > 0.003 {
                    medGx[idx] = gx
                    medGy[idx] = gy
                }
            }
        }

        let wRec = poissonReconstruct(gx: medGx, gy: medGy, width: width, height: height)
        var positiveValues: [Float] = []
        positiveValues.reserveCapacity(pixelCount / 4)
        for v in wRec where v > 0.015 {
            positiveValues.append(v)
        }
        guard positiveValues.count >= 16 else { return nil }
        positiveValues.sort()
        let scale = max(positiveValues[Int(Double(positiveValues.count - 1) * 0.95)], 1e-4)

        // Flatten the upper ~15% of the Poisson plateau so solid letter interiors are uniform 1.0,
        // and smoothly zero out anything below 0.15 so Poisson low-frequency drift outside the
        // letters never creates dark blotches on near-black scenes.
        let plateauScale = max(scale * 0.85, 1e-4)
        var shapeM = [Float](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount {
            let raw = min(max(wRec[i] / plateauScale, 0), 1)
            if raw <= 0.15 {
                shapeM[i] = 0
            } else if raw < 0.25 {
                shapeM[i] = (raw - 0.15) / 0.10 * 0.25
            } else {
                shapeM[i] = raw
            }
        }

        // A translucent overlay (opacity below the 0.85 ceiling) lets at least 15% of the
        // background through, so pixels under it vary over time like those around it. A static
        // opaque scene feature does not vary, and cannot be inverted: report nothing for it.
        guard showsBackgroundThrough(lumas: lumas, shape: shapeM) else { return nil }

        var bestGamma: Float = 2.2
        var bestAlpha: Float = 0.1
        var bestColor: Float = 1.0
        // 3. Prefer a blend fit from flat background patches when enough exist: the edge-correlation
        // fallback is noisy for faint (alpha < ~5%) overlays and under-estimates opacity. Search
        // gamma too, since overlays are often blended near 1.8, not pure signal or 2.2 linear light.
        var bestFlatError: Float = .greatestFiniteMagnitude
        let flatPairs = collectFlatPatchPairs(
            channels: channels ?? [lumas], shapeM: shapeM, width: width, height: height
        )
        func tryFlatFit(gamma: Float) {
            if let fit = fitBlend(signalPairs: flatPairs, gamma: gamma), fit.error < bestFlatError {
                bestFlatError = fit.error
                bestGamma = gamma
                bestAlpha = fit.alpha
                bestColor = fit.color
            }
        }
        for step in 0...8 {
            tryFlatFit(gamma: 1.0 + Float(step) * 0.2)
        }
        if bestFlatError < .greatestFiniteMagnitude {
            let coarse = bestGamma
            for offset in [Float(-0.15), -0.1, -0.05, 0.05, 0.1, 0.15] where coarse + offset >= 1.0 {
                tryFlatFit(gamma: coarse + offset)
            }
        }

        if bestFlatError == .greatestFiniteMagnitude {
            // 4. Fallback when too few flat patches exist: collect strong edge pixels of M for joint (gamma, alphaMax, C) fitting.
            var edgeIndices: [Int] = []
            var edgeMgx: [Float] = []
            var edgeMgy: [Float] = []
            for y in 1..<height {
                let row = y * width
                let prevRow = (y - 1) * width
                for x in 1..<width {
                    let idx = row + x
                    let gx = shapeM[idx] - shapeM[idx - 1]
                    let gy = shapeM[idx] - shapeM[prevRow + x]
                    if gx * gx + gy * gy > 1e-4 {
                        edgeIndices.append(idx)
                        edgeMgx.append(gx)
                        edgeMgy.append(gy)
                    }
                }
            }
            guard !edgeIndices.isEmpty else { return nil }
            // Cap edge samples to ~2000 evenly spaced pixels to keep the search under ~0.2 s.
            if edgeIndices.count > 2000 {
                let strideStep = edgeIndices.count / 2000
                var subIdx: [Int] = []
                var subGx: [Float] = []
                var subGy: [Float] = []
                subIdx.reserveCapacity(2048)
                subGx.reserveCapacity(2048)
                subGy.reserveCapacity(2048)
                var i = 0
                while i < edgeIndices.count {
                    subIdx.append(edgeIndices[i])
                    subGx.append(edgeMgx[i])
                    subGy.append(edgeMgy[i])
                    i += strideStep
                }
                edgeIndices = subIdx
                edgeMgx = subGx
                edgeMgy = subGy
            }

            // 5. Joint search over gamma in [1.0, 2.2] and alphaMax in [0.025, 0.45].
            var bestScore: Float = .greatestFiniteMagnitude

            let edgeCount = edgeIndices.count
            var dotU = [Float](repeating: 0, count: n)

            for gamma in [Float(1.0), Float(2.2)] {
                // Pre-apply gamma to luma frames and compute std for normalization.
                var gammaFrames: [[Float]] = []
                gammaFrames.reserveCapacity(n)
                var sum: Double = 0
                var sumSq: Double = 0
                for k in 0..<n {
                    var gf = lumas[k]
                    if abs(gamma - 1.0) > 1e-3 {
                        for i in 0..<pixelCount {
                            let v = powf(max(gf[i], 0), gamma)
                            gf[i] = v
                            sum += Double(v)
                            sumSq += Double(v) * Double(v)
                        }
                    } else {
                        for i in 0..<pixelCount {
                            let v = gf[i]
                            sum += Double(v)
                            sumSq += Double(v) * Double(v)
                        }
                    }
                    gammaFrames.append(gf)
                }
                let totalSamples = Double(n * pixelCount)
                let meanVal = sum / totalSamples
                let stdVal = Float(max(sqrt(max(sumSq / totalSamples - meanVal * meanVal, 0)), 1e-4))

                func evaluateAlpha(_ a: Float) -> (score: Float, color: Float)? {
                    var dotV: Float = 0
                    for e in 0..<edgeCount {
                        let idx = edgeIndices[e]
                        let m0 = shapeM[idx]
                        let mx = shapeM[idx - 1]
                        let my = shapeM[idx - width]
                        let v0 = (a * m0) / (1.0 - a * m0)
                        let vx = (a * mx) / (1.0 - a * mx)
                        let vy = (a * my) / (1.0 - a * my)
                        dotV += (v0 - vx) * edgeMgx[e] + (v0 - vy) * edgeMgy[e]
                    }
                    guard dotV > 1e-6 else { return nil }

                    for k in 0..<n {
                        let gf = gammaFrames[k]
                        var acc: Float = 0
                        for e in 0..<edgeCount {
                            let idx = edgeIndices[e]
                            let u0 = gf[idx] / (1.0 - a * shapeM[idx])
                            let ux = gf[idx - 1] / (1.0 - a * shapeM[idx - 1])
                            let uy = gf[idx - width] / (1.0 - a * shapeM[idx - width])
                            acc += (u0 - ux) * edgeMgx[e] + (u0 - uy) * edgeMgy[e]
                        }
                        dotU[k] = acc
                    }

                    var sortedDotU = dotU
                    sortedDotU.sort()
                    let medDotU = n % 2 == 1 ? sortedDotU[mid] : 0.5 * (sortedDotU[mid - 1] + sortedDotU[mid])
                    let cVal = min(max(medDotU / dotV, 0.0), 1.0)

                    var meanAbsRes: Float = 0
                    for k in 0..<n {
                        meanAbsRes += abs(dotU[k] - cVal * dotV)
                    }
                    return ((meanAbsRes / Float(n)) / stdVal, cVal)
                }

                // Two-stage coarse-to-fine search: fast AND accurate to ~0.002 in alpha.
                var coarseBestA: Float = 0.05
                var coarseBestScore: Float = .greatestFiniteMagnitude
                let coarseSteps = 14
                for s in 0..<coarseSteps {
                    let a = Float(0.015) + Float(s) * Float(0.435) / Float(coarseSteps - 1)
                    if let res = evaluateAlpha(a), res.score < coarseBestScore {
                        coarseBestScore = res.score
                        coarseBestA = a
                    }
                }

                let fineRadius: Float = 0.035
                let fineLow = max(Float(0.010), coarseBestA - fineRadius)
                let fineHigh = min(Float(0.45), coarseBestA + fineRadius)
                let fineSteps = 15
                for s in 0..<fineSteps {
                    let a = fineLow + Float(s) * (fineHigh - fineLow) / Float(fineSteps - 1)
                    if let res = evaluateAlpha(a), res.score < bestScore {
                        bestScore = res.score
                        bestGamma = gamma
                        bestAlpha = a
                        bestColor = res.color
                    }
                }
            }
            // No candidate explained the edges: report nothing rather than the search's seed values.
            guard bestScore < .greatestFiniteMagnitude else { return nil }
        }

        if bestFlatError < .greatestFiniteMagnitude {
            refineShapeEdges(
                &shapeM, lumas: lumas, width: width, height: height,
                gamma: bestGamma, alpha: bestAlpha, color: bestColor
            )
            refineShapeFromFlatFrames(
                &shapeM, lumas: lumas, width: width, height: height,
                gamma: bestGamma, alpha: bestAlpha, color: bestColor
            )
        }

        suppressStrayShape(&shapeM, width: width, height: height)

        var alphaMap = [Float](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount {
            alphaMap[i] = min(bestAlpha * shapeM[i], 0.85)
        }

        // Precompute a 1–2 px outline ribbon around the watermark strokes for ringing cleanup.
        var rawEdge = [Float](repeating: 0, count: pixelCount)
        for y in 1..<height {
            let row = y * width
            let prevRow = (y - 1) * width
            for x in 1..<width {
                let idx = row + x
                let gx = shapeM[idx] - shapeM[idx - 1]
                let gy = shapeM[idx] - shapeM[prevRow + x]
                rawEdge[idx] = min(hypot(gx, gy) * 6.0, 1.0)
            }
        }
        // Separable 5-tap blur to widen the ribbon slightly over codec ringing.
        let kernel: [Float] = [0.12, 0.22, 0.32, 0.22, 0.12]
        var tempEdge = [Float](repeating: 0, count: pixelCount)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                var sum: Float = 0
                for k in -2...2 {
                    let sx = min(max(x + k, 0), width - 1)
                    sum += rawEdge[row + sx] * kernel[k + 2]
                }
                tempEdge[row + x] = sum
            }
        }
        var edgeRibbon = [Float](repeating: 0, count: pixelCount)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                var sum: Float = 0
                for k in -2...2 {
                    let sy = min(max(y + k, 0), height - 1)
                    sum += tempEdge[sy * width + x] * kernel[k + 2]
                }
                edgeRibbon[row + x] = min(sum * 2.2, 1.0)
            }
        }

        return WatermarkMatte(
            normalizedROI: normalizedROI,
            origin: origin,
            size: SIMD2(UInt32(width), UInt32(height)),
            alpha: alphaMap,
            edgeRibbon: edgeRibbon,
            color: SIMD3(bestColor, bestColor, bestColor),
            gamma: bestGamma
        )
    }

    /// Whether pixels inside `shape` vary over time at least a tenth as much as those outside it
    /// (a 1.5x margin under the 0.15 background share an 0.85-opacity overlay still shows).
    private static func showsBackgroundThrough(lumas: [[Float]], shape: [Float]) -> Bool {
        let n = Float(lumas.count)
        var inside: [Float] = [], outside: [Float] = []
        for i in shape.indices where shape[i] > 0.5 || shape[i] == 0 {
            var sum: Float = 0, sumSq: Float = 0
            for frame in lumas { sum += frame[i]; sumSq += frame[i] * frame[i] }
            let std = sqrt(max(sumSq / n - (sum / n) * (sum / n), 0))
            if shape[i] > 0.5 { inside.append(std) } else { outside.append(std) }
        }
        guard !inside.isEmpty, !outside.isEmpty else { return true }
        func median(_ values: [Float]) -> Float { values.sorted()[values.count / 2] }
        let surround = median(outside)
        return surround <= 1e-4 || median(inside) >= surround * 0.1
    }

    // MARK: - 2D FFT Poisson Solver

    private static func poissonReconstruct(gx: [Float], gy: [Float], width: Int, height: Int) -> [Float] {
        let log2W = vDSP_Length(ceil(log2(Double(max(width, 2)))))
        let log2H = vDSP_Length(ceil(log2(Double(max(height, 2)))))
        let padW = 1 << Int(log2W)
        let padH = 1 << Int(log2H)
        let count = padW * padH

        var real = [Float](repeating: 0, count: count)
        var imag = [Float](repeating: 0, count: count)

        // Divergence: rhs(x, y) = (gx(x, y) - gx(x+1, y)) + (gy(x, y) - gy(x, y+1))
        for y in 0..<height {
            let row = y * width
            let nextRow = (y + 1 < height ? y + 1 : 0) * width
            let dstRow = y * padW
            for x in 0..<width {
                let nextX = x + 1 < width ? x + 1 : 0
                let dx = gx[row + x] - gx[row + nextX]
                let dy = gy[row + x] - gy[nextRow + x]
                real[dstRow + x] = dx + dy
            }
        }

        guard let setup = vDSP_create_fftsetup(max(log2W, log2H), FFTRadix(kFFTRadix2)) else {
            return [Float](repeating: 0, count: width * height)
        }
        defer { vDSP_destroy_fftsetup(setup) }

        real.withUnsafeMutableBufferPointer { rPtr in
            imag.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                vDSP_fft2d_zip(setup, &split, 1, 0, log2W, log2H, FFTDirection(kFFTDirection_Forward))

                let twoPi = Float(2.0 * Double.pi)
                for fy in 0..<padH {
                    let cy = 2.0 * cosf(twoPi * Float(fy) / Float(padH)) - 2.0
                    let row = fy * padW
                    for fx in 0..<padW {
                        let idx = row + fx
                        if fx == 0 && fy == 0 {
                            rPtr[idx] = 0
                            iPtr[idx] = 0
                            continue
                        }
                        let cx = 2.0 * cosf(twoPi * Float(fx) / Float(padW)) - 2.0
                        let denom = -(cx + cy)
                        if abs(denom) > 1e-7 {
                            rPtr[idx] /= denom
                            iPtr[idx] /= denom
                        } else {
                            rPtr[idx] = 0
                            iPtr[idx] = 0
                        }
                    }
                }

                vDSP_fft2d_zip(setup, &split, 1, 0, log2W, log2H, FFTDirection(kFFTDirection_Inverse))
            }
        }

        let invN = 1.0 / Float(count)
        var out = [Float](repeating: 0, count: width * height)
        var border: [Float] = []
        let bMargin = min(16, min(width, height) / 4)
        for y in 0..<height {
            let srcRow = y * padW
            let dstRow = y * width
            for x in 0..<width {
                let v = real[srcRow + x] * invN
                out[dstRow + x] = v
                if y < bMargin || y >= height - bMargin || x < bMargin || x >= width - bMargin {
                    border.append(v)
                }
            }
        }

        if !border.isEmpty {
            border.sort()
            let bg = border[border.count / 2]
            for i in 0..<out.count {
                out[i] -= bg
            }
        }
        return out
    }
}
