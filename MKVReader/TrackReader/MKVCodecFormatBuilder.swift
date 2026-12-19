import Foundation
import MediaCore
import CoreMedia
import AudioToolbox
import MKV

/// No host state or sample delivery.
enum MKVCodecFormatBuilder {
    struct VideoFormatRequest {
        let model: MKVTrackModel
        let extradata: Data?
        let width: Int32
        let height: Int32
        var settings = MCReaderCodecSettings()
    }

    struct AudioFormatRequest {
        let model: MKVTrackModel
        let codecName: String
        let extradata: Data?
        let parsedAACSampleRate: Double?
        let eac3SampleEntryData: Data?
        let sampleRateValue: Double
        let channelsValue: UInt32
        let samplesPerFrameValue: Int
        let samples: [MKVSampleModel]
        let rawMagicCookie: Data?
        let wrappedMagicCookie: Data?
    }

    static func makeVideoFormatDescription(from request: VideoFormatRequest) throws -> CMFormatDescription {
        guard let fourcc = request.model.fourcc,
              let codecType = fourcc.fourCharCode else {
            throw NSError(domain: "MKVError", code: 4)
        }
        let fourccLower = fourcc.lowercased()
        let extradata = request.extradata
        let resolvedVideoMetadata = request.model.videoMetadata ?? request.model.containerVideoMetadata
        let atomKey = sampleDescriptionAtomKey(for: fourccLower)

        var sampleDescriptionAtoms: [String: Data] = [:]
        if let atomKey {
            if atomKey == "vpcC" {
                sampleDescriptionAtoms[atomKey] = MKVVP9CodecConfiguration.normalizedConfigurationData(
                    rawExtradata: extradata,
                    metadata: resolvedVideoMetadata
                )
            } else if let extradata {
                sampleDescriptionAtoms[atomKey] = extradata
            }
        }
        let isDolbyVisionSampleEntry =
            fourccLower.starts(with: "dvh") || fourccLower.starts(with: "dvhe")
        if isDolbyVisionSampleEntry,
           let dolbyVisionConfigurationData = request.model.dolbyVisionConfigurationData,
           let configuration = DolbyVisionConfiguration(record: dolbyVisionConfigurationData) {
            sampleDescriptionAtoms[configuration.boxType] = configuration.record
        }

        var extensions: [CFString: Any] = [:]
        if !sampleDescriptionAtoms.isEmpty {
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = sampleDescriptionAtoms
        }
        extensions.merge(
            MKVVideoFormatDescriptionSupport.videoExtensions(
                from: resolvedVideoMetadata,
                includeHDRMetadata: true,
                defaultsToLeftChromaSiting: [
                    kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_DolbyVisionHEVC
                ].contains(codecType)
            ),
            uniquingKeysWith: { _, new in new }
        )

        // Keep container metadata standard. Route only the reader's compressed
        // samples to the matching entries in Support/VideoDecoder.plist.
        let outputType: CMVideoCodecType
        switch codecType {
        case kCMVideoCodecType_VP9 where !request.settings.standardVP9: outputType = 0x56433039 // VC09
        case kCMVideoCodecType_AV1 where !request.settings.standardAV1: outputType = 0x56434131 // VCA1
        default: outputType = codecType
        }
        var formatDescription: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: outputType,
            width: request.width,
            height: request.height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &formatDescription
        )
        guard status == noErr, let formatDescription else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return formatDescription
    }

    static func makeAudioFormatDescription(from request: AudioFormatRequest) throws -> CMFormatDescription {
        let resolvedFourCC = request.model.fourcc ?? MKVAudioFormatPolicy.inferredAudioFourCC(from: request.codecName)
        guard let fourccString = resolvedFourCC else {
            throw NSError(domain: "MKVError", code: 5)
        }

        let formatID: AudioFormatID
        if fourccString == "mp4a" {
            formatID = kAudioFormatMPEG4AAC
        } else if let code = fourccString.fourCharCode {
            formatID = AudioFormatID(code)
        } else {
            throw NSError(domain: "MKVError", code: 5)
        }

        if formatID == kAudioFormatEnhancedAC3,
           let eac3SampleEntryData = request.eac3SampleEntryData {
            var formatDescription: CMAudioFormatDescription?
            let status = eac3SampleEntryData.withUnsafeBytes { buffer -> OSStatus in
                guard let baseAddress = buffer.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                return CMAudioFormatDescriptionCreateFromBigEndianSoundDescriptionData(
                    allocator: kCFAllocatorDefault,
                    bigEndianSoundDescriptionData: baseAddress,
                    size: eac3SampleEntryData.count,
                    flavor: .isoFamily,
                    formatDescriptionOut: &formatDescription
                )
            }
            guard status == noErr, let formatDescription else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            return formatDescription
        }

        let framesPerPacket: UInt32 = {
            switch formatID {
            case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD, kAudioFormatMPEG4AAC_ELD_SBR:
                return MKVAudioFormatPolicy.aacSamplesPerFrame(from: request.rawMagicCookie)
            case kAudioFormatOpus:
                return 0 // Opus packet duration comes from each packet TOC.
            case kAudioFormatEnhancedAC3:
                if let inferred = MKVAudioFormatPolicy.inferredEAC3FramesPerPacket(sampleRate: request.sampleRateValue, samples: request.samples) {
                    return inferred
                }
                if request.samplesPerFrameValue > 0 {
                    return UInt32(request.samplesPerFrameValue)
                }
                return 0
            default:
                return UInt32(max(
                    0,
                    request.samplesPerFrameValue > 0
                        ? request.samplesPerFrameValue
                        : Int(MKVAudioFormatPolicy.defaultFramesPerPacket(for: formatID))
                ))
            }
        }()

        let sampleRate: Double = {
            switch formatID {
            case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD, kAudioFormatMPEG4AAC_ELD_SBR:
                return request.parsedAACSampleRate ?? request.sampleRateValue
            default:
                return request.sampleRateValue
            }
        }()

        var asbd: AudioStreamBasicDescription
        if formatID == kAudioFormatLinearPCM {
            let isFloat = MKVAudioFormatPolicy.isFloatingPointPCM(codecName: request.codecName)
            let isBigEndian = MKVAudioFormatPolicy.isBigEndianPCM(codecName: request.codecName)
            let bits = request.model.audioBitDepth ?? (isFloat ? 32 : 16)
            guard (8...64).contains(bits), bits % 8 == 0 else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kCMFormatDescriptionError_InvalidParameter))
            }
            let bytesPerSample = bits / 8
            let (bytesPerFrame, overflow) = max(1, request.channelsValue).multipliedReportingOverflow(by: bytesPerSample)
            guard !overflow else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kCMFormatDescriptionError_InvalidParameter))
            }
            var flags = kAudioFormatFlagIsPacked
            if isFloat {
                flags |= kAudioFormatFlagIsFloat
            } else {
                flags |= kAudioFormatFlagIsSignedInteger
            }
            if isBigEndian {
                flags |= kAudioFormatFlagIsBigEndian
            }
            asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: formatID,
                mFormatFlags: flags,
                mBytesPerPacket: bytesPerFrame,
                mFramesPerPacket: 1,
                mBytesPerFrame: bytesPerFrame,
                mChannelsPerFrame: request.channelsValue,
                mBitsPerChannel: bits,
                mReserved: 0
            )
        } else {
            asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: formatID,
                mFormatFlags: 0,
                mBytesPerPacket: 0,
                mFramesPerPacket: framesPerPacket,
                mBytesPerFrame: 0,
                mChannelsPerFrame: request.channelsValue,
                mBitsPerChannel: 0,
                mReserved: 0
            )
        }

        var formatDescription: CMFormatDescription?
        var layout = inferredAudioChannelLayout(for: request.channelsValue)
        let status: OSStatus
        if layout != nil {
            status = withUnsafePointer(to: &layout!) { layoutPtr in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: MemoryLayout<AudioChannelLayout>.size,
                    layout: layoutPtr,
                    magicCookieSize: request.wrappedMagicCookie?.count ?? 0,
                    magicCookie: request.wrappedMagicCookie.map { [UInt8]($0) },
                    extensions: nil,
                    formatDescriptionOut: &formatDescription
                )
            }
        } else {
            status = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: request.wrappedMagicCookie?.count ?? 0,
                magicCookie: request.wrappedMagicCookie.map { [UInt8]($0) },
                extensions: nil,
                formatDescriptionOut: &formatDescription
            )
        }
        guard status == noErr, let formatDescription else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return formatDescription
    }

    private static func inferredAudioChannelLayout(for channels: UInt32) -> AudioChannelLayout? {
        guard channels > 0 else { return nil }
        let tag: AudioChannelLayoutTag
        switch channels {
        case 1:
            tag = kAudioChannelLayoutTag_Mono
        case 2:
            tag = kAudioChannelLayoutTag_Stereo
        case 3:
            tag = kAudioChannelLayoutTag_MPEG_3_0_A
        case 4:
            tag = kAudioChannelLayoutTag_Quadraphonic
        case 5:
            tag = kAudioChannelLayoutTag_MPEG_5_0_A
        case 6:
            tag = kAudioChannelLayoutTag_MPEG_5_1_A
        case 7:
            tag = kAudioChannelLayoutTag_MPEG_6_1_A
        case 8:
            tag = kAudioChannelLayoutTag_MPEG_7_1_C
        default:
            tag = kAudioChannelLayoutTag_Unknown | channels
        }
        return AudioChannelLayout(
            mChannelLayoutTag: tag,
            mChannelBitmap: AudioChannelBitmap(rawValue: 0),
            mNumberChannelDescriptions: 0,
            mChannelDescriptions: AudioChannelDescription()
        )
    }

    private static func sampleDescriptionAtomKey(for fourccLower: String) -> String? {
        if fourccLower.starts(with: "avc") {
            return "avcC"
        }
        if fourccLower.starts(with: "hvc")
            || fourccLower.starts(with: "hev")
            || fourccLower.starts(with: "dvh")
            || fourccLower.starts(with: "dvhe") {
            return "hvcC"
        }
        if fourccLower == "av01" { return "av1C" }
        if fourccLower.starts(with: "vp09") {
            return "vpcC"
        }
        return nil
    }
}
