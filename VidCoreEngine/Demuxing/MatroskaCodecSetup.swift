import Foundation

/// Codec setup implied by a Matroska track but not stored, built as libavformat's Matroska
/// demuxer builds it so such files stay on `MKVDemuxer`.
enum MatroskaCodecSetup {
    /// ISO/IEC 14496-3 sampling-frequency indices.
    private static let aacSampleRates: [Double] = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350,
    ]

    /// The first index whose rate is at or below `rate`, as libavformat picks it.
    private static func aacSampleRateIndex(_ rate: Double) -> Int {
        aacSampleRates.firstIndex { $0 <= rate } ?? aacSampleRates.count
    }

    /// AudioSpecificConfig for an AAC track without CodecPrivate. Object type comes from a legacy
    /// CodecID (`A_AAC/MPEG4/LC/SBR`…), defaulting to LC; SBR adds explicit HE-AAC with output rate.
    static func aacAudioSpecificConfig(
        codecID: String, samplingFrequency: Double?, outputSamplingFrequency: Double?, channels: UInt32?
    ) -> Data? {
        guard let rate = samplingFrequency, rate > 0 else { return nil }
        let name = codecID.uppercased()
        let objectType: UInt8 = name.contains("MAIN") ? 1 : name.contains("SSR") ? 3 : name.contains("LTP") ? 4 : 2
        let index = UInt8(aacSampleRateIndex(rate))
        let channelConfiguration = UInt8(min(channels ?? 2, 7))
        var config = Data([
            objectType << 3 | (index & 0x0E) >> 1,
            (index & 0x01) << 7 | channelConfiguration << 3,
        ])
        if name.contains("SBR") {
            let output = outputSamplingFrequency.flatMap { $0 > 0 ? $0 : nil } ?? rate * 2
            config += [0x56, 0xE5, 0x80 | UInt8(aacSampleRateIndex(output)) << 3]
        }
        return config
    }

    /// 22-byte `TTA1` header libavcodec's TTA decoder reads as extradata; sample count (sizes the
    /// final frame) comes from Segment duration.
    static func ttaHeader(channels: UInt32?, bitDepth: UInt32?, sampleRate: Double?, durationNanoseconds: Int64?) -> Data? {
        guard let channels, (1...UInt32(UInt16.max)).contains(channels),
              let bitDepth, (1...UInt32(UInt16.max)).contains(bitDepth),
              let sampleRate, sampleRate > 0, sampleRate <= Double(UInt32.max),
              let duration = durationNanoseconds, duration > 0 else { return nil }
        let samples = (Double(duration) / 1e9 * sampleRate).rounded()
        guard samples > 0, samples <= Double(UInt32.max) else { return nil }

        var header = Data("TTA1".utf8)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        append(UInt16(1))
        append(UInt16(channels))
        append(UInt16(bitDepth))
        append(UInt32(sampleRate))
        append(UInt32(samples))
        header.append(contentsOf: [0, 0, 0, 0])
        return header
    }

    /// The 8-byte `icpf` atom header to put before a `frameSize`-byte ProRes frame (Matroska loses it).
    static func proResFrameHeader(frameSize: Int) -> Data? {
        guard frameSize >= 0, frameSize <= Int(UInt32.max) - 8 else { return nil }
        var header = Data()
        withUnsafeBytes(of: UInt32(frameSize + 8).bigEndian) { header.append(contentsOf: $0) }
        header.append(contentsOf: Array("icpf".utf8))
        return header
    }

    /// True for an hvcC record that declares no parameter-set arrays.
    static func hevcConfigurationLacksParameterSets(codecID: String, extradata: Data?) -> Bool {
        guard codecID == "V_MPEGH/ISO/HEVC", let extradata, extradata.count >= 23 else { return false }
        return extradata[extradata.startIndex + 22] == 0
    }

    /// Sequence header and its extensions from the start of an MPEG-2 packet, for Matroska
    /// V_MPEG2 tracks without CodecPrivate (as FFmpeg's Matroska muxer writes). Nil when the
    /// packet reaches its picture or slices without a sequence header.
    static func mpeg2SequenceExtradata(fromPacket packet: Data) -> Data? {
        let bytes = [UInt8](packet)
        var start: Int?
        var index = 0
        while index + 4 <= bytes.count {
            guard bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 else {
                index += 1
                continue
            }
            let code = bytes[index + 3]
            let isSlice = code >= 0x01 && code <= 0xAF
            if let start {
                if code == 0xB8 || code == 0x00 || isSlice {
                    return start < index ? Data(bytes[start..<index]) : nil
                }
            } else if code == 0xB3 {
                start = index
            } else if code == 0x00 || isSlice {
                return nil
            }
            index += 4
        }
        if let start, start < bytes.count { return Data(bytes[start...]) }
        return nil
    }

    /// hvcC header with VPS/SPS/PPS arrays added from a length-prefixed packet; nil if packet
    /// lacks an SPS or PPS.
    static func hevcConfiguration(_ header: Data, addingParameterSetsFrom packet: Data) -> Data? {
        let header = Data(header.prefix(23))
        guard header.count == 23 else { return nil }
        let lengthSize = Int(header[21] & 3) + 1
        var units: [UInt8: [Data]] = [:]
        let bytes = [UInt8](packet)
        var offset = 0
        while offset + lengthSize <= bytes.count {
            var length = 0
            for byte in bytes[offset..<offset + lengthSize] { length = length << 8 | Int(byte) }
            offset += lengthSize
            guard length > 1, offset + length <= bytes.count else { break }
            let type = (bytes[offset] >> 1) & 0x3F
            if (32...34).contains(type) { units[type, default: []].append(Data(bytes[offset..<offset + length])) }
            offset += length
        }
        guard units[33] != nil, units[34] != nil else { return nil }
        var record = header
        let types: [UInt8] = [32, 33, 34].filter { units[$0] != nil }
        record[22] = UInt8(types.count)
        for type in types {
            let nals = units[type] ?? []
            record.append(0x80 | type)
            record.append(contentsOf: [UInt8(nals.count >> 8), UInt8(nals.count & 0xFF)])
            for nal in nals {
                record.append(contentsOf: [UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)])
                record.append(nal)
            }
        }
        return record
    }
}
