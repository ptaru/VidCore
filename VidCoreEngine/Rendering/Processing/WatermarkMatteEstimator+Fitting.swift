import Accelerate
import Foundation

extension WatermarkMatteEstimator {
    // MARK: - Flat-patch blend fit

    /// Signal-space (background `b`, interior `i`) means from locally flat tiles, pooled across
    /// channels. Gamma-independent, so the gamma search collects them only once.
    static func collectFlatPatchPairs(
        channels: [[[Float]]],
        shapeM: [Float],
        width: Int,
        height: Int
    ) -> [(b: Float, i: Float)] {
        let pixelCount = width * height
        // Interior: M > 0.8 across a 5x5 neighbourhood. Ring: M == 0 within `ringRadius` px of
        // M > 0.8. Box counts over integral images keep this linear in the pixel count.
        let ringRadius = 6
        let iw = width + 1
        var lowCount = [Int32](repeating: 0, count: iw * (height + 1))
        var highCount = lowCount
        for y in 0..<height {
            var rowLow: Int32 = 0
            var rowHigh: Int32 = 0
            for x in 0..<width {
                let v = shapeM[y * width + x]
                if v <= 0.8 { rowLow += 1 } else { rowHigh += 1 }
                let t = (y + 1) * iw + x + 1
                lowCount[t] = lowCount[y * iw + x + 1] + rowLow
                highCount[t] = highCount[y * iw + x + 1] + rowHigh
            }
        }
        func boxCount(_ table: [Int32], _ x: Int, _ y: Int, _ r: Int) -> Int32 {
            let x0 = max(0, x - r), y0 = max(0, y - r)
            let x1 = min(width, x + r + 1), y1 = min(height, y + r + 1)
            return table[y1 * iw + x1] - table[y0 * iw + x1] - table[y1 * iw + x0] + table[y0 * iw + x0]
        }
        var inside = [Bool](repeating: false, count: pixelCount)
        var ring = [Bool](repeating: false, count: pixelCount)
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * width + x
                inside[idx] = boxCount(lowCount, x, y, 2) == 0
                ring[idx] = shapeM[idx] == 0 && boxCount(highCount, x, y, ringRadius) > 0
            }
        }

        let tile = max(12, min(width, height) / 6)
        let minCount = max(8, tile * tile / 12)
        var pairs: [(b: Float, i: Float)] = []
        let frameCount = channels.first?.count ?? 0
        var tilePairs: [(b: Float, i: Float)] = []
        for k in 0..<frameCount {
            var ty = 0
            while ty < height {
                var tx = 0
                while tx < width {
                    tilePairs.removeAll(keepingCapacity: true)
                    var flat = true
                    for plane in channels {
                        let frame = plane[k]
                        var si: Float = 0, sii: Float = 0, ci = 0
                        var so: Float = 0, soo: Float = 0, co = 0
                        for y in ty..<min(height, ty + tile) {
                            for x in tx..<min(width, tx + tile) {
                                let idx = y * width + x
                                let v = frame[idx]
                                if inside[idx] { si += v; sii += v * v; ci += 1 }
                                if ring[idx] { so += v; soo += v * v; co += 1 }
                            }
                        }
                        guard ci >= minCount && co >= minCount else { flat = false; break }
                        let mo = so / Float(co)
                        let mi = si / Float(ci)
                        let varO = soo / Float(co) - mo * mo
                        let varI = sii / Float(ci) - mi * mi
                        // Only flat backgrounds: textured tiles break the "same B inside and out" assumption.
                        guard varO < 0.0015 && varI < 0.0025 else { flat = false; break }
                        tilePairs.append((mo, mi))
                    }
                    if flat { pairs.append(contentsOf: tilePairs) }
                    tx += tile
                }
                ty += tile
            }
        }
        return pairs.count >= 12 * channels.count ? pairs : []
    }

    /// Fits `I = (1 - a) * B + a * C` in `gamma` space to `signalPairs`. Returns nil with too few
    /// pairs or a near-opaque fit; `error` is mean absolute error in signal space so gammas compare.
    static func fitBlend(
        signalPairs: [(b: Float, i: Float)],
        gamma: Float
    ) -> (alpha: Float, color: Float, error: Float)? {
        guard signalPairs.count >= 12 else { return nil }
        let linear = abs(gamma - 1) > 1e-3
        let pairs = linear
            ? signalPairs.map { (b: powf(max($0.b, 0), gamma), i: powf(max($0.i, 0), gamma)) }
            : signalPairs

        // Robust line fit I = s * B + c with two rounds of outlier rejection.
        var active = pairs
        var slope: Float = 1
        var intercept: Float = 0
        for _ in 0..<3 {
            let m = Float(active.count)
            var sx: Float = 0, sy: Float = 0, sxx: Float = 0, sxy: Float = 0
            for p in active { sx += p.b; sy += p.i; sxx += p.b * p.b; sxy += p.b * p.i }
            let det = m * sxx - sx * sx
            if det > 1e-9 {
                slope = (m * sxy - sx * sy) / det
                intercept = (sy - slope * sx) / m
            } else {
                // Backgrounds all alike (e.g. only dark scenes): assume a white watermark.
                slope = 1 - (sy - sx) / m / max(1 - sx / m, 1e-3)
                intercept = (sy - slope * sx) / m
            }
            let residuals = active.map { abs($0.i - (slope * $0.b + intercept)) }
            let mad = residuals.sorted()[residuals.count / 2]
            let cutoff = max(mad * 3, 1e-4)
            let kept = zip(active, residuals).filter { $0.1 <= cutoff }.map(\.0)
            if kept.count < 12 || kept.count == active.count { break }
            active = kept
        }

        // `C > 1` allows additive (screen/linear-dodge) overlays: small alpha with super-white
        // colour; clamping to 1 would discard the slope and under-correct bright backgrounds.
        guard intercept > 0 else { return nil }
        // Hidden-background (opaque scene) regions fit beyond the opacity ceiling and can't be inverted.
        guard 1 - slope < 0.85 else { return nil }
        let alpha = max(1 - slope, 0.003)
        let color = min(intercept / alpha, 8)

        let invGamma = 1 / gamma
        var err: Float = 0
        for p in active {
            let predicted = (1 - alpha) * p.b + alpha * color
            err += abs(powf(max(predicted, 0), invGamma) - powf(max(p.i, 0), invGamma))
        }
        return (alpha, color, err / Float(active.count))
    }

    /// Re-estimates stroke edges from each pixel's low-percentile luma (Poisson thresholds
    /// crush anti-aliased edges): once (gamma, alpha, C) are known, `L = Lbg + alpha * M * (C - Lbg)`.
    static func refineShapeEdges(
        _ shapeM: inout [Float],
        lumas: [[Float]],
        width: Int,
        height: Int,
        gamma: Float,
        alpha: Float,
        color: Float
    ) {
        let n = lumas.count
        let pixelCount = width * height
        let rank = max(0, n / 10)
        let linear = abs(gamma - 1) > 1e-3
        var samples = [Float](repeating: 0, count: n)
        var low = [Float](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount {
            for k in 0..<n { samples[k] = lumas[k][i] }
            vDSP_vsort(&samples, vDSP_Length(n), 1)
            low[i] = linear ? powf(max(samples[rank], 0), gamma) : samples[rank]
        }

        // Band: pixels within 2 px of any shape transition; background reference: shape-free
        // pixels just outside that band.
        var band = [Bool](repeating: false, count: pixelCount)
        var background: [Float] = []
        var interiorRatio: [Float] = []
        for y in 0..<height {
            for x in 0..<width {
                var minM: Float = 1
                var maxM: Float = 0
                for dy in -3...3 {
                    let sy = min(max(y + dy, 0), height - 1)
                    for dx in -3...3 {
                        let v = shapeM[sy * width + min(max(x + dx, 0), width - 1)]
                        minM = min(minM, v)
                        maxM = max(maxM, v)
                    }
                }
                let idx = y * width + x
                if maxM > 0.05 && minM < 0.95 { band[idx] = true }
                if maxM == 0 { background.append(low[idx]) }
                if minM > 0.8 { interiorRatio.append(low[idx]) }
            }
        }
        guard background.count >= 32, interiorRatio.count >= 16 else { return }
        background.sort()
        interiorRatio.sort()
        let bg = background[background.count / 2]
        let denom = alpha * (color - bg)
        guard denom > 1e-4 else { return }
        // The low-percentile image is only trustworthy when the interiors agree with M = 1.
        let interiorM = (interiorRatio[interiorRatio.count / 2] - bg) / denom
        guard interiorM > 0.75, interiorM < 1.3 else { return }

        for i in 0..<pixelCount where band[i] {
            let m = min(max((low[i] - bg) / (denom * interiorM), 0), 1)
            // Keep the Poisson estimate where the dark-frame estimate is implausibly far off
            // (e.g. pixels that never see a dark background).
            if abs(m - shapeM[i]) < 0.6 { shapeM[i] = m }
        }
    }

    /// Per-pixel coverage from frames with a locally flat background `B`:
    /// `M = (I - B) / (alpha * (C - B))`, weighted median over frames. Denoises the faint rims
    /// left on flat colour backgrounds; only pixels near the watermark change.
    static func refineShapeFromFlatFrames(
        _ shapeM: inout [Float],
        lumas: [[Float]],
        width: Int,
        height: Int,
        gamma: Float,
        alpha: Float,
        color: Float
    ) {
        let pixelCount = width * height
        let linear = abs(gamma - 1) > 1e-3
        let radius = 8

        // Background reference: watermark-free pixels; target: pixels within `radius` of the shape.
        var free = [Bool](repeating: false, count: pixelCount)
        var target = [Bool](repeating: false, count: pixelCount)
        let iw = width + 1
        var shapeIntegral = [Float](repeating: 0, count: iw * (height + 1))
        for y in 0..<height {
            var rowSum: Float = 0
            for x in 0..<width {
                rowSum += shapeM[y * width + x] > 0.02 ? 1 : 0
                shapeIntegral[(y + 1) * iw + x + 1] = shapeIntegral[y * iw + x + 1] + rowSum
            }
        }
        func boxSum(_ table: [Float], _ x: Int, _ y: Int, _ r: Int) -> Float {
            let x0 = max(0, x - r), y0 = max(0, y - r)
            let x1 = min(width, x + r + 1), y1 = min(height, y + r + 1)
            return table[y1 * iw + x1] - table[y0 * iw + x1] - table[y1 * iw + x0] + table[y0 * iw + x0]
        }
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * width + x
                // Free pixels keep a 2 px gap from the shape so soft edges do not bias B.
                free[idx] = boxSum(shapeIntegral, x, y, 2) == 0
                target[idx] = boxSum(shapeIntegral, x, y, 3) > 0
            }
        }

        var estimates = [[(m: Float, w: Float)]](repeating: [], count: pixelCount)
        var sumTable = [Float](repeating: 0, count: iw * (height + 1))
        var sqTable = sumTable
        var countTable = sumTable
        var encoded = [Float](repeating: 0, count: pixelCount)
        for luma in lumas {
            for i in 0..<pixelCount {
                encoded[i] = linear ? powf(max(luma[i], 0), gamma) : luma[i]
            }
            for y in 0..<height {
                var rs: Float = 0, rq: Float = 0, rc: Float = 0
                for x in 0..<width {
                    let idx = y * width + x
                    if free[idx] {
                        let v = encoded[idx]
                        rs += v; rq += v * v; rc += 1
                    }
                    let t = (y + 1) * iw + x + 1
                    sumTable[t] = sumTable[y * iw + x + 1] + rs
                    sqTable[t] = sqTable[y * iw + x + 1] + rq
                    countTable[t] = countTable[y * iw + x + 1] + rc
                }
            }
            for y in 0..<height {
                for x in 0..<width {
                    let idx = y * width + x
                    guard target[idx] else { continue }
                    let c = boxSum(countTable, x, y, radius)
                    guard c >= 24 else { continue }
                    let mean = boxSum(sumTable, x, y, radius) / c
                    let variance = boxSum(sqTable, x, y, radius) / c - mean * mean
                    let denom = alpha * (color - mean)
                    // Flat surroundings only; textured backgrounds break the local-B assumption.
                    guard denom > 0.002, variance < 0.0004 * max(mean, 0.02) else { continue }
                    let m = (encoded[idx] - mean) / denom
                    estimates[idx].append((m, denom))
                }
            }
        }

        for i in 0..<pixelCount where estimates[i].count >= 4 {
            let sorted = estimates[i].sorted { $0.m < $1.m }
            let total = sorted.reduce(0) { $0 + $1.w }
            var acc: Float = 0
            var median = sorted[sorted.count / 2].m
            for e in sorted {
                acc += e.w
                if acc >= total * 0.5 { median = e.m; break }
            }
            shapeM[i] = min(max(median, 0), 1)
        }
    }

    /// Zeroes partial-coverage values not within 3 px of a solid stroke core; isolated low-M
    /// smears (Poisson drift, near-static scene content) would otherwise darken the picture.
    static func suppressStrayShape(_ shapeM: inout [Float], width: Int, height: Int) {
        let pixelCount = width * height
        let radius = 3
        var nearCore = [Bool](repeating: false, count: pixelCount)
        for y in 0..<height {
            for x in 0..<width where shapeM[y * width + x] >= 0.8 {
                for dy in -radius...radius {
                    let sy = y + dy
                    guard sy >= 0, sy < height else { continue }
                    for dx in -radius...radius {
                        let sx = x + dx
                        guard sx >= 0, sx < width else { continue }
                        nearCore[sy * width + sx] = true
                    }
                }
            }
        }
        for i in 0..<pixelCount where !nearCore[i] {
            shapeM[i] = 0
        }
    }
}
