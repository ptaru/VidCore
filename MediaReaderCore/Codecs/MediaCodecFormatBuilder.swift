import Foundation
import MediaCore
import CoreMedia
import AudioToolbox

/// Pure format construction; no host state or sample delivery.
public enum MediaCodecFormatBuilder {
    public struct VideoFormatRequest {
        public let model: MediaTrackModel
        public let extradata: Data?
        public let width: Int32
        public let height: Int32
        public var settings: MCReaderCodecSettings

        public init(model: MediaTrackModel, extradata: Data?, width: Int32, height: Int32, settings: MCReaderCodecSettings = MCReaderCodecSettings()) {
            self.model = model
            self.extradata = extradata
            self.width = width
            self.height = height
            self.settings = settings
        }
    }

    public struct AudioFormatRequest {
        public let model: MediaTrackModel
        public let codecName: String
        public let extradata: Data?
        public let parsedAACSampleRate: Double?
        public let eac3SampleEntryData: Data?
        public let sampleRateValue: Double
        public let channelsValue: UInt32
        public let samplesPerFrameValue: Int
        public let samples: [MediaSample]
        public let rawMagicCookie: Data?
        public let wrappedMagicCookie: Data?

        public init(model: MediaTrackModel, codecName: String, extradata: Data?, parsedAACSampleRate: Double?, eac3SampleEntryData: Data?, sampleRateValue: Double, channelsValue: UInt32, samplesPerFrameValue: Int, samples: [MediaSample], rawMagicCookie: Data?, wrappedMagicCookie: Data?) {
            self.model = model
            self.codecName = codecName
            self.extradata = extradata
            self.parsedAACSampleRate = parsedAACSampleRate
            self.eac3SampleEntryData = eac3SampleEntryData
            self.sampleRateValue = sampleRateValue
            self.channelsValue = channelsValue
            self.samplesPerFrameValue = samplesPerFrameValue
            self.samples = samples
            self.rawMagicCookie = rawMagicCookie
            self.wrappedMagicCookie = wrappedMagicCookie
        }
    }

    public static func makeVideoFormatDescription(from request: VideoFormatRequest) throws -> CMFormatDescription {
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
                sampleDescriptionAtoms[atomKey] = MediaVP9CodecConfiguration.normalizedConfigurationData(
                    rawExtradata: extradata,
                    metadata: resolvedVideoMetadata
                )
            } else if let extradata {
                sampleDescriptionAtoms[atomKey] = extradata
            }
        }
        for (key, value) in request.model.additionalSampleDescriptionAtoms where sampleDescriptionAtoms[key] == nil {
            sampleDescriptionAtoms[key] = value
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
        if let verbatim = request.model.verbatimISOSampleEntry {
            extensions["VerbatimISOSampleEntry" as CFString] = verbatim
        }
        extensions.merge(
            MediaVideoFormatDescriptionSupport.videoExtensions(
                from: resolvedVideoMetadata,
                includeHDRMetadata: true,
                defaultsToLeftChromaSiting: [
                    kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_DolbyVisionHEVC
                ].contains(codecType)
            ),
            uniquingKeysWith: { _, new in new }
        )

        // Keep container codec standard; private fourccs route compressed samples to Support/VideoDecoder.plist.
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

    public static func makeAudioFormatDescription(from request: AudioFormatRequest) throws -> CMFormatDescription {
        let resolvedFourCC = request.model.fourcc ?? MediaAudioFormatPolicy.inferredAudioFourCC(from: request.codecName)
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

        // An (E-)AC-3 sample entry gives Core Media the speakers the bitstream names, as for an MP4 file.
        if formatID == kAudioFormatEnhancedAC3 || formatID == kAudioFormatAC3,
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

        let flac = formatID == kAudioFormatFLAC
            ? request.extradata.flatMap(MediaAudioFormatPolicy.flacConfiguration)
            : nil
        let magicCookie = flac?.cookie ?? request.wrappedMagicCookie

        let framesPerPacket: UInt32 = {
            if let flac { return flac.framesPerPacket }
            switch formatID {
            case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD, kAudioFormatMPEG4AAC_ELD_SBR:
                return MediaAudioFormatPolicy.aacSamplesPerFrame(from: request.rawMagicCookie)
            case kAudioFormatOpus:
                return 0 // Opus packet duration comes from each packet TOC.
            case kAudioFormatEnhancedAC3:
                if let inferred = MediaAudioFormatPolicy.inferredEAC3FramesPerPacket(sampleRate: request.sampleRateValue, samples: request.samples) {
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
                        : Int(MediaAudioFormatPolicy.defaultFramesPerPacket(for: formatID))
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
            let isFloat = MediaAudioFormatPolicy.isFloatingPointPCM(codecName: request.codecName)
            let isBigEndian = MediaAudioFormatPolicy.isBigEndianPCM(codecName: request.codecName)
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
                mFormatFlags: flac?.formatFlags ?? 0,
                mBytesPerPacket: 0,
                mFramesPerPacket: framesPerPacket,
                mBytesPerFrame: 0,
                mChannelsPerFrame: request.channelsValue,
                mBitsPerChannel: 0,
                mReserved: 0
            )
        }

        var formatDescription: CMFormatDescription?
        let layout = audioChannelLayout(for: formatID, request: request)
        var audioExtensions: [CFString: Any] = [:]
        if !request.model.additionalSampleDescriptionAtoms.isEmpty {
            audioExtensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] =
                request.model.additionalSampleDescriptionAtoms
        }
        if let verbatim = request.model.verbatimISOSampleEntry {
            audioExtensions["VerbatimISOSampleEntry" as CFString] = verbatim
        }
        let extensionDictionary: CFDictionary? = audioExtensions.isEmpty ? nil : audioExtensions as CFDictionary
        let status = (layout ?? Data()).withUnsafeBytes { layoutBytes in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: layoutBytes.count,
                layout: layoutBytes.baseAddress?.assumingMemoryBound(to: AudioChannelLayout.self),
                magicCookieSize: magicCookie?.count ?? 0,
                magicCookie: magicCookie.map { [UInt8]($0) },
                extensions: extensionDictionary,
                formatDescriptionOut: &formatDescription
            )
        }
        guard status == noErr, let formatDescription else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return formatDescription
    }

    /// Channel layout in decoder delivery order; each codec has its own channel order, so count alone is insufficient.
    private static func audioChannelLayout(for formatID: AudioFormatID, request: AudioFormatRequest) -> Data? {
        let channels = request.channelsValue
        guard channels > 0 else { return nil }
        var tag = MediaAudioFormatPolicy.channelLayoutTag(for: formatID, channels: channels)
        var bitmap = AudioChannelBitmap(rawValue: 0)
        if formatID == kAudioFormatFLAC, let extradata = request.extradata,
           let flac = MediaAudioFormatPolicy.flacChannelLayout(extradata, channels: channels) {
            (tag, bitmap) = (flac.tag, flac.bitmap)
        }
        // AAC's channel configuration or program config element says more than the count.
        if formatID == kAudioFormatMPEG4AAC, let cookie = request.wrappedMagicCookie,
           let configured = MediaAudioFormatPolicy.aacChannelLayoutTag(esds: cookie, channels: channels) {
            tag = configured
        }
        // Opus mapping family 1 (byte 18 of OpusHead) is in Vorbis order.
        if formatID == kAudioFormatOpus, let head = request.extradata, head.count > 18,
           head[head.startIndex + 18] == 1,
           let vorbis = MediaAudioFormatPolicy.vorbisChannelLayoutTag(channels: channels) {
            tag = vorbis
        }
        var layout = AudioChannelLayout(mChannelLayoutTag: tag, mChannelBitmap: bitmap,
                                        mNumberChannelDescriptions: 0, mChannelDescriptions: AudioChannelDescription())
        return withUnsafeBytes(of: &layout) { Data($0) }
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
