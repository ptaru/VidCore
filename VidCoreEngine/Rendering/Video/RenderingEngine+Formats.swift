import CoreImage
import CoreVideo
import IOSurface
import MediaCore
@preconcurrency import Metal
import QuartzCore
import simd

// MARK: - Format Descriptions

/// Matches `BwdifParameters` in Deinterlace.metal.
struct BwdifParameters {
    var keptField: Int32
    var keepsFirstField: Int32
    var spatialOnly: Int32
    var codeScale: Float
    var maxCode: Int32
    var weave: Int32
    var spatialInMotion: Int32
}

struct PipelineKey: Hashable {
    let layout: UInt32
    let signal: UInt32
    let outputMode: UInt32
    let pixelFormat: MTLPixelFormat
    /// `VIDEO_DITHER_*`.
    let dither: UInt32
    let lut: Bool
    /// Mixes over the target at the encoder's blend color alpha (smooth motion).
    let blends: Bool
    var constantLuminance = false
}

/// Output color encoding (`VIDEO_OUTPUT_*`).
enum OutputMode: UInt32 {
    case sdr = 0
    case extendedLinear = 1
    case pq = 2
    case hlg = 3

    init(target: RenderTarget) {
        if let mode = target.outputMode {
            self = mode
        } else if target.colorSpace?.name == CGColorSpace.itur_2100_PQ {
            self = .pq
        } else if target.colorSpace?.name == CGColorSpace.itur_2100_HLG {
            self = .hlg
        } else if target.texture.pixelFormat == .rgba16Float {
            self = .extendedLinear
        } else {
            self = .sdr
        }
    }

    var labelSuffix: String {
        switch self {
        case .sdr: return " → SDR"
        case .extendedLinear: return " → EDR"
        case .pq: return " → PQ"
        case .hlg: return " → HLG"
        }
    }
}

/// The transfer characteristic a frame is decoded with (`VIDEO_SIGNAL_*`).
enum Signal: UInt32 {
    case sdr = 0
    case pq = 1
    case hlg = 2
    case doVi = 3

    init(_ frame: VideoFrame) {
        if frame.needsIPTReshaping {
            self = .doVi
        } else if frame.colorTransfer == 18 {
            self = .hlg
        } else if frame.colorTransfer == 16 || frame.doviProfile == 5 {
            // Profile 5 without an RPU has no compatible base layer; PQ is the closest.
            self = .pq
        } else {
            self = .sdr
        }
    }

    var label: String {
        switch self {
        case .sdr: return "SDR"
        case .pq: return "HDR10"
        case .hlg: return "HLG"
        case .doVi: return "Dolby Vision P5"
        }
    }
}

enum YCbCrMatrix {
    case bt601
    case bt709
    case smpte240M
    case bt2020
    case bt2020Constant

    init(_ pixelBuffer: CVPixelBuffer, hints: VideoColorHints, signal: Signal) {
        if CVBufferHasAttachment(pixelBuffer, ColorDescription.bt2020ConstantLuminanceKey) {
            self = .bt2020Constant
            return
        }
        if let tag = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil)
            as? String
        {
            if tag == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String {
                self = .bt2020
                return
            }
            if tag == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String {
                self = .bt709
                return
            }
            if tag == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String {
                self = .bt601
                return
            }
            if tag == kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String {
                self = .smpte240M
                return
            }
        }
        switch hints.matrix {
        case 1: self = .bt709
        case 5, 6: self = .bt601
        case 7: self = .smpte240M
        case 9: self = .bt2020
        case 10: self = .bt2020Constant
        default:
            if signal != .sdr {
                self = .bt2020
            } else {
                // Untagged: SD resolutions are BT.601, everything else BT.709.
                self = hints.height > 0 && hints.height <= 576 ? .bt601 : .bt709
            }
        }
    }

    var coefficients: (kr: Float, kb: Float) {
        switch self {
        case .bt601: return (0.299, 0.114)
        case .bt709: return (0.2126, 0.0722)
        case .smpte240M: return (0.212, 0.087)
        case .bt2020, .bt2020Constant: return (0.2627, 0.0593)
        }
    }

    var label: String {
        switch self {
        case .bt601: return "BT.601"
        case .bt709: return "BT.709"
        case .smpte240M: return "SMPTE 240M"
        case .bt2020: return "BT.2020"
        case .bt2020Constant: return "BT.2020 CL"
        }
    }
}

/// Plane layout and sample encoding of a supported pixel buffer format.
struct PlaneFormat {
    /// Matches `VIDEO_LAYOUT_*` in VideoShaderTypes.h.
    enum Layout: UInt32 {
        case biplanar = 0
        case triplanar = 1
        case packed = 2
        /// The processing chain's R'G'B' texture.
        case rgb = 3
    }

    let layout: Layout
    /// Significant bits per sample.
    let bitDepth: Int
    /// Storage bits per sample. Private high-depth planar samples are low-aligned.
    let containerBits: Int
    /// The range the format encodes, or `nil` when the format leaves it unspecified.
    let isFullRange: Bool?

    init?(_ format: OSType) {
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
            self.init(.biplanar, bitDepth: 8, containerBits: 8, isFullRange: false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            self.init(.biplanar, bitDepth: 8, containerBits: 8, isFullRange: true)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            self.init(.biplanar, bitDepth: 10, containerBits: 16, isFullRange: false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            self.init(.biplanar, bitDepth: 10, containerBits: 16, isFullRange: true)
        case kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange,
            kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            self.init(.biplanar, bitDepth: 16, containerBits: 16, isFullRange: false)
        case kCVPixelFormatType_420YpCbCr8Planar:
            self.init(.triplanar, bitDepth: 8, containerBits: 8, isFullRange: nil)
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange:
            self.init(.triplanar, bitDepth: 8, containerBits: 8, isFullRange: true)
        default:
            let depth = Int(FFmpegVideoFrame.privatePlanarDepth(format))
            guard depth > 0 else { return nil }
            self.init(.triplanar, bitDepth: depth, containerBits: depth == 8 ? 8 : 16,
                      isFullRange: FFmpegVideoFrame.privatePlanarFullRange(format))
        }
    }

    init(_ layout: Layout, bitDepth: Int, containerBits: Int, isFullRange: Bool?) {
        self.layout = layout
        self.bitDepth = bitDepth
        self.containerBits = containerBits
        self.isFullRange = isFullRange
    }

    func componentFormat(channels: Int) -> MTLPixelFormat {
        switch (containerBits, channels) {
        case (8, 1): return .r8Unorm
        case (8, _): return .rg8Unorm
        case (_, 1): return .r16Unorm
        default: return .rg16Unorm
        }
    }

    /// Match the scale used by image analysis and filters on MSB-aligned planes.
    var sampleScale: Float {
        layout == .triplanar ? Float(1 << (containerBits - bitDepth)) : 1
    }

    /// Multiplier from a normalized texture sample to the integer code value.
    var codeScale: Float {
        if containerBits == 8 { return 255 }
        if layout == .triplanar { return 65535 }
        return 65535 / Float(1 << (16 - bitDepth))
    }

    var maxCode: Float {
        Float((1 << bitDepth) - 1)
    }

    /// Affine map to R'G'B', or to range-expanded components for the nonlinear CL shader.
    func conversion(
        matrix: YCbCrMatrix, fullRange: Bool, constantLuminance: Bool = false
    ) -> (simd_float3x3, SIMD3<Float>) {
        let yBlack: Float
        let yRange: Float
        let chromaMid: Float
        let chromaRange: Float
        if fullRange {
            yBlack = 0
            yRange = maxCode
            chromaMid = Float(1 << (bitDepth - 1))
            chromaRange = maxCode
        } else {
            let step = Float(1 << (bitDepth - 8))
            yBlack = 16 * step
            yRange = 219 * step
            chromaMid = 128 * step
            chromaRange = 224 * step
        }

        let scale = SIMD3(codeScale / yRange, codeScale / chromaRange, codeScale / chromaRange)
        let bias = SIMD3(-yBlack / yRange, -chromaMid / chromaRange, -chromaMid / chromaRange)
        if constantLuminance { return (simd_float3x3(diagonal: scale), bias) }

        let (kr, kb) = matrix.coefficients
        let kg = 1 - kr - kb
        let ycbcrToRGB = simd_float3x3(columns: (
            SIMD3(1, 1, 1),
            SIMD3(0, -2 * kb * (1 - kb) / kg, 2 * (1 - kb)),
            SIMD3(2 * (1 - kr), -2 * kr * (1 - kr) / kg, 0)
        ))
        let scaled = simd_float3x3(columns: (
            ycbcrToRGB.columns.0 * scale.x,
            ycbcrToRGB.columns.1 * scale.y,
            ycbcrToRGB.columns.2 * scale.z
        ))
        return (scaled, ycbcrToRGB * bias)
    }
}
