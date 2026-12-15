import Foundation
import CoreMedia
import MKV
import MediaCore

enum MKVVP9CodecConfiguration {
    static func normalizedConfigurationData(
        rawExtradata: Data?,
        metadata: MKVVideoBitstreamMetadata?
    ) -> Data {
        if let rawExtradata, rawExtradata.count >= 12, rawExtradata.first == 1 {
            return rawExtradata
        }
        return synthesizedConfigurationData(metadata: metadata)
    }

    private static func synthesizedConfigurationData(
        metadata: MKVVideoBitstreamMetadata?
    ) -> Data {
        let bitDepth = UInt8(max(8, min(15, metadata?.bitDepthLuma ?? metadata?.bitDepthChroma ?? 8)))
        let chromaSubsampling = vp9ChromaSubsamplingCode(from: metadata?.chromaFormat)
        let profile = vp9ProfileCode(bitDepth: bitDepth, chromaSubsampling: chromaSubsampling, metadata: metadata)
        let level = UInt8(max(0, min(255, metadata?.levelIDC ?? 0)))
        let fullRange = (metadata?.fullRange ?? false) ? UInt8(1) : UInt8(0)
        let colorPrimaries = UInt8(max(0, min(255, metadata?.colorPrimariesCode ?? 2)))
        let transferCharacteristics = UInt8(max(0, min(255, metadata?.transferCharacteristicsCode ?? 2)))
        let matrixCoefficients = UInt8(max(0, min(255, metadata?.matrixCoefficientsCode ?? 2)))

        var data = Data(capacity: 12)
        data.append(1) // FullBox version
        data.append(0) // flags[23:16]
        data.append(0) // flags[15:8]
        data.append(0) // flags[7:0]
        data.append(profile)
        data.append(level)
        let packed = UInt8((Int(bitDepth) << 4) | (Int(chromaSubsampling) << 1) | Int(fullRange))
        data.append(packed)
        data.append(colorPrimaries)
        data.append(transferCharacteristics)
        data.append(matrixCoefficients)
        data.append(0) // codecInitializationDataSize (big-endian UInt16)
        data.append(0)
        return data
    }

    private static func vp9ChromaSubsamplingCode(from chromaFormat: Int?) -> UInt8 {
        switch chromaFormat {
        case 2:
            return 2 // 4:2:2
        case 3:
            return 3 // 4:4:4
        default:
            return 0 // 4:2:0 vertical
        }
    }

    private static func vp9ProfileCode(
        bitDepth: UInt8,
        chromaSubsampling: UInt8,
        metadata: MKVVideoBitstreamMetadata?
    ) -> UInt8 {
        let explicitProfile = metadata?.profileIDC ?? -1
        if explicitProfile >= 0 && explicitProfile <= 3 {
            return UInt8(explicitProfile)
        }
        if chromaSubsampling == 3 {
            return bitDepth > 8 ? 3 : 1
        }
        return bitDepth > 8 ? 2 : 0
    }
}

enum MKVVideoFormatDescriptionSupport {
    static func videoExtensions(
        from metadata: MKVVideoBitstreamMetadata?,
        includeHDRMetadata: Bool,
        defaultsToLeftChromaSiting: Bool = false
    ) -> [CFString: Any] {
        guard let metadata else { return [:] }
        var extensions: [CFString: Any] = [:]
        if let primaries = metadata.colorPrimariesCode.flatMap(ColorDescription.colorPrimaries) {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = primaries
        }
        if let tags = metadata.transferCharacteristicsCode.flatMap(ColorDescription.transferTags) {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = tags.function
            if let gamma = tags.gamma {
                extensions[kCMFormatDescriptionExtension_GammaLevel] = NSNumber(value: gamma)
            }
        }
        if let matrix = metadata.matrixCoefficientsCode.flatMap(ColorDescription.yCbCrMatrix) {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = matrix
        }
        if let fullRange = metadata.fullRange {
            extensions[kCMFormatDescriptionExtension_FullRangeVideo] = fullRange
        }
        extensions.merge(
            fieldExtensions(from: metadata),
            uniquingKeysWith: { _, new in new }
        )
        extensions.merge(
            chromaLocationExtensions(from: metadata, defaultsToLeft: defaultsToLeftChromaSiting),
            uniquingKeysWith: { _, new in new }
        )
        if let cleanAperture = cleanApertureExtension(from: metadata) {
            extensions[kCMFormatDescriptionExtension_CleanAperture] = cleanAperture
        }
        if let pixelAspectRatio = pixelAspectRatioExtension(from: metadata) {
            extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = pixelAspectRatio
        }
        if includeHDRMetadata, let mastering = metadata.masteringDisplay {
            extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] =
                mastering.payload
        }
        if includeHDRMetadata, let contentLight = metadata.contentLight {
            extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo] =
                contentLight.payload
        }
        return extensions
    }

    private static func pixelAspectRatioExtension(from metadata: MKVVideoBitstreamMetadata) -> [CFString: Any]? {
        guard let hSpacing = metadata.sampleAspectRatioNum,
              let vSpacing = metadata.sampleAspectRatioDen,
              hSpacing > 0,
              vSpacing > 0 else {
            return nil
        }
        return [
            kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: hSpacing,
            kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: vSpacing
        ]
    }

    private static func fieldExtensions(from metadata: MKVVideoBitstreamMetadata) -> [CFString: Any] {
        guard let interlaced = metadata.interlaced else {
            return [:]
        }
        if !interlaced {
            return [
                kCMFormatDescriptionExtension_FieldCount: 1
            ]
        }
        var extensions: [CFString: Any] = [kCMFormatDescriptionExtension_FieldCount: 2]
        if let topFieldFirst = metadata.topFieldFirst {
            extensions[kCMFormatDescriptionExtension_FieldDetail] =
                topFieldFirst
                ? kCMFormatDescriptionFieldDetail_TemporalTopFirst
                : kCMFormatDescriptionFieldDetail_TemporalBottomFirst
        }
        return extensions
    }

    /// Matroska siting wins; otherwise bitstream VUI siting is reported as Apple's MP4 reader does. H.264/HEVC 4:2:0
    /// without VUI siting is left sited (H.273 default), which Apple's MP4 reader also tags.
    private static func chromaLocationExtensions(
        from metadata: MKVVideoBitstreamMetadata, defaultsToLeft: Bool
    ) -> [CFString: Any] {
        if let chromaLocation = chromaLocationCFString(
            horizontalSiting: metadata.chromaSitingHorz,
            verticalSiting: metadata.chromaSitingVert
        ) {
            return [
                kCMFormatDescriptionExtension_ChromaLocationTopField: chromaLocation,
                kCMFormatDescriptionExtension_ChromaLocationBottomField: chromaLocation
            ]
        }
        // Chroma siting only applies to 4:2:0.
        guard metadata.chromaFormat == nil || metadata.chromaFormat == 1,
              let top = metadata.bitstreamChromaLocationTop.flatMap(chromaLocationCFString(sampleLocationType:))
                ?? (defaultsToLeft && metadata.chromaFormat == 1 ? kCMFormatDescriptionChromaLocation_Left : nil) else {
            return [:]
        }
        let bottom = metadata.bitstreamChromaLocationBottom.flatMap(chromaLocationCFString(sampleLocationType:)) ?? top
        return [
            kCMFormatDescriptionExtension_ChromaLocationTopField: top,
            kCMFormatDescriptionExtension_ChromaLocationBottomField: bottom
        ]
    }

    /// H.264/HEVC `chroma_sample_loc_type` (H.273 chroma location).
    static func chromaLocationCFString(sampleLocationType: Int) -> CFString? {
        switch sampleLocationType {
        case 0: return kCMFormatDescriptionChromaLocation_Left
        case 1: return kCMFormatDescriptionChromaLocation_Center
        case 2: return kCMFormatDescriptionChromaLocation_TopLeft
        case 3: return kCMFormatDescriptionChromaLocation_Top
        case 4: return kCMFormatDescriptionChromaLocation_BottomLeft
        case 5: return kCMFormatDescriptionChromaLocation_Bottom
        default: return nil
        }
    }

    private static func chromaLocationCFString(horizontalSiting: Int?, verticalSiting: Int?) -> CFString? {
        switch (horizontalSiting, verticalSiting) {
        case (1, 1): return kCMFormatDescriptionChromaLocation_TopLeft
        case (1, 2): return kCMFormatDescriptionChromaLocation_Left
        case (2, 1): return kCMFormatDescriptionChromaLocation_Top
        case (2, 2): return kCMFormatDescriptionChromaLocation_Center
        default: return nil
        }
    }

    private static func cleanApertureExtension(from metadata: MKVVideoBitstreamMetadata) -> [CFString: Any]? {
        guard let cleanWidth = metadata.cleanApertureWidth, cleanWidth > 0,
              let cleanHeight = metadata.cleanApertureHeight, cleanHeight > 0 else {
            return nil
        }
        return [
            kCMFormatDescriptionKey_CleanApertureWidth: Int(cleanWidth),
            kCMFormatDescriptionKey_CleanApertureHeight: Int(cleanHeight),
            kCMFormatDescriptionKey_CleanApertureHorizontalOffset: metadata.cleanApertureHorizontalOffset ?? 0.0,
            kCMFormatDescriptionKey_CleanApertureVerticalOffset: metadata.cleanApertureVerticalOffset ?? 0.0
        ]
    }
}
