import Foundation
import MediaCore
import os
import MediaReaderCore

struct EBMLTrackParser {
    /// Accept zlib content compression (ContentCompAlgo 0); only the engine's demuxer opts in because the MediaExtension reader cannot inflate.
    var allowsZlibCompression = false

    struct TrackDescriptor {
        let trackNumber: Int
        let trackType: MKVTrackType
        let codecID: String
        let languageTag: String?
        /// The legacy ISO 639-2 Language element alone, as libavformat reports it.
        let legacyLanguage: String?
        let title: String?
        let width: Int32
        let height: Int32
        let extradata: Data?
        let strippedHeader: Data?
        let dolbyVisionConfigurationData: Data?
        let fourcc: String?
        let nominalFPS: Double?
        let frameDurationNanoseconds: Int64?
        let sampleRate: Double?
        let channels: UInt32?
        let audioBitDepth: UInt32?
        let samplesPerFrame: Int?
        let codecDelaySeconds: Double?
        let seekPreRollSeconds: Double?
        let isEnabledTrack: Bool
        let isDefaultTrack: Bool
        let isForcedTrack: Bool
        let isHearingImpairedTrack: Bool
        let containerVideoMetadata: MKVVideoBitstreamMetadata?
        /// Blocks are zlib-compressed (see `allowsZlibCompression`); CodecPrivate is already inflated.
        var isZlibCompressed = false
        /// SamplingFrequency and OutputSamplingFrequency as written (`sampleRate` is resolved).
        var samplingFrequency: Double?
        var outputSamplingFrequency: Double?
    }

    private enum ContentEncoding {
        case strippedHeader(Data)
        case zlib(compressesPrivate: Bool)
    }

    private struct UnsupportedContentEncoding: Error {
        let reason: String
    }

    enum ID: Int64 {
        case trackEntry = 0xAE
        case trackNumber = 0xD7
        case trackType = 0x83
        case flagEnabled = 0xB9
        case flagDefault = 0x88
        case flagForced = 0x55AA
        case flagHearingImpaired = 0x55AB
        case name = 0x536E
        case language = 0x22B59C
        case languageIETF = 0x22B59D
        case codecID = 0x86
        case codecPrivate = 0x63A2
        case contentEncodings = 0x6D80
        case contentEncoding = 0x6240
        case contentEncodingOrder = 0x5031
        case contentEncodingScope = 0x5032
        case contentEncodingType = 0x5033
        case contentCompression = 0x5034
        case contentCompAlgo = 0x4254
        case contentCompSettings = 0x4255
        case blockAdditionMapping = 0x41E4
        case blockAddIDType = 0x41E7
        case blockAddIDExtraData = 0x41ED
        case codecDelay = 0x56AA
        case seekPreRoll = 0x56BB
        case defaultDuration = 0x23E383
        case video = 0xE0
        case pixelWidth = 0xB0
        case pixelHeight = 0xBA
        case flagInterlaced = 0x9A
        case fieldOrder = 0x9D
        case displayWidth = 0x54B0
        case displayHeight = 0x54BA
        case displayUnit = 0x54B2
        case colour = 0x55B0
        case projection = 0x7670
        case projectionPoseYaw = 0x7673
        case projectionPosePitch = 0x7674
        case projectionPoseRoll = 0x7675
        case matrixCoefficients = 0x55B1
        case bitsPerChannel = 0x55B2
        case chromaSitingHorz = 0x55B7
        case chromaSitingVert = 0x55B8
        case range = 0x55B9
        case transferCharacteristics = 0x55BA
        case primaries = 0x55BB
        case maxCLL = 0x55BC
        case maxFALL = 0x55BD
        case masteringMetadata = 0x55D0
        case primaryRChromaticityX = 0x55D1
        case primaryRChromaticityY = 0x55D2
        case primaryGChromaticityX = 0x55D3
        case primaryGChromaticityY = 0x55D4
        case primaryBChromaticityX = 0x55D5
        case primaryBChromaticityY = 0x55D6
        case whitePointChromaticityX = 0x55D7
        case whitePointChromaticityY = 0x55D8
        case luminanceMax = 0x55D9
        case luminanceMin = 0x55DA
        case audio = 0xE1
        case samplingFreq = 0xB5
        case outputSamplingFreq = 0x78B5
        case channels = 0x9F
        case bitDepth = 0x6264
    }

    private enum MatroskaTrackType: UInt64 {
        case video = 0x01
        case audio = 0x02
        case subtitle = 0x11
    }

    struct Reader: EBMLVINTReading {
        let data: Data
        var offset: Int = 0

        mutating func readVINTByte() throws -> UInt8 {
            guard offset < data.count else { throw MKVProviderError.invalidData("Unexpected EOF reading VINT") }
            defer { offset += 1 }
            return data[offset]
        }

        mutating func readUInt(size: Int) throws -> UInt64 {
            guard size >= 0, offset + size <= data.count else { throw MKVProviderError.invalidData("Short read") }
            var val: UInt64 = 0
            for i in 0..<size { val = (val << 8) | UInt64(data[offset + i]) }
            offset += size
            return val
        }

        mutating func readFloat(size: Int) throws -> Double {
            guard size >= 0, offset + size <= data.count else { throw MKVProviderError.invalidData("Short read") }
            if size == 4 {
                let val = UInt32(try readUInt(size: size))
                return Double(Float32(bitPattern: val))
            }
            if size == 8 {
                let val = try readUInt(size: size)
                return Float64(bitPattern: val)
            }
            offset += size
            return 0
        }

        mutating func readData(size: Int) throws -> Data {
            guard size >= 0, offset + size <= data.count else { throw MKVProviderError.invalidData("Short read") }
            let out = data.subdata(in: offset..<(offset + size))
            offset += size
            return out
        }

        mutating func seek(to newOffset: Int) {
            offset = min(max(0, newOffset), data.count)
        }
    }

    func finitePayloadSize(
        _ sizeVINT: (value: Int64, length: Int, rawID: Int64),
        context: String
    ) throws -> Int {
        if EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) {
            throw MKVProviderError.invalidData("Unknown-sized element not supported in \(context)")
        }
        guard sizeVINT.value >= 0, sizeVINT.value <= Int64(Int.max) else {
            throw MKVProviderError.invalidData("Invalid element size in \(context)")
        }
        return Int(sizeVINT.value)
    }

    func checkedDataEnd(offset: Int, size: Int, context: String) throws -> Int {
        let (dataEnd, overflowed) = offset.addingReportingOverflow(size)
        guard !overflowed else {
            throw MKVProviderError.invalidData("Element size overflow in \(context)")
        }
        return dataEnd
    }

    private func checkedInt(from raw: UInt64, context: String) throws -> Int {
        guard raw <= UInt64(Int.max) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return Int(raw)
    }

    private func checkedInt32(from raw: UInt64, context: String) throws -> Int32 {
        guard raw <= UInt64(Int32.max) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return Int32(raw)
    }

    private func checkedInt64(from raw: UInt64, context: String) throws -> Int64 {
        guard raw <= UInt64(Int64.max) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return Int64(raw)
    }

    private func checkedUInt16(from raw: UInt64, context: String) throws -> UInt16 {
        guard let value = UInt16(exactly: raw) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return value
    }

    private func checkedUInt32(from raw: UInt64, context: String) throws -> UInt32 {
        guard let value = UInt32(exactly: raw) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return value
    }

    func parseTracks(data: Data) throws -> [TrackDescriptor] {
        var reader = Reader(data: data)
        var tracks: [TrackDescriptor] = []
        var skippedEncoding: UnsupportedContentEncoding?

        while reader.offset < data.count {
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "Tracks")
            let dataEnd = try checkedDataEnd(offset: reader.offset, size: size, context: "Tracks")
            guard dataEnd <= data.count else { throw MKVProviderError.invalidData("Tracks element overran bounds") }

            if idVINT.rawID == ID.trackEntry.rawValue {
                let entryData = try reader.readData(size: size)
                do {
                    tracks.append(try parseTrackEntry(data: entryData))
                } catch let error as UnsupportedContentEncoding {
                    skippedEncoding = skippedEncoding ?? error
                    MKVIndexingLog.indexing.notice("Skipping track: \(error.reason, privacy: .public)")
                } catch let error as MKVProviderError {
                    // Unsupported semantics must be visible to the host, not silently drop an audio track.
                    if case .unsupported = error { throw error }
                    continue
                } catch {
                    // Keep parsing other entries so one malformed TrackEntry does not prevent playback of valid tracks.
                    continue
                }
            } else {
                reader.seek(to: dataEnd)
            }
        }
        guard !tracks.isEmpty else {
            if let skippedEncoding { throw MKVProviderError.unsupported(skippedEncoding.reason) }
            throw MKVProviderError.invalidData("No valid TrackEntry elements could be parsed")
        }
        return tracks
    }

    private func parseTrackEntry(data: Data) throws -> TrackDescriptor {
        var reader = Reader(data: data)
        var trackNum = 0
        var type: MKVTrackType = .other
        var codec = ""
        var languageTag: String?
        var legacyLanguage: String?
        var title: String?
        var width: Int32 = 0
        var height: Int32 = 0
        var extradata: Data?
        var strippedHeader: Data?
        var contentEncoding: ContentEncoding?
        var dolbyVisionConfigurationData: Data?
        var sampleRate: Double?
        var outputSampleRate: Double?
        var channels: UInt32?
        var audioBitDepth: UInt32?
        var defaultDurationNanoseconds: Int64?
        var codecDelayNanoseconds: UInt64?
        var seekPreRollNanoseconds: UInt64?
        var isEnabledTrack = true
        var isDefaultTrack = true
        var isForcedTrack = false
        var isHearingImpairedTrack = false
        var containerVideoMetadata: MKVVideoBitstreamMetadata?

        while reader.offset < data.count {
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "TrackEntry")
            let dataEnd = try checkedDataEnd(offset: reader.offset, size: size, context: "TrackEntry")
            guard dataEnd <= data.count else { throw MKVProviderError.invalidData("TrackEntry element overran bounds") }

            switch idVINT.rawID {
            case ID.trackNumber.rawValue:
                trackNum = try checkedInt(from: reader.readUInt(size: size), context: "TrackEntry track number")
            case ID.trackType.rawValue:
                let rawType = try reader.readUInt(size: size)
                type = mkvTrackType(from: rawType)
            case ID.flagEnabled.rawValue:
                isEnabledTrack = (try reader.readUInt(size: size) != 0)
            case ID.flagDefault.rawValue:
                isDefaultTrack = (try reader.readUInt(size: size) != 0)
            case ID.flagForced.rawValue:
                isForcedTrack = (try reader.readUInt(size: size) != 0)
            case ID.flagHearingImpaired.rawValue:
                isHearingImpairedTrack = (try reader.readUInt(size: size) != 0)
            case ID.name.rawValue:
                let raw = try reader.readData(size: size)
                title = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            case ID.language.rawValue:
                let raw = try reader.readData(size: size)
                let parsed = String(data: raw, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed, !parsed.isEmpty {
                    languageTag = parsed
                    legacyLanguage = parsed
                }
            case ID.languageIETF.rawValue:
                let raw = try reader.readData(size: size)
                let parsed = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed, !parsed.isEmpty {
                    languageTag = parsed
                }
            case ID.codecID.rawValue:
                codec = String(data: try reader.readData(size: size), encoding: .ascii) ?? "unknown"
            case ID.codecPrivate.rawValue:
                extradata = try reader.readData(size: size)
            case ID.contentEncodings.rawValue:
                guard contentEncoding == nil else {
                    throw UnsupportedContentEncoding(reason: "Repeated ContentEncodings")
                }
                let encoding = try parseContentEncoding(reader.readData(size: size))
                contentEncoding = encoding
                if case .strippedHeader(let header) = encoding { strippedHeader = header }
            case ID.blockAdditionMapping.rawValue:
                let sub = try reader.readData(size: size)
                if let dvcc = try parseBlockAdditionMapping(data: sub) {
                    dolbyVisionConfigurationData = dvcc
                }
            case ID.defaultDuration.rawValue:
                defaultDurationNanoseconds = try checkedInt64(
                    from: reader.readUInt(size: size),
                    context: "TrackEntry default duration"
                )
            case ID.codecDelay.rawValue:
                codecDelayNanoseconds = try reader.readUInt(size: size)
            case ID.seekPreRoll.rawValue:
                seekPreRollNanoseconds = try reader.readUInt(size: size)
            case ID.video.rawValue:
                let sub = try reader.readData(size: size)
                let parsed = try parseVideo(data: sub, existingMetadata: containerVideoMetadata)
                width = parsed.width
                height = parsed.height
                containerVideoMetadata = parsed.metadata
            case ID.audio.rawValue:
                let sub = try reader.readData(size: size)
                let parsed = try parseAudio(data: sub)
                sampleRate = parsed.sampleRate
                outputSampleRate = parsed.outputSampleRate
                channels = parsed.channels
                audioBitDepth = parsed.bitDepth
            default:
                reader.seek(to: dataEnd)
            }
        }

        var isZlibCompressed = false
        if case .zlib(let compressesPrivate) = contentEncoding {
            isZlibCompressed = true
            if compressesPrivate, let compressed = extradata { extradata = try MKVZlib.inflate(compressed) }
        }

        let nominalFPS: Double? = {
            guard type == .video, let durationNs = defaultDurationNanoseconds, durationNs > 0 else { return nil }
            return 1_000_000_000.0 / Double(durationNs)
        }()
        let aacConfig = codec.uppercased().contains("AAC")
            ? extradata.flatMap(AACAudioSpecificConfigParser.parse) : nil
        let alacConfig = codec == "A_ALAC" ? extradata.flatMap(MKVAudioFormatPolicy.alacConfiguration) : nil
        let resolvedSampleRate = alacConfig?.sampleRate ?? outputSampleRate ?? aacConfig?.outputSampleRate ?? sampleRate
        if type == .video,
           isMPEG2VideoCodec(codec),
           let inferredSAR = inferredMPEG2SampleAspectRatio(
               codecPrivate: extradata,
               width: Int(width),
               height: Int(height)
           ) {
            var metadata = containerVideoMetadata ?? MKVVideoBitstreamMetadata(confidence: .fallback)
            if metadata.sampleAspectRatioNum == nil || metadata.sampleAspectRatioDen == nil {
                metadata.sampleAspectRatioNum = inferredSAR.num
                metadata.sampleAspectRatioDen = inferredSAR.den
                containerVideoMetadata = metadata
            }
        }
        guard trackNum > 0 else {
            throw MKVProviderError.invalidData("TrackEntry missing track number")
        }
        guard !codec.isEmpty else {
            throw MKVProviderError.invalidData("TrackEntry missing codec ID")
        }

        try MKVAudioTimingPolicy.validateMetadata(
            codecDelay: codecDelayNanoseconds.map { Double($0) / 1_000_000_000 },
            seekPreRoll: seekPreRollNanoseconds.map { Double($0) / 1_000_000_000 }, codec: codec)
        return TrackDescriptor(
            trackNumber: trackNum,
            trackType: type,
            codecID: codec,
            languageTag: languageTag,
            legacyLanguage: legacyLanguage,
            title: title,
            width: width,
            height: height,
            extradata: extradata,
            strippedHeader: strippedHeader,
            dolbyVisionConfigurationData: dolbyVisionConfigurationData,
            fourcc: inferredFourCC(codecID: codec, trackType: type, dolbyVisionConfigurationData: dolbyVisionConfigurationData),
            nominalFPS: nominalFPS,
            frameDurationNanoseconds: defaultDurationNanoseconds,
            sampleRate: resolvedSampleRate,
            // Matroska's default, which mkvmerge relies on for mono tracks.
            channels: type == .audio ? channels ?? 1 : channels,
            audioBitDepth: audioBitDepth,
            samplesPerFrame: MKVAudioFormatPolicy.samplesPerFrame(codecID: codec, sampleRate: resolvedSampleRate, aacConfig: aacConfig),
            codecDelaySeconds: codecDelayNanoseconds.map { Double($0) / 1_000_000_000.0 },
            seekPreRollSeconds: seekPreRollNanoseconds.map { Double($0) / 1_000_000_000.0 },
            isEnabledTrack: isEnabledTrack,
            isDefaultTrack: isDefaultTrack,
            isForcedTrack: isForcedTrack,
            isHearingImpairedTrack: isHearingImpairedTrack,
            containerVideoMetadata: containerVideoMetadata,
            isZlibCompressed: isZlibCompressed,
            samplingFrequency: sampleRate,
            outputSamplingFrequency: outputSampleRate
        )
    }

    private func parseContentEncoding(_ data: Data) throws -> ContentEncoding {
        let encodings = try encodingFields(data, allowed: [.contentEncoding])
        guard let encoding = encodings[.contentEncoding] else {
            throw MKVProviderError.invalidData("Missing ContentEncoding")
        }
        let fields = try encodingFields(encoding, allowed: [
            .contentEncodingOrder, .contentEncodingScope, .contentEncodingType, .contentCompression
        ])
        func uint(_ field: Data?, default defaultValue: UInt64) throws -> UInt64 {
            guard let field else { return defaultValue }
            guard field.count <= 8 else {
                throw MKVProviderError.invalidData("Invalid ContentEncoding integer")
            }
            var reader = Reader(data: field)
            return try reader.readUInt(size: field.count)
        }
        let scope = try uint(fields[.contentEncodingScope], default: 1)
        guard try uint(fields[.contentEncodingOrder], default: 0) == 0,
              try uint(fields[.contentEncodingType], default: 0) == 0,
              let compression = fields[.contentCompression] else {
            throw UnsupportedContentEncoding(reason: "Only single-layer compression is supported")
        }
        let settings = try encodingFields(compression, allowed: [.contentCompAlgo, .contentCompSettings])
        let algorithm = try uint(settings[.contentCompAlgo], default: 0)
        // Scope bit 1: blocks; bit 2: CodecPrivate.
        if algorithm == 0, allowsZlibCompression, scope & 1 == 1, scope & ~3 == 0 {
            return .zlib(compressesPrivate: scope & 2 != 0)
        }
        guard scope == 1 else {
            throw UnsupportedContentEncoding(reason: "Only block-scoped header stripping is supported")
        }
        guard algorithm == 3 else {
            throw UnsupportedContentEncoding(reason: "ContentCompAlgo \(algorithm) is unsupported")
        }
        guard let header = settings[.contentCompSettings] else {
            throw MKVProviderError.invalidData("Missing header stripping settings")
        }
        return .strippedHeader(header)
    }

    private func encodingFields(_ data: Data, allowed: Set<ID>) throws -> [ID: Data] {
        var reader = Reader(data: data)
        var fields: [ID: Data] = [:]
        while reader.offset < data.count {
            let rawID = try reader.readVINT().rawID
            let size = try finitePayloadSize(reader.readVINT(), context: "ContentEncodings")
            let end = try checkedDataEnd(offset: reader.offset, size: size, context: "ContentEncodings")
            guard end <= data.count else {
                throw MKVProviderError.invalidData("ContentEncodings element overran bounds")
            }
            if rawID == 0xEC || rawID == 0xBF { // Void and CRC-32
                reader.seek(to: end)
                continue
            }
            guard let id = ID(rawValue: rawID), allowed.contains(id), fields[id] == nil else {
                throw UnsupportedContentEncoding(reason: "Unsupported or repeated element in ContentEncodings")
            }
            fields[id] = try reader.readData(size: size)
        }
        return fields
    }

    private func parseBlockAdditionMapping(data: Data) throws -> Data? {
        var reader = Reader(data: data)
        var blockAddType: String?
        var extraData: Data?

        while reader.offset < data.count {
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "BlockAdditionMapping")
            let dataEnd = try checkedDataEnd(offset: reader.offset, size: size, context: "BlockAdditionMapping")
            guard dataEnd <= data.count else { throw MKVProviderError.invalidData("BlockAdditionMapping element overran bounds") }

            switch idVINT.rawID {
            case ID.blockAddIDType.rawValue:
                let typeData = try reader.readData(size: size)
                if typeData.count == 4 {
                    blockAddType = String(data: typeData, encoding: .ascii)
                }
            case ID.blockAddIDExtraData.rawValue:
                extraData = try reader.readData(size: size)
            default:
                reader.seek(to: dataEnd)
            }
        }

        // Profiles 8 to 10 map their record as `dvvC`, later ones as `dvwC`.
        guard let blockAddType, DolbyVisionConfiguration.boxTypes.contains(blockAddType) else {
            return nil
        }
        return extraData
    }

    private func parseVideo(data: Data, existingMetadata: MKVVideoBitstreamMetadata?) throws -> (width: Int32, height: Int32, metadata: MKVVideoBitstreamMetadata?) {
        var reader = Reader(data: data)
        var width: Int32 = 0
        var height: Int32 = 0
        var displayWidth: Int?
        var displayHeight: Int?
        var displayUnit: Int?
        var metadata = existingMetadata ?? MKVVideoBitstreamMetadata(confidence: .fallback)

        while reader.offset < data.count {
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "Video")
            let dataEnd = try checkedDataEnd(offset: reader.offset, size: size, context: "Video")
            guard dataEnd <= data.count else { throw MKVProviderError.invalidData("Video element overran bounds") }

            switch idVINT.rawID {
            case ID.pixelWidth.rawValue:
                width = try checkedInt32(from: reader.readUInt(size: size), context: "Video pixel width")
            case ID.pixelHeight.rawValue:
                height = try checkedInt32(from: reader.readUInt(size: size), context: "Video pixel height")
            case ID.flagInterlaced.rawValue:
                let value = try checkedInt(from: reader.readUInt(size: size), context: "Video interlace flag")
                applyMatroskaInterlaceFlag(value, metadata: &metadata)
            case ID.fieldOrder.rawValue:
                let value = try checkedInt(from: reader.readUInt(size: size), context: "Video field order")
                applyMatroskaFieldOrder(value, metadata: &metadata)
            case ID.displayWidth.rawValue:
                displayWidth = try checkedInt(from: reader.readUInt(size: size), context: "Video display width")
            case ID.displayHeight.rawValue:
                displayHeight = try checkedInt(from: reader.readUInt(size: size), context: "Video display height")
            case ID.displayUnit.rawValue:
                displayUnit = try checkedInt(from: reader.readUInt(size: size), context: "Video display unit")
            case ID.colour.rawValue:
                let sub = try reader.readData(size: size)
                metadata = try parseColour(data: sub, metadata: metadata)
            case ID.projection.rawValue:
                metadata.projectionPose = try parseProjectionPose(data: try reader.readData(size: size))
            default:
                reader.seek(to: dataEnd)
            }
        }

        if let displayWidth,
           let displayHeight,
           let sampleAspectRatio = sampleAspectRatioFromDisplayDimensions(
               displayWidth: displayWidth,
               displayHeight: displayHeight,
               pixelWidth: Int(width),
               pixelHeight: Int(height),
               displayUnit: displayUnit
           ),
           metadata.sampleAspectRatioNum == nil || metadata.sampleAspectRatioDen == nil {
            metadata.sampleAspectRatioNum = sampleAspectRatio.num
            metadata.sampleAspectRatioDen = sampleAspectRatio.den
        }

        return (width, height, metadata)
    }

    private func isMPEG2VideoCodec(_ codecID: String) -> Bool {
        let upper = codecID.uppercased()
        return upper.contains("MPEG2") || upper.contains("MPEG-2") || upper.contains("V_MPEG2")
    }

    private func inferredMPEG2SampleAspectRatio(codecPrivate: Data?, width: Int, height: Int) -> (num: Int, den: Int)? {
        guard let codecPrivate,
              let header = parseMPEG2SequenceHeader(from: codecPrivate) else {
            return nil
        }
        let dar: (num: Int, den: Int)
        switch header.aspectRatioCode {
        case 1:
            dar = (1, 1)
        case 2:
            dar = (4, 3)
        case 3:
            dar = (16, 9)
        case 4:
            dar = (221, 100)
        default:
            return nil
        }
        let effectiveWidth = width > 0 ? width : header.width
        let effectiveHeight = height > 0 ? height : header.height
        guard effectiveWidth > 0, effectiveHeight > 0 else {
            return nil
        }
        return reducedRatio(
            numerator: dar.num * effectiveHeight,
            denominator: dar.den * effectiveWidth
        )
    }

    private func parseMPEG2SequenceHeader(from data: Data) -> (width: Int, height: Int, aspectRatioCode: Int)? {
        guard data.count >= 8 else {
            return nil
        }
        let bytes = [UInt8](data)
        var index = 0
        while index + 7 < bytes.count {
            if bytes[index] == 0x00,
               bytes[index + 1] == 0x00,
               bytes[index + 2] == 0x01,
               bytes[index + 3] == 0xB3 {
                let b0 = Int(bytes[index + 4])
                let b1 = Int(bytes[index + 5])
                let b2 = Int(bytes[index + 6])
                let b3 = Int(bytes[index + 7])
                let width = (b0 << 4) | (b1 >> 4)
                let height = ((b1 & 0x0F) << 8) | b2
                let aspectRatioCode = (b3 >> 4) & 0x0F
                return (width, height, aspectRatioCode)
            }
            index += 1
        }
        return nil
    }

    private func sampleAspectRatioFromDisplayDimensions(
        displayWidth: Int,
        displayHeight: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        displayUnit: Int?
    ) -> (num: Int, den: Int)? {
        guard displayWidth > 0, displayHeight > 0, pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        // DisplayUnit 3 stores display aspect ratio components; other units still imply a display ratio.
        let _ = displayUnit
        let (numerator, numOverflow) = displayWidth.multipliedReportingOverflow(by: pixelHeight)
        let (denominator, denOverflow) = displayHeight.multipliedReportingOverflow(by: pixelWidth)
        guard !numOverflow, !denOverflow else {
            return nil
        }
        return reducedRatio(
            numerator: numerator,
            denominator: denominator
        )
    }

    private func reducedRatio(numerator: Int, denominator: Int) -> (num: Int, den: Int)? {
        guard numerator > 0, denominator > 0 else {
            return nil
        }
        let divisor = gcd(abs(numerator), abs(denominator))
        return (numerator / divisor, denominator / divisor)
    }

    private func gcd(_ a: Int, _ b: Int) -> Int {
        var x = a
        var y = b
        while y != 0 {
            let next = x % y
            x = y
            y = next
        }
        return max(x, 1)
    }

    private func parseColour(data: Data, metadata: MKVVideoBitstreamMetadata) throws -> MKVVideoBitstreamMetadata {
        var reader = Reader(data: data)
        var out = metadata

        while reader.offset < data.count {
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "Colour")
            let dataEnd = try checkedDataEnd(offset: reader.offset, size: size, context: "Colour")
            guard dataEnd <= data.count else { throw MKVProviderError.invalidData("Colour element overran bounds") }

            switch idVINT.rawID {
            case ID.matrixCoefficients.rawValue:
                out.matrixCoefficientsCode = try checkedInt(from: reader.readUInt(size: size), context: "Colour matrix coefficients")
            case ID.bitsPerChannel.rawValue:
                let bits = try checkedInt(from: reader.readUInt(size: size), context: "Colour bits per channel")
                out.bitDepthLuma = bits
                out.bitDepthChroma = bits
            case ID.chromaSitingHorz.rawValue:
                out.chromaSitingHorz = try checkedInt(from: reader.readUInt(size: size), context: "Colour chroma siting horizontal")
            case ID.chromaSitingVert.rawValue:
                out.chromaSitingVert = try checkedInt(from: reader.readUInt(size: size), context: "Colour chroma siting vertical")
            case ID.range.rawValue:
                out.fullRange = (try checkedInt(from: reader.readUInt(size: size), context: "Colour range") == 2)
            case ID.transferCharacteristics.rawValue:
                out.transferCharacteristicsCode = try checkedInt(from: reader.readUInt(size: size), context: "Colour transfer characteristics")
            case ID.primaries.rawValue:
                out.colorPrimariesCode = try checkedInt(from: reader.readUInt(size: size), context: "Colour primaries")
            case ID.maxCLL.rawValue:
                let maxCLL = try checkedUInt16(from: reader.readUInt(size: size), context: "Colour max CLL")
                let maxFALL = out.contentLight?.maxFALL ?? 0
                out.contentLight = ContentLightLevel(maxCLL: maxCLL, maxFALL: maxFALL)
            case ID.maxFALL.rawValue:
                let maxFALL = try checkedUInt16(from: reader.readUInt(size: size), context: "Colour max FALL")
                let maxCLL = out.contentLight?.maxCLL ?? 0
                out.contentLight = ContentLightLevel(maxCLL: maxCLL, maxFALL: maxFALL)
            case ID.masteringMetadata.rawValue:
                let sub = try reader.readData(size: size)
                out = try parseMasteringMetadata(data: sub, metadata: out)
            default:
                reader.seek(to: dataEnd)
            }
        }
        return out
    }

    private func parseMasteringMetadata(data: Data, metadata: MKVVideoBitstreamMetadata) throws -> MKVVideoBitstreamMetadata {
        var reader = Reader(data: data)
        var out = metadata
        var redX: Double?
        var redY: Double?
        var greenX: Double?
        var greenY: Double?
        var blueX: Double?
        var blueY: Double?
        var whiteX: Double?
        var whiteY: Double?
        var maxLuminance: Double?
        var minLuminance: Double?

        while reader.offset < data.count {
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "Mastering metadata")
            let dataEnd = try checkedDataEnd(offset: reader.offset, size: size, context: "Mastering metadata")
            guard dataEnd <= data.count else { throw MKVProviderError.invalidData("Mastering metadata element overran bounds") }

            switch idVINT.rawID {
            case ID.primaryRChromaticityX.rawValue: redX = try reader.readFloat(size: size)
            case ID.primaryRChromaticityY.rawValue: redY = try reader.readFloat(size: size)
            case ID.primaryGChromaticityX.rawValue: greenX = try reader.readFloat(size: size)
            case ID.primaryGChromaticityY.rawValue: greenY = try reader.readFloat(size: size)
            case ID.primaryBChromaticityX.rawValue: blueX = try reader.readFloat(size: size)
            case ID.primaryBChromaticityY.rawValue: blueY = try reader.readFloat(size: size)
            case ID.whitePointChromaticityX.rawValue: whiteX = try reader.readFloat(size: size)
            case ID.whitePointChromaticityY.rawValue: whiteY = try reader.readFloat(size: size)
            case ID.luminanceMax.rawValue: maxLuminance = try reader.readFloat(size: size)
            case ID.luminanceMin.rawValue: minLuminance = try reader.readFloat(size: size)
            default: reader.seek(to: dataEnd)
            }
        }

        if let redX, let redY, let greenX, let greenY, let blueX, let blueY, let whiteX, let whiteY, let maxLuminance, let minLuminance {
            out.masteringDisplay = MasteringDisplayColorVolume(
                red: .init(cieX: redX, cieY: redY),
                green: .init(cieX: greenX, cieY: greenY),
                blue: .init(cieX: blueX, cieY: blueY),
                whitePoint: .init(cieX: whiteX, cieY: whiteY),
                maxLuminanceNits: maxLuminance,
                minLuminanceNits: minLuminance
            )
        }
        return out
    }

    /// Rates that convert to integers safely everywhere; anything else counts as not written.
    private static let plausibleSampleRates = 1...Double(Int32.max)

    private func parseAudio(data: Data) throws -> (sampleRate: Double?, outputSampleRate: Double?, channels: UInt32?, bitDepth: UInt32?) {
        var reader = Reader(data: data)
        var sampleRate: Double?
        var outputSampleRate: Double?
        var channels: UInt32?
        var bitDepth: UInt32?

        while reader.offset < data.count {
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "Audio")
            let dataEnd = try checkedDataEnd(offset: reader.offset, size: size, context: "Audio")
            guard dataEnd <= data.count else { throw MKVProviderError.invalidData("Audio element overran bounds") }

            switch idVINT.rawID {
            case ID.samplingFreq.rawValue:
                let parsed = try reader.readFloat(size: size)
                sampleRate = Self.plausibleSampleRates.contains(parsed) ? parsed : nil
            case ID.outputSamplingFreq.rawValue:
                let parsed = try reader.readFloat(size: size)
                outputSampleRate = Self.plausibleSampleRates.contains(parsed) ? parsed : nil
            case ID.channels.rawValue:
                channels = try checkedUInt32(from: reader.readUInt(size: size), context: "Audio channels")
            case ID.bitDepth.rawValue:
                bitDepth = try checkedUInt32(from: reader.readUInt(size: size), context: "Audio bit depth")
            default: reader.seek(to: dataEnd)
            }
        }

        return (sampleRate, outputSampleRate, channels, bitDepth)
    }

    private func inferredFourCC(codecID: String, trackType: MKVTrackType, dolbyVisionConfigurationData: Data? = nil) -> String? {
        let upper = codecID.uppercased()
        if trackType == .video {
            if upper.contains("AVC") { return "avc1" }
            if upper.contains("HEVC") || upper.contains("H265") || upper.contains("H.265") {
                if shouldSignalDolbyVisionSampleEntry(from: dolbyVisionConfigurationData) {
                    return "dvh1"
                }
                return "hvc1"
            }
            if upper.contains("MPEG2") || upper.contains("MPEG-2") || upper.contains("V_MPEG2") {
                return "mp2v"
            }
            if upper.contains("MPEG1") || upper.contains("MPEG-1") || upper.contains("V_MPEG1") {
                return "mp1v"
            }
            if upper == "V_AV1" { return "av01" }
            if upper == "V_VP8" { return "vp08" }
            if upper.contains("VP9") || upper.contains("V_VP9") {
                return "vp09"
            }
            return nil
        }
        guard trackType == .audio else {
            return nil
        }
        if upper.contains("AAC") { return "mp4a" }
        if upper.contains("OPUS") { return "opus" }
        if upper.contains("FLAC") { return "flac" }
        if upper.contains("ALAC") { return "alac" }
        if upper.contains("MPEG/L3") || upper.contains("MP3") { return ".mp3" }
        if upper.contains("EAC3") || upper.contains("E-AC-3") { return "ec-3" }
        if upper.contains("AC3") || upper.contains("AC-3") { return "ac-3" }
        if upper.contains("A_PCM") || upper.contains("PCM") { return "lpcm" }
        return nil
    }

    private func mkvTrackType(from rawType: UInt64) -> MKVTrackType {
        guard let parsed = MatroskaTrackType(rawValue: rawType) else {
            return .other
        }
        switch parsed {
        case .video:
            return .video
        case .audio:
            return .audio
        case .subtitle:
            return .subtitle
        }
    }

    /// `dvh1` only for single-layer configurations the system decoder presents as Dolby Vision; others expose the HEVC base layer.
    private func shouldSignalDolbyVisionSampleEntry(from dolbyVisionConfigurationData: Data?) -> Bool {
        guard let dolbyVisionConfigurationData,
            let configuration = DolbyVisionConfiguration(record: dolbyVisionConfigurationData)
        else { return false }
        return configuration.isSystemDecodable
    }
}
