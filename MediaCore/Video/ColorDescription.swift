import CoreVideo
import Foundation

/// Colour primaries, transfer characteristics and matrix coefficients as ITU-T H.273 code
/// points. The Core Video tag strings equal their `kCMFormatDescription…` counterparts, so the
/// same values serve as pixel buffer attachments and format description extensions.
public struct ColorDescription: Equatable, Hashable, Sendable {
    /// 2 means unspecified.
    public var primaries: Int
    public var transfer: Int
    public var matrix: Int

    public init(primaries: Int = 2, transfer: Int = 2, matrix: Int = 2) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
    }

    // MARK: Code points

    enum Primaries {
        public static let bt709 = 1
        public static let bt470BG = 5
        public static let smpte170M = 6
        public static let smpte240M = 7
        public static let bt2020 = 9
        public static let dciP3 = 11
        public static let displayP3 = 12
    }

    enum Transfer {
        public static let bt709 = 1
        public static let gamma22 = 4
        public static let gamma28 = 5
        public static let smpte170M = 6
        public static let smpte240M = 7
        public static let linear = 8
        public static let sRGB = 13
        public static let bt2020TenBit = 14
        public static let bt2020TwelveBit = 15
        public static let pq = 16
        public static let smpte428 = 17
        public static let hlg = 18
    }

    enum Matrix {
        public static let bt709 = 1
        public static let bt470BG = 5
        public static let smpte170M = 6
        public static let smpte240M = 7
        public static let bt2020NonConstant = 9
        public static let bt2020Constant = 10
    }

    // MARK: Core Video tags

    /// VidCore attachment carrying matrix code 10 through buffers; Apple's YCbCr matrix
    /// attachment has no constant-luminance equivalent.
    public static var bt2020ConstantLuminanceKey: CFString { "uk.tarun.vidcore.BT2020ConstantLuminance" as CFString }

    /// Code 5 is BT.470 System B/G (EBU 3213); 6 and 7 share the SMPTE C primaries.
    public static func colorPrimaries(_ code: Int) -> CFString? {
        switch code {
        case Primaries.bt709: kCVImageBufferColorPrimaries_ITU_R_709_2
        case Primaries.bt470BG: kCVImageBufferColorPrimaries_EBU_3213
        case Primaries.smpte170M, Primaries.smpte240M: kCVImageBufferColorPrimaries_SMPTE_C
        case Primaries.bt2020: kCVImageBufferColorPrimaries_ITU_R_2020
        case Primaries.dciP3: kCVImageBufferColorPrimaries_DCI_P3
        case Primaries.displayP3: kCVImageBufferColorPrimaries_P3_D65
        default: nil
        }
    }

    /// Standalone transfer tag; use `transferTags` when emitting metadata so gammas carry both values.
    public static func transferFunction(_ code: Int) -> CFString? {
        switch code {
        case Transfer.bt709, Transfer.smpte170M, Transfer.bt2020TenBit, Transfer.bt2020TwelveBit:
            kCVImageBufferTransferFunction_ITU_R_709_2
        case Transfer.smpte240M: kCVImageBufferTransferFunction_SMPTE_240M_1995
        case Transfer.linear: kCVImageBufferTransferFunction_Linear
        case Transfer.sRGB: kCVImageBufferTransferFunction_sRGB
        case Transfer.pq: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case Transfer.smpte428: kCVImageBufferTransferFunction_SMPTE_ST_428_1
        case Transfer.hlg: kCVImageBufferTransferFunction_ITU_R_2100_HLG
        default: nil
        }
    }

    public static func transferTags(_ code: Int) -> (function: CFString, gamma: Double?)? {
        switch code {
        case Transfer.gamma22: return (kCVImageBufferTransferFunction_UseGamma, 2.2)
        case Transfer.gamma28: return (kCVImageBufferTransferFunction_UseGamma, 2.8)
        default: return transferFunction(code).map { ($0, nil) }
        }
    }

    /// Constant-luminance BT.2020 (10) has no equivalent Core Video matrix tag.
    public static func yCbCrMatrix(_ code: Int) -> CFString? {
        switch code {
        case Matrix.bt709: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case Matrix.bt470BG, Matrix.smpte170M: kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case Matrix.smpte240M: kCVImageBufferYCbCrMatrix_SMPTE_240M_1995
        case Matrix.bt2020NonConstant: kCVImageBufferYCbCrMatrix_ITU_R_2020
        default: nil
        }
    }
}

/// Objective-C entry point for FFmpeg and direct VideoToolbox output.
@objc(MCVideoColorTags)
public final class MCVideoColorTags: NSObject {
    /// Explicit mappable codes override decoder tags (which may hold defaults);
    /// unspecified or unmappable fields keep existing tags.
    @objc(applyToPixelBuffer:primaries:transfer:matrix:)
    public static func apply(
        to pixelBuffer: CVPixelBuffer, primaries: Int, transfer: Int, matrix: Int
    ) {
        if let tag = ColorDescription.colorPrimaries(primaries) {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, tag, .shouldPropagate)
        }
        let constantLuminanceKey = ColorDescription.bt2020ConstantLuminanceKey
        if matrix == ColorDescription.Matrix.bt2020Constant {
            CVBufferRemoveAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey)
            CVBufferSetAttachment(pixelBuffer, constantLuminanceKey, kCFBooleanTrue, .shouldPropagate)
        } else if let tag = ColorDescription.yCbCrMatrix(matrix) {
            CVBufferRemoveAttachment(pixelBuffer, constantLuminanceKey)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, tag, .shouldPropagate)
        }
        guard let tags = ColorDescription.transferTags(transfer) else { return }
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, tags.function, .shouldPropagate)
        if let gamma = tags.gamma {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferGammaLevelKey, NSNumber(value: gamma), .shouldPropagate)
        } else {
            CVBufferRemoveAttachment(pixelBuffer, kCVImageBufferGammaLevelKey)
        }
    }
}

// MARK: - Names

extension ColorDescription {
    public static func primariesName(_ code: Int) -> String {
        switch code {
        case 0: "Reserved"
        case Primaries.bt709: "BT.709"
        case 2: "Unspecified"
        case 4: "BT.470M"
        case Primaries.bt470BG: "BT.470BG"
        case Primaries.smpte170M: "SMPTE 170M"
        case Primaries.smpte240M: "SMPTE 240M"
        case 8: "Film"
        case Primaries.bt2020: "BT.2020"
        case 10: "SMPTE 428"
        case Primaries.dciP3: "DCI-P3"
        case Primaries.displayP3: "P3-D65"
        case 22: "EBU 3213"
        default: "Unknown"
        }
    }

    public static func transferName(_ code: Int) -> String {
        switch code {
        case 0: "Reserved"
        case Transfer.bt709: "BT.709"
        case 2: "Unspecified"
        case 4: "Gamma 2.2"
        case 5: "Gamma 2.8"
        case Transfer.smpte170M: "SMPTE 170M"
        case Transfer.smpte240M: "SMPTE 240M"
        case Transfer.linear: "Linear"
        case 9: "Log 100:1"
        case 10: "Log 316:1"
        case 11: "IEC 61966-2-4"
        case 12: "BT.1361"
        case Transfer.sRGB: "sRGB"
        case Transfer.bt2020TenBit: "BT.2020 10-bit"
        case Transfer.bt2020TwelveBit: "BT.2020 12-bit"
        case Transfer.pq: "PQ"
        case Transfer.smpte428: "SMPTE 428"
        case Transfer.hlg: "HLG"
        default: "Unknown"
        }
    }

    public static func matrixName(_ code: Int) -> String {
        switch code {
        case 0: "RGB"
        case Matrix.bt709: "BT.709"
        case 2: "Unspecified"
        case 4: "FCC"
        case Matrix.bt470BG: "BT.470BG"
        case Matrix.smpte170M: "SMPTE 170M"
        case Matrix.smpte240M: "SMPTE 240M"
        case 8: "YCgCo"
        case Matrix.bt2020NonConstant: "BT.2020nc"
        case Matrix.bt2020Constant: "BT.2020c"
        case 11: "SMPTE 2085"
        case 12: "Chroma-derived nc"
        case 13: "Chroma-derived c"
        case 14: "ICtCp"
        default: "Unknown"
        }
    }

    /// Name for an FFmpeg/H.273 colour range value (1 limited, 2 full).
    public static func rangeName(_ code: Int) -> String {
        switch code {
        case 1: "Limited"
        case 2: "Full"
        default: "Unspecified"
        }
    }
}
