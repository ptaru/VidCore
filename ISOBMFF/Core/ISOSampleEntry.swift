import Foundation
import MediaCore
import MediaReaderCore

struct ParsedSampleEntry: Sendable {
    let fourcc: String
    let codec: String
    let rawData: Data
    let width: Int32
    let height: Int32
    let videoMetadata: MediaVideoBitstreamMetadata?
    let containerVideoMetadata: MediaVideoBitstreamMetadata?
    let dolbyVisionConfigurationData: Data?
    let extradata: Data?
    let sampleRate: Double?
    let channels: UInt32?
    let audioBitDepth: UInt32?
    let samplesPerFrame: Int?
    let additionalAtoms: [String: Data]
    /// Stored bytes of one uncompressed audio frame, when the entry is PCM.
    var pcmBytesPerFrame: Int? = nil
}

enum ISOSampleEntryParser {
    static func parse(
        data: Data,
        entry: ISOBoxHeader,
        handlerType: String
    ) throws -> ParsedSampleEntry {
        let fourcc = entry.type
        switch handlerType {
        case "vide":
            return try parseVisual(data: data, entry: entry, fourcc: fourcc)
        case "soun":
            return try parseAudio(data: data, entry: entry, fourcc: fourcc)
        default:
            let raw = Data(data[entry.start..<entry.end])
            return ParsedSampleEntry(fourcc: fourcc, codec: fourcc, rawData: raw,
                                     width: 0, height: 0, videoMetadata: nil, containerVideoMetadata: nil,
                                     dolbyVisionConfigurationData: nil, extradata: nil,
                                     sampleRate: nil, channels: nil, audioBitDepth: nil, samplesPerFrame: nil,
                                     additionalAtoms: [:])
        }
    }

    // MARK: - Visual sample entries

    private static func parseVisual(data: Data, entry: ISOBoxHeader, fourcc: String) throws -> ParsedSampleEntry {
        let payloadStart = entry.start + entry.headerSize
        guard payloadStart + 78 <= entry.end else { throw ISOBoxError.invalidBox("Truncated visual sample entry") }
        var reader = try ISOByteReader(data: data, range: payloadStart..<entry.end)
        try reader.skip(24)
        let width = Int32(try reader.readUInt16())
        let height = Int32(try reader.readUInt16())
        try reader.skip(14) // resolutions, reserved, frame count
        try reader.skip(32) // compressorname
        try reader.skip(4) // depth, pre_defined
        guard reader.position == payloadStart + 78 else { throw ISOBoxError.invalidBox("Invalid visual sample entry layout") }

        let children = try ISOBoxParser.childBoxes(in: data, range: (payloadStart + 78)..<entry.end)
        if fourcc.lowercased() == "encv" || children.contains(where: { $0.type == "sinf" }) {
            throw ISOBoxError.unsupported("Encrypted ISO tracks are not supported")
        }
        func child(_ type: String) -> Data? {
            guard let box = children.first(where: { $0.type == type }),
                  var reader = try? ISOByteReader(data: data, range: box.payloadRange) else { return nil }
            return try? reader.readRemainingData()
        }

        var additionalAtoms: [String: Data] = [:]
        if let btrt = child("btrt") { additionalAtoms["btrt"] = btrt }
        let fourccLower = fourcc.lowercased()
        var codec = fourccLower
        var extradata: Data?
        var containerMetadata = MediaVideoBitstreamMetadata(confidence: .fallback)
        var bitstreamMetadata: MediaVideoBitstreamMetadata?
        var dolbyVisionData: Data?

        switch fourccLower {
        case "avc1", "avc3":
            codec = "V_MPEG4/ISO/AVC"
            extradata = child("avcC")
        case "hvc1", "hev1":
            codec = "V_MPEGH/ISO/HEVC"
            extradata = child("hvcC")
        case "dvh1", "dvhe":
            codec = "V_MPEGH/ISO/HEVC"
            extradata = child("hvcC")
            dolbyVisionData = child("dvcC") ?? child("dvvC") ?? child("dvhC")
        case "av01":
            codec = "V_AV1"
            extradata = child("av1C")
            if let config = extradata {
                bitstreamMetadata = av1Metadata(from: config)
            }
        case "vp09":
            codec = "V_VP9"
            extradata = child("vpcC")
            if let config = extradata {
                bitstreamMetadata = vp9Metadata(from: config)
            }
        case "vp08":
            codec = "V_VP8"
        case "apch", "apcn", "apcs", "apco":
            codec = "V_PRORES"
            containerMetadata.bitDepthLuma = 10
            containerMetadata.bitDepthChroma = 10
            containerMetadata.chromaFormat = 2
        case "ap4h", "ap4x":
            codec = "V_PRORES"
            containerMetadata.bitDepthLuma = 12
            containerMetadata.bitDepthChroma = 12
            containerMetadata.chromaFormat = 3
        case "mp2v", "m2v1":
            codec = "V_MPEG2"
        case "m1v ", "m1v1":
            codec = "V_MPEG1"
        case "jpeg":
            codec = "V_MJPEG"
        case "h263", "s263":
            codec = "V_H263"
        case "dvc ", "dvcp", "dvpp", "dv5n", "dv5p", "dvh2", "dvh5", "dvh6", "dvhp", "dvhq":
            codec = "V_DV"
        case "avdn", "avdh":
            codec = "V_DNXHD"
        case "mp4v":
            // MPEG-4 Part 2, or whatever else the descriptor says the stream is.
            if let esds = child("esds"), let config = parseESDS(esds) {
                extradata = config.decoderSpecificConfig
                switch config.objectTypeIndication {
                case 0x20: codec = "V_MPEG4/ISO/ASP"
                case 0x60...0x65: codec = "V_MPEG2"
                case 0x6A: codec = "V_MPEG1"
                case 0x6C: codec = "V_MJPEG"
                default: break
                }
            }
        default:
            if let av1C = child("av1C") {
                extradata = av1C
                bitstreamMetadata = av1Metadata(from: av1C)
            } else if let vpcC = child("vpcC") {
                extradata = vpcC
                bitstreamMetadata = vp9Metadata(from: vpcC)
            }
        }

        if let colr = child("colr") {
            applyColr(colr, to: &containerMetadata)
        }
        if let pasp = child("pasp") {
            var r = try ISOByteReader(data: pasp)
            if pasp.count >= 8 {
                containerMetadata.sampleAspectRatioNum = Int(try r.readUInt32())
                containerMetadata.sampleAspectRatioDen = Int(try r.readUInt32())
            }
        }
        if let clap = child("clap") {
            applyClap(clap, to: &containerMetadata)
        }
        if let fiel = child("fiel") {
            var r = try ISOByteReader(data: fiel)
            if fiel.count >= 2 {
                let fieldCount = try r.readUInt8()
                let fieldOrder = try r.readUInt8()
                containerMetadata.interlaced = fieldCount == 2
                if fieldCount == 2 {
                    containerMetadata.topFieldFirst = fieldOrder == 1
                }
            }
        }
        if let mdcv = child("mdcv") {
            containerMetadata.masteringDisplay = MasteringDisplayColorVolume(payload: mdcv)
        }
        if let clli = child("clli") {
            containerMetadata.contentLight = ContentLightLevel(payload: clli)
        }

        let resolver = BitstreamVideoMetadataResolver()
        let resolvedFromPrivate = resolver.codecPrivateMetadata(
            codecID: codec,
            codecPrivate: extradata,
            containerFallback: containerMetadata
        )
        var resolved = resolvedFromPrivate ?? bitstreamMetadata ?? containerMetadata
        if resolvedFromPrivate == nil, bitstreamMetadata != nil || child("colr") != nil || child("pasp") != nil || child("clap") != nil || child("fiel") != nil || child("mdcv") != nil || child("clli") != nil {
            mergeMissingFields(into: &resolved, from: containerMetadata)
        }
        resolved.confidence = (resolvedFromPrivate != nil || bitstreamMetadata != nil) ? .definitive : .fallback

        return ParsedSampleEntry(
            fourcc: fourcc,
            codec: codec,
            rawData: Data(data[entry.start..<entry.end]),
            width: width,
            height: height,
            videoMetadata: resolved,
            containerVideoMetadata: containerMetadata,
            dolbyVisionConfigurationData: dolbyVisionData,
            extradata: extradata,
            sampleRate: nil,
            channels: nil,
            audioBitDepth: nil,
            samplesPerFrame: nil,
            additionalAtoms: additionalAtoms
        )
    }

    private static func mergeMissingFields(into target: inout MediaVideoBitstreamMetadata, from fallback: MediaVideoBitstreamMetadata) {
        func fill<T>(_ keyPath: WritableKeyPath<MediaVideoBitstreamMetadata, T?>, with value: T?) {
            if target[keyPath: keyPath] == nil, let value { target[keyPath: keyPath] = value }
        }
        fill(\.bitDepthLuma, with: fallback.bitDepthLuma)
        fill(\.bitDepthChroma, with: fallback.bitDepthChroma)
        fill(\.colorPrimariesCode, with: fallback.colorPrimariesCode)
        fill(\.transferCharacteristicsCode, with: fallback.transferCharacteristicsCode)
        fill(\.matrixCoefficientsCode, with: fallback.matrixCoefficientsCode)
        fill(\.fullRange, with: fallback.fullRange)
        fill(\.interlaced, with: fallback.interlaced)
        fill(\.topFieldFirst, with: fallback.topFieldFirst)
        fill(\.chromaSitingHorz, with: fallback.chromaSitingHorz)
        fill(\.chromaSitingVert, with: fallback.chromaSitingVert)
        fill(\.bitstreamChromaLocationTop, with: fallback.bitstreamChromaLocationTop)
        fill(\.bitstreamChromaLocationBottom, with: fallback.bitstreamChromaLocationBottom)
        fill(\.chromaFormat, with: fallback.chromaFormat)
        fill(\.profileIDC, with: fallback.profileIDC)
        fill(\.levelIDC, with: fallback.levelIDC)
        fill(\.encodedWidth, with: fallback.encodedWidth)
        fill(\.encodedHeight, with: fallback.encodedHeight)
        fill(\.codedWidth, with: fallback.codedWidth)
        fill(\.codedHeight, with: fallback.codedHeight)
        fill(\.cleanApertureWidth, with: fallback.cleanApertureWidth)
        fill(\.cleanApertureHeight, with: fallback.cleanApertureHeight)
        fill(\.cleanApertureHorizontalOffset, with: fallback.cleanApertureHorizontalOffset)
        fill(\.cleanApertureVerticalOffset, with: fallback.cleanApertureVerticalOffset)
        fill(\.sampleAspectRatioNum, with: fallback.sampleAspectRatioNum)
        fill(\.sampleAspectRatioDen, with: fallback.sampleAspectRatioDen)
        fill(\.masteringDisplay, with: fallback.masteringDisplay)
        fill(\.contentLight, with: fallback.contentLight)
        fill(\.projectionPose, with: fallback.projectionPose)
    }

    private static func applyColr(_ data: Data, to metadata: inout MediaVideoBitstreamMetadata) {
        guard data.count >= 4 else { return }
        guard var reader = try? ISOByteReader(data: data),
              let type = try? reader.readFourCC() else { return }
        switch type {
        case "nclx":
            guard data.count >= 11,
                  let primaries = try? reader.readUInt16(),
                  let transfer = try? reader.readUInt16(),
                  let matrix = try? reader.readUInt16(),
                  let fullRangeByte = try? reader.readUInt8() else { return }
            metadata.colorPrimariesCode = Int(primaries)
            metadata.transferCharacteristicsCode = Int(transfer)
            metadata.matrixCoefficientsCode = Int(matrix)
            metadata.fullRange = (fullRangeByte & 0x80) != 0
        case "nclc":
            guard data.count >= 10,
                  let primaries = try? reader.readUInt16(),
                  let transfer = try? reader.readUInt16(),
                  let matrix = try? reader.readUInt16() else { return }
            metadata.colorPrimariesCode = Int(primaries)
            metadata.transferCharacteristicsCode = Int(transfer)
            metadata.matrixCoefficientsCode = Int(matrix)
        default:
            break
        }
    }

    private static func applyClap(_ data: Data, to metadata: inout MediaVideoBitstreamMetadata) {
        guard data.count >= 32 else { return }
        let base = data.startIndex
        func i32(_ index: Int) -> Int32 {
            let offset = base + index * 4
            let value = (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
                | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
            return Int32(bitPattern: value)
        }
        let widthN = i32(0), widthD = i32(1), heightN = i32(2), heightD = i32(3)
        let horizN = i32(4), horizD = i32(5), vertN = i32(6), vertD = i32(7)
        guard widthD != 0, heightD != 0, horizD != 0, vertD != 0 else { return }
        guard let width = Int32(exactly: (Double(widthN) / Double(widthD)).rounded()),
              let height = Int32(exactly: (Double(heightN) / Double(heightD)).rounded()) else { return }
        metadata.cleanApertureWidth = width
        metadata.cleanApertureHeight = height
        metadata.cleanApertureHorizontalOffset = Double(horizN) / Double(horizD)
        metadata.cleanApertureVerticalOffset = Double(vertN) / Double(vertD)
    }

    private static func av1Metadata(from config: Data) -> MediaVideoBitstreamMetadata? {
        guard config.count >= 3, config[0] & 0x80 != 0 else { return nil }
        let byte1 = config[1]
        let byte2 = config[2]
        let profile = Int((byte1 >> 5) & 0x07)
        let level = Int(byte1 & 0x1F)
        let highBitDepth = (byte2 & 0x40) != 0
        let twelveBit = (byte2 & 0x20) != 0
        let monochrome = (byte2 & 0x10) != 0
        let subsamplingX = (byte2 & 0x08) != 0
        let subsamplingY = (byte2 & 0x04) != 0
        let chromaFormat: Int
        if monochrome {
            chromaFormat = 0
        } else if subsamplingX && subsamplingY {
            chromaFormat = 1
        } else if subsamplingX {
            chromaFormat = 2
        } else {
            chromaFormat = 3
        }
        let bitDepth = highBitDepth ? (twelveBit ? 12 : 10) : 8
        var metadata = MediaVideoBitstreamMetadata(confidence: .definitive)
        metadata.profileIDC = profile
        metadata.levelIDC = level
        metadata.bitDepthLuma = bitDepth
        metadata.bitDepthChroma = bitDepth
        metadata.chromaFormat = chromaFormat
        return metadata
    }

    private static func vp9Metadata(from config: Data) -> MediaVideoBitstreamMetadata? {
        guard var reader = try? ISOByteReader(data: config), config.count >= 12,
              let header = try? reader.readFullBoxHeader(), header.version >= 0 else { return nil }
        guard let profile = try? reader.readUInt8(),
              let level = try? reader.readUInt8(),
              let packed = try? reader.readUInt8(),
              let primaries = try? reader.readUInt8(),
              let transfer = try? reader.readUInt8(),
              let matrix = try? reader.readUInt8() else { return nil }
        let bitDepth = Int((packed >> 4) & 0x0F)
        let chromaSubsampling = Int((packed >> 1) & 0x07)
        let fullRange = (packed & 0x01) != 0
        let chromaFormat: Int
        switch chromaSubsampling {
        case 2: chromaFormat = 2
        case 3: chromaFormat = 3
        default: chromaFormat = 1
        }
        var metadata = MediaVideoBitstreamMetadata(confidence: .definitive)
        metadata.profileIDC = Int(profile)
        metadata.levelIDC = Int(level)
        metadata.bitDepthLuma = bitDepth > 0 ? bitDepth : 8
        metadata.bitDepthChroma = bitDepth > 0 ? bitDepth : 8
        metadata.chromaFormat = chromaFormat
        metadata.fullRange = fullRange
        if primaries != 2 || transfer != 2 || matrix != 2 {
            metadata.colorPrimariesCode = Int(primaries)
            metadata.transferCharacteristicsCode = Int(transfer)
            metadata.matrixCoefficientsCode = Int(matrix)
        }
        return metadata
    }

    // MARK: - Audio sample entries

    private static func parseAudio(data: Data, entry: ISOBoxHeader, fourcc: String) throws -> ParsedSampleEntry {
        let payloadStart = entry.start + entry.headerSize
        guard payloadStart + 28 <= entry.end else { throw ISOBoxError.invalidBox("Truncated audio sample entry") }
        var reader = try ISOByteReader(data: data, range: payloadStart..<entry.end)
        try reader.skip(8) // reserved + data reference index
        let version = try reader.readUInt16()
        try reader.skip(2) // revision
        try reader.skip(4) // vendor
        let channelCount = try reader.readUInt16()
        let sampleSize = try reader.readUInt16()
        try reader.skip(4) // compression id + packet size
        let sampleRate16 = try reader.readFixed16_16()
        // TrueHD's entry holds the rate as a plain 32-bit integer rather than 16.16.
        var sampleRate: Double? = fourcc == "mlpa" ? (sampleRate16 * 65_536).rounded() : sampleRate16
        var bitDepth: UInt32? = UInt32(sampleSize)
        var channels: UInt32? = UInt32(channelCount)
        var childStart = payloadStart + 28
        var statedBytesPerFrame: Int?
        switch version {
        case 0:
            break
        case 1:
            guard payloadStart + 44 <= entry.end else { throw ISOBoxError.invalidBox("Truncated version 1 audio entry") }
            try reader.skip(8) // samples and bytes per packet
            statedBytesPerFrame = Int(try reader.readUInt32())
            try reader.skip(4) // bytes per sample
            childStart = payloadStart + 44
        case 2:
            guard payloadStart + 64 <= entry.end else { throw ISOBoxError.invalidBox("Truncated version 2 audio entry") }
            // QuickTime SoundDescriptionV2: sizeOfStructOnly(4), double sample rate(8), channels(4), ...
            let structSize = try reader.readUInt32()
            _ = structSize
            let rateBits = try reader.readUInt64()
            let rate = Double(bitPattern: rateBits)
            guard rate.isFinite, rate > 0, rate <= Double(Int32.max) else {
                throw ISOBoxError.invalidBox("Invalid audio sample rate")
            }
            sampleRate = rate
            let channelValue = try reader.readUInt32()
            channels = channelValue
            try reader.skip(4) // always 0x7F000000
            let bits = try reader.readUInt32()
            bitDepth = bits
            try reader.skip(4) // format flags
            statedBytesPerFrame = Int(try reader.readUInt32()) // constant bytes per packet
            try reader.skip(4) // frames per packet
            childStart = payloadStart + 64
        default:
            throw ISOBoxError.invalidBox("Unsupported audio sample entry version \(version)")
        }

        let lower = fourcc.lowercased()
        let children: [ISOBoxHeader]
        if childStart <= entry.end {
            children = try ISOBoxParser.childBoxes(in: data, range: childStart..<entry.end)
        } else {
            children = []
        }
        let nestedChildren = children.filter { $0.type == "wave" }.flatMap { wave -> [ISOBoxHeader] in
            (try? ISOBoxParser.childBoxes(in: data, range: wave.payloadRange)) ?? []
        }
        let allChildren = children + nestedChildren
        if lower == "enca" || allChildren.contains(where: { $0.type == "sinf" }) {
            throw ISOBoxError.unsupported("Encrypted ISO tracks are not supported")
        }
        func child(_ type: String) -> Data? {
            guard let box = allChildren.first(where: { $0.type == type }),
                  var reader = try? ISOByteReader(data: data, range: box.payloadRange) else { return nil }
            return try? reader.readRemainingData()
        }

        var additionalAtoms: [String: Data] = [:]
        if let btrt = child("btrt") { additionalAtoms["btrt"] = btrt }
        var normalizedFourCC = fourcc
        var codec = fourcc
        var extradata: Data?
        var samplesPerFrame: Int?

        switch lower {
        case "mp4a":
            codec = "A_AAC"
            if let esds = child("esds"), let config = parseESDS(esds) {
                extradata = config.decoderSpecificConfig
                if config.objectTypeIndication == 0x69 || config.objectTypeIndication == 0x6B {
                    codec = "A_MPEG/L3"
                    extradata = nil
                }
                if let asc = config.decoderSpecificConfig,
                   let parsed = AACAudioSpecificConfigParser.parse(asc) {
                    samplesPerFrame = parsed.samplesPerFrame
                    let outputRate = parsed.outputSampleRate ?? parsed.sampleRate
                    if outputRate.isFinite, outputRate > 0 {
                        sampleRate = outputRate
                    }
                    if parsed.channelConfiguration > 0 {
                        channels = UInt32(parsed.channelConfiguration)
                    }
                }
            }
        case "ac-3":
            codec = "A_AC3"
            extradata = child("dac3")
            samplesPerFrame = 1536
        case "ec-3":
            codec = "A_EAC3"
            extradata = child("dec3")
            samplesPerFrame = nil
        case "opus":
            normalizedFourCC = "opus"
            codec = "A_OPUS"
            if let dOps = child("dOps") {
                if let parsed = parseDOps(dOps) {
                    extradata = parsed.cookie
                    channels = UInt32(parsed.channelCount)
                    if parsed.inputSampleRate > 0 {
                        sampleRate = Double(parsed.inputSampleRate)
                    } else {
                        sampleRate = 48_000
                    }
                }
            }
        case "flac":
            normalizedFourCC = "flac"
            codec = "A_FLAC"
            if let dfLa = child("dfLa") {
                let payload: Data
                if dfLa.count >= 4 {
                    payload = Data(dfLa.dropFirst(4))
                } else {
                    payload = dfLa
                }
                extradata = Data("fLaC".utf8) + payload
                if let streamInfo = parseFLACStreamInfo(payload) {
                    sampleRate = Double(streamInfo.sampleRate)
                    channels = UInt32(streamInfo.channels)
                    bitDepth = UInt32(streamInfo.bitsPerSample)
                }
            }
        case "alac":
            normalizedFourCC = "alac"
            codec = "A_ALAC"
            if let alacBox = child("alac"), alacBox.count >= 28 {
                let config = Data(alacBox.dropFirst(4).prefix(24))
                extradata = config
                if var configReader = try? ISOByteReader(data: config), config.count >= 24,
                   let frameLength = try? configReader.readUInt32() {
                    samplesPerFrame = Int(frameLength)
                    if (try? configReader.skip(1)) != nil,
                       let depth = try? configReader.readUInt8(),
                       (try? configReader.skip(3)) != nil,
                       let channelValue = try? configReader.readUInt8() {
                        if channelValue > 0 { channels = UInt32(channelValue) }
                        if depth > 0 { bitDepth = UInt32(depth) }
                    }
                }
            }
        case "ipcm", "fpcm":
            normalizedFourCC = "lpcm"
            var littleEndian = true
            var explicitSampleSize: UInt32?
            if let pcmC = child("pcmC"), pcmC.count >= 6 {
                let bytes = Array(pcmC)
                littleEndian = (bytes[4] & 0x01) != 0
                if bytes[5] > 0 { explicitSampleSize = UInt32(bytes[5]) }
            }
            codec = lower == "fpcm" ? "A_PCM/FLOAT/IEEE" : (littleEndian ? "A_PCM/INT/LIT" : "A_PCM/INT/BIG")
            if let explicitSampleSize { bitDepth = explicitSampleSize }
            return ParsedSampleEntry(fourcc: normalizedFourCC, codec: codec,
                                     rawData: Data(data[entry.start..<entry.end]),
                                     width: 0, height: 0, videoMetadata: nil, containerVideoMetadata: nil,
                                     dolbyVisionConfigurationData: nil, extradata: nil,
                                     sampleRate: sampleRate, channels: channels, audioBitDepth: bitDepth,
                                     samplesPerFrame: 1, additionalAtoms: additionalAtoms)
        case "lpcm", "sowt", "twos", "in24", "in32", "fl32", "fl64", "raw ":
            codec = pcmCodec(fourcc: lower)
            normalizedFourCC = "lpcm"
            // QuickTime may store 1 as the sample size and leave the real frame size to the entry.
            let width: Int = switch lower {
            case "in24": 3
            case "in32", "fl32": 4
            case "fl64": 8
            default: (Int(bitDepth ?? 0) + 7) / 8
            }
            var parsed = ParsedSampleEntry(fourcc: normalizedFourCC, codec: codec,
                                     rawData: Data(data[entry.start..<entry.end]),
                                     width: 0, height: 0, videoMetadata: nil, containerVideoMetadata: nil,
                                     dolbyVisionConfigurationData: nil, extradata: nil,
                                     sampleRate: sampleRate, channels: channels, audioBitDepth: bitDepth,
                                     samplesPerFrame: 1, additionalAtoms: additionalAtoms)
            let bytesPerFrame = statedBytesPerFrame.flatMap { $0 > 0 ? $0 : nil } ?? Int(channels ?? 0) * width
            if bytesPerFrame > 0, bytesPerFrame <= 1 << 16 { parsed.pcmBytesPerFrame = bytesPerFrame }
            return parsed
        case "mlpa":
            codec = "A_TRUEHD"
        case ".mp2":
            codec = "A_MPEG/L2"
        default:
            if lower == "mp3 " || lower == ".mp3" {
                codec = "A_MPEG/L3"
            } else {
                codec = fourcc
            }
        }

        return ParsedSampleEntry(
            fourcc: normalizedFourCC,
            codec: codec,
            rawData: Data(data[entry.start..<entry.end]),
            width: 0,
            height: 0,
            videoMetadata: nil,
            containerVideoMetadata: nil,
            dolbyVisionConfigurationData: nil,
            extradata: extradata,
            sampleRate: sampleRate,
            channels: channels,
            audioBitDepth: bitDepth,
            samplesPerFrame: samplesPerFrame,
            additionalAtoms: additionalAtoms
        )
    }

    private static func pcmCodec(fourcc: String) -> String {
        switch fourcc {
        case "fl32", "fl64":
            return "A_PCM/FLOAT/IEEE"
        case "twos", "in24", "in32":
            return "A_PCM/INT/BIG"
        case "sowt", "raw ":
            return "A_PCM/INT/LIT"
        case "lpcm":
            return "A_PCM/INT/LIT"
        default:
            return "A_PCM/INT/LIT"
        }
    }

    private struct ESDSConfig {
        let objectTypeIndication: UInt8
        let decoderSpecificConfig: Data?
    }

    private static func parseESDS(_ data: Data) -> ESDSConfig? {
        guard var reader = try? ISOByteReader(data: data), data.count >= 4,
              (try? reader.readFullBoxHeader()) != nil else { return nil }
        guard let root = readDescriptor(&reader) else { return nil }
        guard root.tag == 0x03 else { return nil }
        guard var esReader = try? ISOByteReader(data: root.payload), esReader.remaining >= 3 else { return nil }
        guard (try? esReader.skip(2)) != nil, let flags = try? esReader.readUInt8() else { return nil }
        if flags & 0x80 != 0 { guard (try? esReader.skip(2)) != nil else { return nil } }
        if flags & 0x40 != 0 {
            guard let length = try? esReader.readUInt8(), (try? esReader.skip(Int(length))) != nil else { return nil }
        }
        if flags & 0x20 != 0 { guard (try? esReader.skip(2)) != nil else { return nil } }
        guard let decoderConfig = readDescriptor(&esReader), decoderConfig.tag == 0x04 else { return nil }
        guard var configReader = try? ISOByteReader(data: decoderConfig.payload),
              configReader.remaining >= 13, let objectType = try? configReader.readUInt8() else { return nil }
        guard (try? configReader.skip(12)) != nil else { return nil }
        var decoderSpecific: Data?
        while let descriptor = readDescriptor(&configReader) {
            if descriptor.tag == 0x05 {
                decoderSpecific = descriptor.payload
                break
            }
        }
        return ESDSConfig(objectTypeIndication: objectType, decoderSpecificConfig: decoderSpecific)
    }

    private static func readDescriptor(_ reader: inout ISOByteReader) -> (tag: UInt8, payload: Data)? {
        guard let tag = try? reader.readUInt8() else { return nil }
        var length = 0
        var count = 0
        while count < 4 {
            guard let byte = try? reader.readUInt8() else { return nil }
            length = (length << 7) | Int(byte & 0x7F)
            count += 1
            if byte & 0x80 == 0 { break }
        }
        guard length >= 0, length <= reader.remaining, let payload = try? reader.readData(length) else { return nil }
        return (tag, payload)
    }

    private static func parseDOps(_ data: Data) -> (cookie: Data, channelCount: Int, inputSampleRate: Int)? {
        guard data.count >= 11 else { return nil }
        guard var reader = try? ISOByteReader(data: data),
              let _ = try? reader.readUInt8(),
              let channelCount = try? reader.readUInt8(),
              let preSkip = try? reader.readUInt16(),
              let inputRate = try? reader.readUInt32(),
              let outputGain = try? reader.readUInt16(),
              let mappingFamily = try? reader.readUInt8() else { return nil }
        var mapping: [UInt8] = [mappingFamily]
        if mappingFamily != 0 {
            guard let streamCount = try? reader.readUInt8(),
                  let coupledCount = try? reader.readUInt8() else { return nil }
            mapping.append(streamCount)
            mapping.append(coupledCount)
            let count = Int(channelCount)
            guard count >= 0, count <= reader.remaining, let table = try? reader.readBytes(count) else { return nil }
            mapping.append(contentsOf: table)
        }
        var cookie = Data("OpusHead".utf8)
        cookie.append(1)
        cookie.append(channelCount)
        cookie.append(UInt8(preSkip & 0xFF)); cookie.append(UInt8((preSkip >> 8) & 0xFF))
        cookie.append(UInt8(inputRate & 0xFF))
        cookie.append(UInt8((inputRate >> 8) & 0xFF))
        cookie.append(UInt8((inputRate >> 16) & 0xFF))
        cookie.append(UInt8((inputRate >> 24) & 0xFF))
        cookie.append(UInt8(outputGain & 0xFF)); cookie.append(UInt8((outputGain >> 8) & 0xFF))
        cookie.append(contentsOf: mapping)
        return (cookie, Int(channelCount), Int(inputRate))
    }

    private struct FLACStreamInfo {
        let sampleRate: Int
        let channels: Int
        let bitsPerSample: Int
    }

    private static func parseFLACStreamInfo(_ payload: Data) -> FLACStreamInfo? {
        guard var reader = try? ISOByteReader(data: payload) else { return nil }
        while reader.remaining >= 4 {
            guard let header = try? reader.readUInt8(),
                  let lengthData = try? reader.readBytes(3) else { return nil }
            let length = (Int(lengthData[0]) << 16) | (Int(lengthData[1]) << 8) | Int(lengthData[2])
            if (header & 0x7F) == 0 {
                guard let block = try? reader.readData(min(length, 34)),
                      let info = parseFLACStreamInfoBlock(block) else { return nil }
                return info
            }
            guard (try? reader.skip(length)) != nil else { return nil }
            if header & 0x80 != 0 { break }
        }
        return nil
    }

    private static func parseFLACStreamInfoBlock(_ block: Data) -> FLACStreamInfo? {
        guard block.count >= 18 else { return nil }
        let base = block.startIndex
        let b0 = block[base + 10], b1 = block[base + 11], b2 = block[base + 12], b3 = block[base + 13]
        let sampleRate = (Int(b0) << 12) | (Int(b1) << 4) | (Int(b2) >> 4)
        let channels = Int((b2 >> 1) & 0x07) + 1
        let bits = ((Int(b2) & 0x01) << 4 | Int(b3 >> 4)) + 1
        guard sampleRate > 0 else { return nil }
        return FLACStreamInfo(sampleRate: sampleRate, channels: channels, bitsPerSample: bits)
    }
}
