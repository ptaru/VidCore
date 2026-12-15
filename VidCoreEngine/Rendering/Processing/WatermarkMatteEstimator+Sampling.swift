import CoreVideo
import Foundation

extension WatermarkMatteEstimator {
    // MARK: - CVPixelBuffer ROI Extraction

    /// Y'CbCr -> R'G'B' coefficients matching the renderer's matrix choice.
    struct YCbCrMatrix {
        let kr: Float
        let kb: Float

        /// `colorSpace` is FFmpeg's `AVColorSpace`; unspecified falls back on picture height.
        init(colorSpace: Int, height: Int) {
            switch colorSpace {
            case 1: (kr, kb) = (0.2126, 0.0722)                 // BT.709
            case 5, 6: (kr, kb) = (0.299, 0.114)                // BT.601
            case 9, 10: (kr, kb) = (0.2627, 0.0593)             // BT.2020
            default: (kr, kb) = height >= 720 ? (0.2126, 0.0722) : (0.299, 0.114)
            }
        }
    }

    /// Interleaved `[r, g, b, ...]` R'G'B' crop in `[0, 1]` from 8/10-bit bi- or tri-planar
    /// Y'CbCr (nearest chroma sample), luma-only, or packed BGRA.
    static func extractRGBCrop(
        from pixelBuffer: CVPixelBuffer,
        roiX: Int, roiY: Int, roiW: Int, roiH: Int,
        isFullRange: Bool,
        matrix: YCbCrMatrix
    ) -> [Float]? {
        let planeCount = CVPixelBufferIsPlanar(pixelBuffer) ? CVPixelBufferGetPlaneCount(pixelBuffer) : 0
        guard planeCount == 2 || planeCount == 3 else {
            guard let luma = extractLumaCrop(
                from: pixelBuffer, roiX: roiX, roiY: roiY, roiW: roiW, roiH: roiH, isFullRange: isFullRange
            ) else { return nil }
            if CVPixelBufferIsPlanar(pixelBuffer) {
                return luma.flatMap { [$0, $0, $0] }
            }
            return extractBGRACrop(from: pixelBuffer, roiX: roiX, roiY: roiY, roiW: roiW, roiH: roiH)
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let cbBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1),
              let crBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, planeCount == 3 ? 2 : 1)
        else { return nil }
        // Bi-planar interleaves Cb, Cr in plane 1; tri-planar keeps them in planes 1 and 2.
        let isTriPlanar = planeCount == 3
        let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let cW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let cH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        guard roiX + roiW <= yW, roiY + roiH <= yH, cW > 0, cH > 0 else { return nil }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let cbRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let crRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, isTriPlanar ? 2 : 1)
        if isTriPlanar {
            guard CVPixelBufferGetWidthOfPlane(pixelBuffer, 2) >= cW,
                  CVPixelBufferGetHeightOfPlane(pixelBuffer, 2) >= cH else { return nil }
        }
        let cbStep = isTriPlanar ? 1 : 2
        let crOffset = isTriPlanar ? 0 : 1
        let is16Bit = yRow >= yW * 2
        let sx = max(1, yW / cW)
        let sy = max(1, yH / cH)

        let yMin: Float = isFullRange ? 0 : 16.0 / 255.0
        let ySpan: Float = isFullRange ? 1 : 255.0 / 219.0
        let cSpan: Float = isFullRange ? 1 : 255.0 / 224.0
        let kg = 1 - matrix.kr - matrix.kb
        let crToR = 2 * (1 - matrix.kr)
        let cbToB = 2 * (1 - matrix.kb)

        func sample(_ base: UnsafeMutableRawPointer, rowBytes: Int, x: Int, y: Int) -> Float {
            if is16Bit {
                return Float(base.load(fromByteOffset: y * rowBytes + x * 2, as: UInt16.self)) / 65535.0
            }
            return Float(base.load(fromByteOffset: y * rowBytes + x, as: UInt8.self)) / 255.0
        }

        var rgb = [Float](repeating: 0, count: roiW * roiH * 3)
        for y in 0..<roiH {
            let py = roiY + y
            let cy = min(py / sy, cH - 1)
            for x in 0..<roiW {
                let px = roiX + x
                let cx = min(px / sx, cW - 1)
                let yv = (sample(yBase, rowBytes: yRow, x: px, y: py) - yMin) * ySpan
                let cb = (sample(cbBase, rowBytes: cbRow, x: cx * cbStep, y: cy) - 0.5) * cSpan
                let cr = (sample(crBase, rowBytes: crRow, x: cx * cbStep + crOffset, y: cy) - 0.5) * cSpan
                let r = yv + crToR * cr
                let b = yv + cbToB * cb
                let g = (yv - matrix.kr * r - matrix.kb * b) / kg
                let o = (y * roiW + x) * 3
                rgb[o] = min(max(r, 0), 1)
                rgb[o + 1] = min(max(g, 0), 1)
                rgb[o + 2] = min(max(b, 0), 1)
            }
        }
        return rgb
    }

    private static func extractBGRACrop(
        from pixelBuffer: CVPixelBuffer,
        roiX: Int, roiY: Int, roiW: Int, roiH: Int
    ) -> [Float]? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard roiX + roiW <= CVPixelBufferGetWidth(pixelBuffer),
              roiY + roiH <= CVPixelBufferGetHeight(pixelBuffer) else { return nil }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var rgb = [Float](repeating: 0, count: roiW * roiH * 3)
        for y in 0..<roiH {
            let srcRow = (roiY + y) * rowBytes + roiX * 4
            for x in 0..<roiW {
                let p = srcRow + x * 4
                let o = (y * roiW + x) * 3
                rgb[o] = Float(ptr[p + 2]) / 255.0
                rgb[o + 1] = Float(ptr[p + 1]) / 255.0
                rgb[o + 2] = Float(ptr[p]) / 255.0
            }
        }
        return rgb
    }

    private static func extractLumaCrop(
        from pixelBuffer: CVPixelBuffer,
        roiX: Int, roiY: Int, roiW: Int, roiH: Int,
        isFullRange: Bool
    ) -> [Float]? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        var luma = [Float](repeating: 0, count: roiW * roiH)
        if CVPixelBufferIsPlanar(pixelBuffer) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let planeW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let planeH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            guard roiX + roiW <= planeW, roiY + roiH <= planeH else { return nil }

            let is16Bit = rowBytes >= planeW * 2
            let minVal: Float = isFullRange ? 0.0 : (16.0 / 255.0)
            let invSpan: Float = isFullRange ? 1.0 : (255.0 / 219.0)

            if is16Bit {
                let ptr = base.assumingMemoryBound(to: UInt16.self)
                let rowStride = rowBytes / 2
                for y in 0..<roiH {
                    let srcRow = (roiY + y) * rowStride + roiX
                    let dstRow = y * roiW
                    for x in 0..<roiW {
                        let norm = Float(ptr[srcRow + x]) / 65535.0
                        luma[dstRow + x] = min(max((norm - minVal) * invSpan, 0), 1)
                    }
                }
            } else {
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<roiH {
                    let srcRow = (roiY + y) * rowBytes + roiX
                    let dstRow = y * roiW
                    for x in 0..<roiW {
                        let norm = Float(ptr[srcRow + x]) / 255.0
                        luma[dstRow + x] = min(max((norm - minVal) * invSpan, 0), 1)
                    }
                }
            }
            return luma
        } else {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard roiX + roiW <= width, roiY + roiH <= height else { return nil }

            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<roiH {
                let srcRow = (roiY + y) * rowBytes + roiX * 4
                let dstRow = y * roiW
                for x in 0..<roiW {
                    let p = srcRow + x * 4
                    let avg = (Float(ptr[p]) + Float(ptr[p + 1]) + Float(ptr[p + 2])) * (1.0 / (3.0 * 255.0))
                    luma[dstRow + x] = min(max(avg, 0), 1)
                }
            }
            return luma
        }
    }
}
