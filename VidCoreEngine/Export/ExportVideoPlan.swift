import CoreGraphics
import CoreVideo
import Foundation
import MediaCore

public struct ExportVideoPlan: Equatable, Sendable {
    /// The largest picture VideoToolbox's encoders take.
    public static let maximumSize = SIMD2(8192, 4320)

    public let width: Int
    public let height: Int
    public let color: ExportColor
    /// AVCOL_* codes written to the stream.
    let colorPrimaries: Int
    let colorTransfer: Int
    let colorSpace: Int
    let bitDepth: Int
    /// 4:2:2 for ProRes, 4:2:0 otherwise.
    let chroma422: Bool
    /// 4:2:0 chroma sited top left (co-sited with even rows/columns, kept from UHD HDR-style sources); otherwise left.
    let chromaTopLeft: Bool
    /// Exponent re-encoding display-referred (gamma 2.2) tone-mapped SDR as BT.1886 (gamma 2.4) video.
    let transferExponent: Float
    let gamut: OutputGamut
    let outputMode: OutputMode

    public init(settings: ExportSettings, source: ExportSource, geometry: VideoDisplayGeometry) {
        (width, height) = Self.size(settings.size, source: source, geometry: geometry)
        color = settings.color(for: source)
        switch color {
        case .pq, .dolbyVision:
            (colorPrimaries, colorTransfer, colorSpace) = (9, 16, 9)
            outputMode = .pq
            transferExponent = 1
            gamut = .displayP3
        case .hlg:
            (colorPrimaries, colorTransfer, colorSpace) = (9, 18, 9)
            outputMode = .hlg
            transferExponent = 1
            gamut = .displayP3
        case .sdr where source.isHDR:
            (colorPrimaries, colorTransfer, colorSpace) = (1, 1, 1)
            outputMode = .sdr
            // GIF is shown as sRGB, close enough to the draw's gamma 2.2 to leave as is.
            transferExponent = settings.container == .gif ? 1 : 2.2 / 2.4
            gamut = .bt709
        case .sdr where source.colorSpace == 10 && source.colorPrimaries == 9 && settings.container != .gif:
            // Encode BT.2020 R'G'B' recovered from constant-luminance source with the standard non-constant matrix.
            (colorPrimaries, colorTransfer, colorSpace) = (9, 1, 9)
            outputMode = .sdr
            transferExponent = 1
            gamut = .displayP3
        case .sdr:
            // SDR is drawn as the source's own R'G'B', so it keeps the source's primaries.
            let standardDefinition = source.height < 720
            let primaries = [1, 5, 6, 11, 12].contains(source.colorPrimaries)
                ? source.colorPrimaries : (standardDefinition ? 6 : 1)
            (colorPrimaries, colorTransfer, colorSpace) = (primaries, 1, standardDefinition ? 6 : 1)
            outputMode = .sdr
            transferExponent = 1
            gamut = .displayP3
        }
        if settings.container == .gif {
            bitDepth = 8
        } else {
            switch settings.videoCodec {
            case .h264: bitDepth = 8
            case .proRes422HQ: bitDepth = 10
            case .hevc, .copy: bitDepth = color.isHDR || source.bitDepth > 8 ? 10 : 8
            }
        }
        chroma422 = settings.videoCodec == .proRes422HQ
        chromaTopLeft = !chroma422 && settings.container != .gif && source.chromaLocation == Self.chromaLocationTopLeft
    }

    /// Output size for `size`, keeping displayed aspect ratio, in even pixels within `maximumSize`.
    static func size(
        _ size: ExportSize, source: ExportSource, geometry: VideoDisplayGeometry
    ) -> (width: Int, height: Int) {
        let aspect = geometry.aspectRatio.isFinite && geometry.aspectRatio > 0
            ? geometry.aspectRatio : Double(source.width) / Double(max(source.height, 1))
        let sourceHeight = max(1, geometry.screenshotHeight(width: source.width, height: source.height))
        var height: Double = switch size {
        case .source: sourceHeight
        case .scale(let factor): sourceHeight * max(factor, 0.01)
        case .height(let height): Double(height)
        case .width(let width): Double(width) / aspect
        }
        height = min(height, Double(maximumSize.y), Double(maximumSize.x) / aspect)
        func even(_ value: Double) -> Int { max(2, Int((value / 2).rounded()) * 2) }
        return (even(height * aspect), even(height))
    }

    static let chromaLocationLeft = 1
    static let chromaLocationTopLeft = 3

    /// The AVCHROMA_LOC_* code the conversion samples at.
    var chromaLocation: Int { chromaTopLeft ? Self.chromaLocationTopLeft : Self.chromaLocationLeft }

    var cvChromaLocation: CFString {
        chromaTopLeft ? kCVImageBufferChromaLocation_TopLeft : kCVImageBufferChromaLocation_Left
    }

    var renderColorSpace: CGColorSpace? {
        switch outputMode {
        case .pq: CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        case .hlg: CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        default: CGColorSpace(name: CGColorSpace.sRGB)
        }
    }

    var pixelFormat: OSType {
        switch (bitDepth, chroma422) {
        case (8, _): kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case (_, true): kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        default: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }
    }

    /// R'G'B' to Y' in [0, 1] and Cb, Cr in [-0.5, 0.5] for the stream's matrix.
    var rgbToYCbCr: simd_float3x3 {
        let (kr, kb): (Float, Float) = switch colorSpace {
        case 9: (0.2627, 0.0593)
        case 5, 6: (0.299, 0.114)
        default: (0.2126, 0.0722)
        }
        let kg = 1 - kr - kb
        return simd_float3x3(rows: [
            SIMD3(kr, kg, kb),
            SIMD3(-kr, -kg, 1 - kb) / (2 * (1 - kb)),
            SIMD3(1 - kr, -kg, -kb) / (2 * (1 - kr)),
        ])
    }

    // MARK: Core Video Tags

    var cvColorPrimaries: CFString {
        switch colorPrimaries {
        case 9: kCVImageBufferColorPrimaries_ITU_R_2020
        case 5: kCVImageBufferColorPrimaries_EBU_3213
        case 6: kCVImageBufferColorPrimaries_SMPTE_C
        case 11: kCVImageBufferColorPrimaries_DCI_P3
        case 12: kCVImageBufferColorPrimaries_P3_D65
        default: kCVImageBufferColorPrimaries_ITU_R_709_2
        }
    }

    var cvTransferFunction: CFString {
        switch colorTransfer {
        case 16: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case 18: kCVImageBufferTransferFunction_ITU_R_2100_HLG
        default: kCVImageBufferTransferFunction_ITU_R_709_2
        }
    }

    var cvYCbCrMatrix: CFString {
        switch colorSpace {
        case 9: kCVImageBufferYCbCrMatrix_ITU_R_2020
        case 5, 6: kCVImageBufferYCbCrMatrix_ITU_R_601_4
        default: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
    }
}

extension FFmpegMuxerVideoFormat {
    /// Timestamp scale shared by the muxer and the encoded samples it receives.
    static let encodedTimescale: Int32 = 90_000

    /// `frameRate` in thousandths; files can declare rates no `Int32` holds.
    static func frameRateNumerator(_ frameRate: Double) -> Int32 {
        Int32(min(max((frameRate * 1000).rounded(), 1), Double(Int32.max)))
    }

    static func encoded(
        codec: FFmpegMuxerVideoCodec, plan: ExportVideoPlan, source: ExportSource,
        frameRate: Double, rationalFrameDuration: (num: Int64, den: Int32)?
    ) -> FFmpegMuxerVideoFormat {
        let format = FFmpegMuxerVideoFormat()
        format.codec = codec
        format.width = Int32(plan.width)
        format.height = Int32(plan.height)
        format.timescale = encodedTimescale
        if let rationalFrameDuration {
            format.frameRateNumerator = rationalFrameDuration.den
            format.frameRateDenominator = Int32(clamping: rationalFrameDuration.num)
        } else if frameRate.isFinite, frameRate > 0 {
            format.frameRateNumerator = frameRateNumerator(frameRate)
            format.frameRateDenominator = 1000
        }
        format.colorPrimaries = Int32(plan.colorPrimaries)
        format.colorTransfer = Int32(plan.colorTransfer)
        format.colorSpace = Int32(plan.colorSpace)
        format.fullRange = false
        format.chromaLocation = Int32(plan.chromaLocation)
        format.bitDepth = Int32(plan.bitDepth)
        if plan.color == .dolbyVision {
            format.dolbyVisionConfiguration = DolbyVisionExport.configuration(
                width: plan.width, height: plan.height, frameRate: frameRate
            ).record
        }
        if plan.color.isHDR {
            format.masteringDisplayMaxLuminance = source.masteringDisplayMaxLuminance
            format.masteringDisplayMinLuminance = source.masteringDisplayMinLuminance
            format.maxContentLightLevel = UInt32(clamping: source.maxContentLightLevel)
            format.maxFrameAverageLightLevel = UInt32(clamping: source.maxFrameAverageLightLevel)
        }
        return format
    }
}
