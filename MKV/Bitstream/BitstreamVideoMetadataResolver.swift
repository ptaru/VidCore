import Foundation
import MediaCore

public final class BitstreamVideoMetadataResolver {
    private enum CodecKind {
        case avc
        case hevc
    }

    private struct ConfigParseResult {
        var lengthSize: Int
    }

    private struct HEVCConfigurationArray {
        var headerByte: UInt8
        var nalType: Int
        var nalus: [Data]
    }

    private struct CodecParameterSets {
        private(set) var vps: [Data] = []
        private(set) var sps: [Data] = []
        private(set) var pps: [Data] = []
        private var seen: Set<[UInt8]> = []

        mutating func addHEVC(nalType: Int, nal: Data) {
            switch nalType {
            case 32: appendUnique(nal: nal, target: .vps)
            case 33: appendUnique(nal: nal, target: .sps)
            case 34: appendUnique(nal: nal, target: .pps)
            default: break
            }
        }

        mutating func addAVC(nalType: Int, nal: Data) {
            switch nalType {
            case 7: appendUnique(nal: nal, target: .sps)
            case 8: appendUnique(nal: nal, target: .pps)
            default: break
            }
        }

        var hasAVCRequired: Bool {
            !sps.isEmpty && !pps.isEmpty
        }

        var hasHEVCRequired: Bool {
            !vps.isEmpty && !sps.isEmpty && !pps.isEmpty
        }

        private enum Target {
            case vps
            case sps
            case pps
        }

        private mutating func appendUnique(nal: Data, target: Target) {
            let key = [UInt8](nal)
            if seen.insert(key).inserted {
                switch target {
                case .vps:
                    vps.append(nal)
                case .sps:
                    sps.append(nal)
                case .pps:
                    pps.append(nal)
                }
            }
        }
    }

    private let packetScanLimit: Int

    public init(packetScanLimit: Int = 2000) {
        self.packetScanLimit = max(1, packetScanLimit)
    }

    public func supports(codecID: String) -> Bool {
        codecKind(for: codecID) != nil
    }

    @concurrent
    public func resolve(
        codecID: String,
        codecPrivate: Data?,
        strippedHeader: Data? = nil,
        samples: [MKVSampleModel],
        byteSource: MKVByteSource,
        containerFallback: MKVVideoBitstreamMetadata?,
        context: IndexingContext? = nil
    ) async throws -> BitstreamCodecConfigResult {
        guard let kind = codecKind(for: codecID) else {
            throw MKVProviderError.unsupported("Unsupported codec for bitstream metadata: \(codecID)")
        }

        guard let codecPrivate else {
            throw MKVProviderError.invalidData("Missing codec private for video track")
        }

        var resolved = containerFallback ?? MKVVideoBitstreamMetadata(confidence: .fallback)
        var bitstream = MKVVideoBitstreamMetadata(confidence: .definitive)
        var parameterSets = CodecParameterSets()

        let config = parseConfiguration(codecPrivate, kind: kind, into: &bitstream, parameterSets: &parameterSets)
        let initialVPS = parameterSets.vps.count
        let initialSPS = parameterSets.sps.count
        let initialPPS = parameterSets.pps.count

        var packetsScanned = 0
        var packetCandidates = 0
        var limiterHit: ProbeLimiterHit?
        if !hasRequiredParameterSets(kind: kind, parameterSets: parameterSets) {
            let limited = Array(samples.prefix(packetScanLimit))
            packetCandidates = limited.count
            let prioritized = prioritizeSamples(limited)
            for sample in prioritized {
                packetsScanned += 1
                let stored = try await readSample(sample, byteSource: byteSource, context: context)
                let data = strippedHeader.map { $0 + stored } ?? stored
                parsePacketNALs(data: data, kind: kind, lengthSize: config.lengthSize, into: &bitstream, parameterSets: &parameterSets)
                if hasRequiredParameterSets(kind: kind, parameterSets: parameterSets) {
                    break
                }
            }
            if packetCandidates >= packetScanLimit, packetsScanned >= packetScanLimit {
                limiterHit = .packetLimitHit
            }
        }

        if !hasRequiredParameterSets(kind: kind, parameterSets: parameterSets) {
            throw MKVProviderError.invalidData("Failed to recover required parameter sets from first \(packetScanLimit) packets")
        }

        let hydratedConfig = try buildHydratedCodecPrivate(kind: kind, original: codecPrivate, parameterSets: parameterSets)

        mergeBitstreamFields(from: bitstream, into: &resolved)
        resolved.confidence = .definitive

        let configSource = inferConfigSource(
            kind: kind,
            initialVPS: initialVPS,
            initialSPS: initialSPS,
            initialPPS: initialPPS,
            finalSets: parameterSets
        )

        return BitstreamCodecConfigResult(
            metadata: resolved,
            hydratedCodecPrivate: hydratedConfig,
            parameterSetSource: configSource,
            packetsScanned: packetsScanned,
            limiterHit: limiterHit,
            foundVPS: parameterSets.vps.count,
            foundSPS: parameterSets.sps.count,
            foundPPS: parameterSets.pps.count
        )
    }

    /// Metadata from the AVC/HEVC configuration record alone, merged over the container's; nil for other codecs.
    /// Reads no packets, so parameter sets carried only in-band are not consulted.
    public func codecPrivateMetadata(
        codecID: String, codecPrivate: Data?, containerFallback: MKVVideoBitstreamMetadata?
    ) -> MKVVideoBitstreamMetadata? {
        guard let kind = codecKind(for: codecID), let codecPrivate else { return nil }
        var resolved = containerFallback ?? MKVVideoBitstreamMetadata(confidence: .fallback)
        var bitstream = MKVVideoBitstreamMetadata(confidence: .definitive)
        var parameterSets = CodecParameterSets()
        _ = parseConfiguration(codecPrivate, kind: kind, into: &bitstream, parameterSets: &parameterSets)
        mergeBitstreamFields(from: bitstream, into: &resolved)
        return resolved
    }

    private func codecKind(for codecID: String) -> CodecKind? {
        let id = codecID.uppercased()
        if id.contains("AVC") {
            return .avc
        }
        if id.contains("HEVC") {
            return .hevc
        }
        return nil
    }

    private func inferConfigSource(kind: CodecKind, initialVPS: Int, initialSPS: Int, initialPPS: Int, finalSets: CodecParameterSets) -> MKVCodecConfigSource {
        let initiallyComplete: Bool
        switch kind {
        case .avc:
            initiallyComplete = initialSPS > 0 && initialPPS > 0
        case .hevc:
            initiallyComplete = initialVPS > 0 && initialSPS > 0 && initialPPS > 0
        }

        if initiallyComplete {
            return .containerOnly
        }

        let hadAnyInitially = initialVPS > 0 || initialSPS > 0 || initialPPS > 0
        if hadAnyInitially {
            return .mixed
        }

        if finalSets.vps.count > 0 || finalSets.sps.count > 0 || finalSets.pps.count > 0 {
            return .bitstreamHydrated
        }

        return .containerOnly
    }

    private func hasRequiredParameterSets(kind: CodecKind, parameterSets: CodecParameterSets) -> Bool {
        switch kind {
        case .avc:
            return parameterSets.hasAVCRequired
        case .hevc:
            return parameterSets.hasHEVCRequired
        }
    }

    private func prioritizeSamples(_ samples: [MKVSampleModel]) -> [MKVSampleModel] {
        let keyframes = samples.filter { $0.keyframe }
        if keyframes.isEmpty {
            return samples
        }
        var usedOffsets = Set(keyframes.map { $0.offset })
        var ordered = keyframes
        for sample in samples where !usedOffsets.contains(sample.offset) {
            ordered.append(sample)
            usedOffsets.insert(sample.offset)
        }
        return ordered
    }

    private func readSample(_ sample: MKVSampleModel, byteSource: MKVByteSource,
                            context: IndexingContext?) async throws -> Data {
        guard sample.size > 0 else { return Data() }
        return try await byteSource.readData(length: sample.size, from: sample.offset,
            context: context, timeoutSeconds: 5)
    }

    private func parseConfiguration(_ data: Data, kind: CodecKind, into metadata: inout MKVVideoBitstreamMetadata, parameterSets: inout CodecParameterSets) -> ConfigParseResult {
        switch kind {
        case .avc:
            return parseAVCConfiguration(data, into: &metadata, parameterSets: &parameterSets)
        case .hevc:
            return parseHEVCConfiguration(data, into: &metadata, parameterSets: &parameterSets)
        }
    }

    private func parseAVCConfiguration(_ data: Data, into metadata: inout MKVVideoBitstreamMetadata, parameterSets: inout CodecParameterSets) -> ConfigParseResult {
        guard data.count >= 7 else {
            return ConfigParseResult(lengthSize: 4)
        }

        metadata.profileIDC = Int(data[1])
        metadata.levelIDC = Int(data[3])
        let lengthSize = Int(data[4] & 0x03) + 1
        let spsCount = Int(data[5] & 0x1F)

        var offset = 6
        for _ in 0..<spsCount {
            guard offset + 2 <= data.count else { break }
            let spsLen = Int(data[offset]) << 8 | Int(data[offset + 1])
            offset += 2
            guard offset + spsLen <= data.count else { break }
            let sps = data.subdata(in: offset..<(offset + spsLen))
            offset += spsLen
            parameterSets.addAVC(nalType: 7, nal: sps)
            parseAVCSPS(sps, into: &metadata)
        }

        if offset < data.count {
            let ppsCount = Int(data[offset])
            offset += 1
            for _ in 0..<ppsCount {
                guard offset + 2 <= data.count else { break }
                let ppsLen = Int(data[offset]) << 8 | Int(data[offset + 1])
                offset += 2
                guard offset + ppsLen <= data.count else { break }
                let pps = data.subdata(in: offset..<(offset + ppsLen))
                offset += ppsLen
                parameterSets.addAVC(nalType: 8, nal: pps)
            }
        }

        if metadata.bitDepthLuma == nil {
            metadata.bitDepthLuma = 8
            metadata.bitDepthChroma = 8
        }

        return ConfigParseResult(lengthSize: lengthSize)
    }

    private func parseHEVCConfiguration(_ data: Data, into metadata: inout MKVVideoBitstreamMetadata, parameterSets: inout CodecParameterSets) -> ConfigParseResult {
        guard data.count >= 23 else {
            return ConfigParseResult(lengthSize: 4)
        }

        metadata.profileIDC = Int(data[1] & 0x1F)
        metadata.levelIDC = Int(data[12])
        metadata.chromaFormat = Int(data[16] & 0x03)
        metadata.bitDepthLuma = Int(data[17] & 0x07) + 8
        metadata.bitDepthChroma = Int(data[18] & 0x07) + 8

        let lengthSize = Int(data[21] & 0x03) + 1
        let numOfArrays = Int(data[22])
        var offset = 23

        for _ in 0..<numOfArrays {
            guard offset + 3 <= data.count else { break }
            let nalType = Int(data[offset] & 0x3F)
            let numNalus = Int(data[offset + 1]) << 8 | Int(data[offset + 2])
            offset += 3
            for _ in 0..<numNalus {
                guard offset + 2 <= data.count else { break }
                let nalLength = Int(data[offset]) << 8 | Int(data[offset + 1])
                offset += 2
                guard offset + nalLength <= data.count else { break }
                let nal = data.subdata(in: offset..<(offset + nalLength))
                offset += nalLength

                if nalType == 32 || nalType == 33 || nalType == 34 {
                    parameterSets.addHEVC(nalType: nalType, nal: nal)
                }
                if nalType == 33 {
                    parseHEVCSPS(nal, into: &metadata)
                } else if nalType == 39 || nalType == 40 {
                    parseSEI(nal: nal, kind: .hevc, into: &metadata)
                }
            }
        }

        return ConfigParseResult(lengthSize: lengthSize)
    }

    private func parsePacketNALs(data: Data, kind: CodecKind, lengthSize: Int, into metadata: inout MKVVideoBitstreamMetadata, parameterSets: inout CodecParameterSets) {
        for nal in extractNALUnits(from: data, lengthSize: lengthSize, kind: kind) {
            switch kind {
            case .avc:
                let nalType = Int(nal.first ?? 0) & 0x1F
                if nalType == 7 {
                    parameterSets.addAVC(nalType: 7, nal: nal)
                    parseAVCSPS(nal, into: &metadata)
                } else if nalType == 8 {
                    parameterSets.addAVC(nalType: 8, nal: nal)
                } else if nalType == 6 {
                    parseSEI(nal: nal, kind: .avc, into: &metadata)
                }
            case .hevc:
                guard nal.count > 1 else { continue }
                let nalType = Int((nal[0] >> 1) & 0x3F)
                if nalType == 32 || nalType == 33 || nalType == 34 {
                    parameterSets.addHEVC(nalType: nalType, nal: nal)
                }
                if nalType == 33 {
                    parseHEVCSPS(nal, into: &metadata)
                } else if nalType == 39 || nalType == 40 {
                    parseSEI(nal: nal, kind: .hevc, into: &metadata)
                }
            }
        }
    }

    private func extractNALUnits(from data: Data, lengthSize: Int, kind: CodecKind) -> [Data] {
        let codec: NALCodec = kind == .avc ? .avc : .hevc
        let types: Set<Int> = kind == .avc ? [6, 7, 8] : [32, 33, 34, 39, 40]
        return NALUnits.split(data, lengthSize: lengthSize) { types.contains(codec.type(of: $0)) }
            .filter { $0.count >= codec.headerSize }
    }

    private func buildHydratedCodecPrivate(kind: CodecKind, original: Data, parameterSets: CodecParameterSets) throws -> Data {
        switch kind {
        case .avc:
            return try buildAVCConfiguration(original: original, parameterSets: parameterSets)
        case .hevc:
            return try buildHEVCConfiguration(original: original, parameterSets: parameterSets)
        }
    }

    private func buildAVCConfiguration(original: Data, parameterSets: CodecParameterSets) throws -> Data {
        guard original.count >= 6 else {
            throw MKVProviderError.invalidData("Invalid avcC header")
        }
        guard parameterSets.hasAVCRequired else {
            throw MKVProviderError.invalidData("Missing AVC SPS/PPS")
        }

        var out = Data(original.prefix(5))
        let spsCount = min(parameterSets.sps.count, 31)
        out.append((original[5] & 0xE0) | UInt8(spsCount))

        for sps in parameterSets.sps.prefix(spsCount) {
            appendUInt16(Int(sps.count), to: &out)
            out.append(sps)
        }

        let ppsCount = min(parameterSets.pps.count, 255)
        out.append(UInt8(ppsCount))
        for pps in parameterSets.pps.prefix(ppsCount) {
            appendUInt16(Int(pps.count), to: &out)
            out.append(pps)
        }

        return out
    }

    private func buildHEVCConfiguration(original: Data, parameterSets: CodecParameterSets) throws -> Data {
        guard original.count >= 23 else {
            throw MKVProviderError.invalidData("Invalid hvcC header")
        }
        guard parameterSets.hasHEVCRequired else {
            throw MKVProviderError.invalidData("Missing HEVC VPS/SPS/PPS")
        }

        var out = Data(original.prefix(22))
        let requiredTypes = [32, 33, 34]

        var arrays: [HEVCConfigurationArray] = []
        var emittedRequiredTypes: Set<Int> = []

        if let originalArrays = parseHEVCConfigurationArrays(original) {
            for array in originalArrays {
                switch array.nalType {
                case 32, 33, 34:
                    if emittedRequiredTypes.contains(array.nalType) {
                        continue
                    }
                    arrays.append(
                        HEVCConfigurationArray(
                            headerByte: 0x80 | UInt8(array.nalType),
                            nalType: array.nalType,
                            nalus: hevcParameterSets(for: array.nalType, parameterSets: parameterSets)
                        )
                    )
                    emittedRequiredTypes.insert(array.nalType)
                default:
                    // Preserve non-required NAL arrays from the original hvcC payload.
                    arrays.append(array)
                }
            }
        }

        for nalType in requiredTypes where !emittedRequiredTypes.contains(nalType) {
            arrays.append(
                HEVCConfigurationArray(
                    headerByte: 0x80 | UInt8(nalType),
                    nalType: nalType,
                    nalus: hevcParameterSets(for: nalType, parameterSets: parameterSets)
                )
            )
            emittedRequiredTypes.insert(nalType)
        }

        let boundedArrays = Array(arrays.prefix(255))
        out.append(UInt8(boundedArrays.count))

        for array in boundedArrays {
            appendHEVCArray(array, to: &out)
        }

        return out
    }

    private func parseHEVCConfigurationArrays(_ data: Data) -> [HEVCConfigurationArray]? {
        guard data.count >= 23 else { return nil }
        let numOfArrays = Int(data[22])
        var offset = 23
        var arrays: [HEVCConfigurationArray] = []

        for _ in 0..<numOfArrays {
            guard offset + 3 <= data.count else { return nil }
            let headerByte = data[offset]
            let nalType = Int(headerByte & 0x3F)
            let numNalus = Int(data[offset + 1]) << 8 | Int(data[offset + 2])
            offset += 3

            var nalus: [Data] = []
            for _ in 0..<numNalus {
                guard offset + 2 <= data.count else { return nil }
                let nalLength = Int(data[offset]) << 8 | Int(data[offset + 1])
                offset += 2
                guard nalLength > 0, offset + nalLength <= data.count else { return nil }
                nalus.append(data.subdata(in: offset..<(offset + nalLength)))
                offset += nalLength
            }

            arrays.append(
                HEVCConfigurationArray(
                    headerByte: headerByte,
                    nalType: nalType,
                    nalus: nalus
                )
            )
        }

        return arrays
    }

    private func hevcParameterSets(for nalType: Int, parameterSets: CodecParameterSets) -> [Data] {
        switch nalType {
        case 32:
            return parameterSets.vps
        case 33:
            return parameterSets.sps
        case 34:
            return parameterSets.pps
        default:
            return []
        }
    }

    private func appendHEVCArray(_ array: HEVCConfigurationArray, to out: inout Data) {
        out.append(array.headerByte)
        appendUInt16(min(array.nalus.count, 65535), to: &out)
        for nal in array.nalus.prefix(65535) {
            appendUInt16(min(nal.count, 65535), to: &out)
            out.append(nal.prefix(65535))
        }
    }

    private func appendUInt16(_ value: Int, to data: inout Data) {
        let clipped = max(0, min(65535, value))
        data.append(UInt8((clipped >> 8) & 0xFF))
        data.append(UInt8(clipped & 0xFF))
    }


    private func parseSEI(nal: Data, kind: CodecKind, into metadata: inout MKVVideoBitstreamMetadata) {
        let headerSize = (kind == .avc) ? 1 : 2
        guard nal.count > headerSize else { return }
        let payload = Data(nal.dropFirst(headerSize))
        let rbsp = rbspBytes(from: payload)

        for (type, body) in SEIMessages(rbsp: rbsp) {
            // Retain the Matroska scanner's stop rule for empty messages.
            guard !body.isEmpty else { break }
            switch type {
            case 137:
                if let display = MasteringDisplayColorVolume(payload: rbsp[body]) {
                    metadata.masteringDisplay = display
                }
            case 144:
                if let light = ContentLightLevel(payload: rbsp[body]) {
                    metadata.contentLight = light
                }
            default:
                continue
            }
        }
    }

    private func parseAVCSPS(_ nal: Data, into metadata: inout MKVVideoBitstreamMetadata) {
        guard let sps = AVCSequenceParameterSet(nal: nal) else { return }
        metadata.profileIDC = metadata.profileIDC ?? sps.profileIDC
        metadata.levelIDC = metadata.levelIDC ?? sps.levelIDC
        metadata.chromaFormat = metadata.chromaFormat ?? sps.chromaFormatIDC
        metadata.bitDepthLuma = metadata.bitDepthLuma ?? sps.bitDepthLuma
        metadata.bitDepthChroma = metadata.bitDepthChroma ?? sps.bitDepthChroma
        applyPicture(width: sps.width, height: sps.height, crop: sps.crop, to: &metadata)
        if let vui = sps.vui { apply(vui, to: &metadata) }
    }

    private func parseHEVCSPS(_ nal: Data, into metadata: inout MKVVideoBitstreamMetadata) {
        guard let sps = HEVCSequenceParameterSet(nal: nal) else { return }
        metadata.profileIDC = metadata.profileIDC ?? sps.profileIDC
        metadata.levelIDC = metadata.levelIDC ?? sps.levelIDC
        metadata.chromaFormat = metadata.chromaFormat ?? sps.chromaFormatIDC
        metadata.bitDepthLuma = metadata.bitDepthLuma ?? sps.bitDepthLuma
        metadata.bitDepthChroma = metadata.bitDepthChroma ?? sps.bitDepthChroma
        applyPicture(width: sps.width, height: sps.height, crop: sps.crop, to: &metadata)
        if let vui = sps.vui { apply(vui, to: &metadata) }
    }

    /// Earlier values win, as for the other SPS fields.
    private func applyPicture(width: Int, height: Int, crop: CropWindow, to metadata: inout MKVVideoBitstreamMetadata) {
        guard width > 0, height > 0,
              let encodedWidth = Int32(exactly: width),
              let encodedHeight = Int32(exactly: height) else { return }
        metadata.encodedWidth = metadata.encodedWidth ?? encodedWidth
        metadata.encodedHeight = metadata.encodedHeight ?? encodedHeight
        let croppedWidth = width - crop.left - crop.right
        let croppedHeight = height - crop.top - crop.bottom
        if croppedWidth > 0, let codedWidth = Int32(exactly: croppedWidth) {
            metadata.codedWidth = metadata.codedWidth ?? codedWidth
        }
        if croppedHeight > 0, let codedHeight = Int32(exactly: croppedHeight) {
            metadata.codedHeight = metadata.codedHeight ?? codedHeight
        }
        if let aperture = crop.cleanAperture(width: width, height: height),
           let apertureWidth = Int32(exactly: aperture.width),
           let apertureHeight = Int32(exactly: aperture.height) {
            metadata.cleanApertureWidth = metadata.cleanApertureWidth ?? apertureWidth
            metadata.cleanApertureHeight = metadata.cleanApertureHeight ?? apertureHeight
            metadata.cleanApertureHorizontalOffset = metadata.cleanApertureHorizontalOffset ?? aperture.horizontalOffset
            metadata.cleanApertureVerticalOffset = metadata.cleanApertureVerticalOffset ?? aperture.verticalOffset
        }
    }

    /// VUI values replace container ones: the bitstream describes the pictures.
    private func apply(_ vui: VideoUsabilityInfo, to metadata: inout MKVVideoBitstreamMetadata) {
        if let ratio = vui.sampleAspectRatio {
            metadata.sampleAspectRatioNum = ratio.horizontal
            metadata.sampleAspectRatioDen = ratio.vertical
        }
        if let fullRange = vui.fullRange { metadata.fullRange = fullRange }
        if let location = vui.chromaSampleLocation {
            metadata.bitstreamChromaLocationTop = location.top
            metadata.bitstreamChromaLocationBottom = location.bottom
        }
        if let color = vui.color {
            metadata.colorPrimariesCode = color.primaries
            metadata.transferCharacteristicsCode = color.transfer
            metadata.matrixCoefficientsCode = color.matrix
        }
    }

    private func rbspBytes(from data: Data) -> Data {
        RBSP.decode(data)
    }

    private func mergeBitstreamFields(from bitstream: MKVVideoBitstreamMetadata, into resolved: inout MKVVideoBitstreamMetadata) {
        if let value = bitstream.bitDepthLuma { resolved.bitDepthLuma = value }
        if let value = bitstream.bitDepthChroma { resolved.bitDepthChroma = value }
        if let value = bitstream.colorPrimariesCode { resolved.colorPrimariesCode = value }
        if let value = bitstream.transferCharacteristicsCode { resolved.transferCharacteristicsCode = value }
        if let value = bitstream.matrixCoefficientsCode { resolved.matrixCoefficientsCode = value }
        if let value = bitstream.fullRange { resolved.fullRange = value }
        if let value = bitstream.chromaFormat { resolved.chromaFormat = value }
        if let value = bitstream.bitstreamChromaLocationTop { resolved.bitstreamChromaLocationTop = value }
        if let value = bitstream.bitstreamChromaLocationBottom { resolved.bitstreamChromaLocationBottom = value }
        if let value = bitstream.profileIDC { resolved.profileIDC = value }
        if let value = bitstream.levelIDC { resolved.levelIDC = value }
        if let value = bitstream.encodedWidth { resolved.encodedWidth = value }
        if let value = bitstream.encodedHeight { resolved.encodedHeight = value }
        if let value = bitstream.codedWidth { resolved.codedWidth = value }
        if let value = bitstream.codedHeight { resolved.codedHeight = value }
        if let value = bitstream.cleanApertureWidth { resolved.cleanApertureWidth = value }
        if let value = bitstream.cleanApertureHeight { resolved.cleanApertureHeight = value }
        if let value = bitstream.cleanApertureHorizontalOffset { resolved.cleanApertureHorizontalOffset = value }
        if let value = bitstream.cleanApertureVerticalOffset { resolved.cleanApertureVerticalOffset = value }
        if let value = bitstream.sampleAspectRatioNum { resolved.sampleAspectRatioNum = value }
        if let value = bitstream.sampleAspectRatioDen { resolved.sampleAspectRatioDen = value }
        if let value = bitstream.masteringDisplay { resolved.masteringDisplay = value }
        if let value = bitstream.contentLight { resolved.contentLight = value }
    }
}
