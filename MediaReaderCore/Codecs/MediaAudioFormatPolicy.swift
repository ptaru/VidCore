import Foundation
import AudioToolbox

public enum MediaAudioFormatPolicy {
    public static func inferredAudioFourCC(from codecName: String) -> String? {
        let upper = codecName.uppercased()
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

    public static func isFloatingPointPCM(codecName: String) -> Bool {
        codecName.uppercased().contains("FLOAT")
    }

    public static func isBigEndianPCM(codecName: String) -> Bool {
        let upper = codecName.uppercased()
        return upper.contains("BIG") || upper.contains("/BE")
    }

    public static func defaultFramesPerPacket(for formatID: AudioFormatID) -> UInt32 {
        switch formatID {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2,
             kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD, kAudioFormatMPEG4AAC_ELD_SBR:
            return 1024
        case kAudioFormatOpus:
            return 960
        case kAudioFormatMPEGLayer3:
            return 1152
        case kAudioFormatAC3:
            return 1536
        case kAudioFormatEnhancedAC3:
            // E-AC-3 can legally carry 256/512/768/1536 samples per syncframe.
            return 0
        case kAudioFormatLinearPCM:
            return 1
        default:
            return 0
        }
    }

    /// Speakers per channel count as Apple labels them: WAVE masks for PCM, ALAC layouts, else MPEG order.
    public static func channelLayoutTag(for formatID: AudioFormatID, channels: UInt32) -> AudioChannelLayoutTag {
        let mpeg = [kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_MPEG_3_0_A,
                    kAudioChannelLayoutTag_Quadraphonic, kAudioChannelLayoutTag_MPEG_5_0_A,
                    kAudioChannelLayoutTag_MPEG_5_1_A, kAudioChannelLayoutTag_MPEG_6_1_A,
                    kAudioChannelLayoutTag_MPEG_7_1_C]
        let wave = [kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_MPEG_3_0_A,
                    kAudioChannelLayoutTag_WAVE_4_0_B, kAudioChannelLayoutTag_WAVE_5_0_B,
                    kAudioChannelLayoutTag_WAVE_5_1_B, kAudioChannelLayoutTag_WAVE_6_1, kAudioChannelLayoutTag_WAVE_7_1]
        let alac = [kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_MPEG_3_0_B,
                    kAudioChannelLayoutTag_MPEG_4_0_B, kAudioChannelLayoutTag_MPEG_5_0_D,
                    kAudioChannelLayoutTag_MPEG_5_1_D, kAudioChannelLayoutTag_AAC_6_1,
                    kAudioChannelLayoutTag_MPEG_7_1_B]
        let tags = formatID == kAudioFormatLinearPCM ? wave : formatID == kAudioFormatAppleLossless ? alac : mpeg
        guard (1...tags.count).contains(Int(channels)) else { return kAudioChannelLayoutTag_Unknown | channels }
        return tags[Int(channels) - 1]
    }

    /// The Vorbis channel order that Opus mapping family 1 uses.
    public static func vorbisChannelLayoutTag(channels: UInt32) -> AudioChannelLayoutTag? {
        let tags = [kAudioChannelLayoutTag_Ogg_3_0, kAudioChannelLayoutTag_WAVE_4_0_B,
                    kAudioChannelLayoutTag_Ogg_5_0, kAudioChannelLayoutTag_Ogg_5_1,
                    kAudioChannelLayoutTag_Ogg_6_1, kAudioChannelLayoutTag_Ogg_7_1]
        return (3...8).contains(channels) ? tags[Int(channels) - 3] : nil
    }

    /// The layout Core Audio reads from an AAC `esds` cookie, if it has the track's channel count.
    public static func aacChannelLayoutTag(esds: Data, channels: UInt32) -> AudioChannelLayoutTag? {
        esds.withUnsafeBytes { cookie -> AudioChannelLayoutTag? in
            guard let base = cookie.baseAddress else { return nil }
            var size: UInt32 = 0
            guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutFromESDS,
                                             UInt32(cookie.count), base, &size) == noErr,
                  size >= UInt32(MemoryLayout<AudioChannelLayoutTag>.size) else { return nil }
            var layout = [UInt32](repeating: 0, count: (Int(size) + 3) / 4)
            guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutFromESDS,
                                         UInt32(cookie.count), base, &size, &layout) == noErr,
                  layout[0] & 0xFFFF == channels else { return nil }
            return layout[0]
        }
    }

    /// Matroska FLAC CodecPrivate (`fLaC` metadata) to Core Audio `dfLa` cookie, source bit-depth flags and block size.
    public static func flacConfiguration(_ codecPrivate: Data)
        -> (cookie: Data, formatFlags: AudioFormatFlags, framesPerPacket: UInt32)? {
        // Marker, 4-byte block header, then the 34-byte STREAMINFO, which is always the first block.
        let bytes = [UInt8](codecPrivate.prefix(42))
        guard bytes.count == 42, bytes.starts(with: Array("fLaC".utf8)),
              bytes[4] & 0x7F == 0, bytes[5] == 0, bytes[6] == 0, bytes[7] == 34 else { return nil }
        let streamInfo = bytes[8...]
        let maximumBlockSize = UInt32(bytes[10]) << 8 | UInt32(bytes[11])
        let bitsPerSample = (Int(bytes[20] & 1) << 4 | Int(bytes[21] >> 4)) + 1
        let formatFlags: AudioFormatFlags
        switch bitsPerSample {
        case 16: formatFlags = kAppleLosslessFormatFlag_16BitSourceData
        case 20: formatFlags = kAppleLosslessFormatFlag_20BitSourceData
        case 24: formatFlags = kAppleLosslessFormatFlag_24BitSourceData
        case 32: formatFlags = kAppleLosslessFormatFlag_32BitSourceData
        default: formatFlags = 0
        }
        // Box size 50, type, version/flags, then STREAMINFO marked as the last metadata block.
        var cookie = Data([0, 0, 0, 50]) + Data("dfLa".utf8) + Data([0, 0, 0, 0, 0x80, 0, 0, 34])
        cookie.append(contentsOf: streamInfo)
        return (cookie, formatFlags, maximumBlockSize)
    }

    /// FLAC channel layout (RFC 9639 §9.1.3) or `WAVEFORMATEXTENSIBLE_CHANNEL_MASK` as Apple labels it; nil
    /// over 8 channels.
    public static func flacChannelLayout(_ codecPrivate: Data, channels: UInt32)
        -> (tag: AudioChannelLayoutTag, bitmap: AudioChannelBitmap)? {
        let tags = [kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_MPEG_3_0_A,
                    kAudioChannelLayoutTag_WAVE_4_0_B, kAudioChannelLayoutTag_MPEG_5_0_A,
                    kAudioChannelLayoutTag_MPEG_5_1_A, kAudioChannelLayoutTag_WAVE_6_1, kAudioChannelLayoutTag_WAVE_7_1]
        guard (1...tags.count).contains(Int(channels)) else { return nil }
        // A mask that does not name exactly one speaker per channel leaves the default assignment.
        guard let mask = flacChannelMask(codecPrivate), mask >> 18 == 0, mask.nonzeroBitCount == Int(channels) else {
            return (tags[Int(channels) - 1], [])
        }
        switch mask {
        case 0x4, 0x3, 0x7, 0x33, 0x37, 0x3F, 0x70F, 0x63F: return (tags[Int(channels) - 1], [])
        case 0x603: return (kAudioChannelLayoutTag_ITU_2_2, [])
        case 0x607: return (kAudioChannelLayoutTag_MPEG_5_0_A, [])
        case 0x60F: return (kAudioChannelLayoutTag_MPEG_5_1_A, [])
        // Core Audio's channel bitmap uses the same bit for each speaker as the WAVE mask.
        default: return (kAudioChannelLayoutTag_UseChannelBitmap, AudioChannelBitmap(rawValue: mask))
        }
    }

    private static func flacChannelMask(_ codecPrivate: Data) -> UInt32? {
        let bytes = [UInt8](codecPrivate)
        var offset = 4
        while offset + 4 <= bytes.count {
            let type = bytes[offset] & 0x7F
            let isLast = bytes[offset] & 0x80 != 0
            let end = offset + 4 + bytes[(offset + 1)..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            guard end <= bytes.count else { return nil }
            if type == 4 { return channelMaskComment(bytes[(offset + 4)..<end]) }
            if isLast { return nil }
            offset = end
        }
        return nil
    }

    /// Reads the mask from a VORBIS_COMMENT block: little-endian lengths around `NAME=value` strings.
    private static func channelMaskComment(_ block: ArraySlice<UInt8>) -> UInt32? {
        var rest = block
        func length() -> Int? {
            guard rest.count >= 4 else { return nil }
            let value = rest.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
            rest = rest.dropFirst(4)
            return value
        }
        guard let vendor = length(), vendor <= rest.count else { return nil }
        rest = rest.dropFirst(vendor)
        guard let count = length() else { return nil }
        for _ in 0..<count {
            guard let size = length(), size <= rest.count else { return nil }
            let comment = String(decoding: rest.prefix(size), as: UTF8.self).uppercased()
            rest = rest.dropFirst(size)
            let prefix = "WAVEFORMATEXTENSIBLE_CHANNEL_MASK=0X"
            if comment.hasPrefix(prefix) { return UInt32(comment.dropFirst(prefix.count), radix: 16) }
        }
        return nil
    }

    /// STREAMINFO's block size where the minimum and maximum agree, so frame numbers count whole blocks.
    public static func flacFixedBlockSize(_ codecPrivate: Data) -> Int? {
        guard let maximum = flacConfiguration(codecPrivate)?.framesPerPacket, maximum > 0 else { return nil }
        let bytes = [UInt8](codecPrivate.prefix(10))
        return UInt32(bytes[8]) << 8 | UInt32(bytes[9]) == maximum ? Int(maximum) : nil
    }

    public static func alacConfiguration(_ cookie: Data) -> (frameLength: Int, sampleRate: Double)? {
        // ALACSpecificConfig is 24 bytes; older QuickTime cookies prefix 12-byte 'frma' and 'alac' boxes.
        let bytes = Array(cookie.prefix(48))
        var offset = 0
        for type in ["frma", "alac"] {
            if bytes.count >= offset + 12, bytes[(offset + 4)..<(offset + 8)].elementsEqual(type.utf8) {
                offset += 12
            }
        }
        guard bytes.count >= offset + 24, bytes[offset + 4] == 0 else { return nil }
        func readUInt32(at start: Int) -> UInt32 {
            bytes[start..<(start + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
        }
        let frameLength = readUInt32(at: offset)
        let sampleRate = readUInt32(at: offset + 20)
        guard frameLength > 0, sampleRate > 0 else { return nil }
        return (Int(frameLength), Double(sampleRate))
    }

    public static func isMP3(codecID: String?) -> Bool {
        codecID == "A_MPEG/L3" || codecID == "A_MP3"
    }

    public static func samplesPerFrame(codecID: String, sampleRate: Double?, aacConfig: AACAudioSpecificConfig?) -> Int? {
        let upper = codecID.uppercased()
        if upper.contains("AAC") {
            return aacConfig?.samplesPerFrame ?? 1024
        }
        if isMP3(codecID: upper) {
            switch sampleRate {
            case 8_000, 11_025, 12_000, 16_000, 22_050, 24_000: return 576
            case 32_000, 44_100, 48_000: return 1152
            default: return nil
            }
        }
        if upper == "A_AC3" || upper.hasPrefix("A_AC3/") { return 1536 }
        return nil
    }

    public static func inferredEAC3FramesPerPacket(sampleRate: Double, samples: [MediaSample]) -> UInt32? {
        guard sampleRate > 0, samples.count > 1 else { return nil }
        var deltas: [Double] = []
        deltas.reserveCapacity(min(samples.count - 1, 4096))
        for idx in 0..<(samples.count - 1) {
            let delta = samples[idx + 1].pts - samples[idx].pts
            if delta > 0 {
                deltas.append(delta)
            }
            if deltas.count >= 4096 { break }
        }
        guard !deltas.isEmpty else { return nil }
        deltas.sort()
        let medianDelta = deltas[deltas.count / 2]
        guard medianDelta > 0 else { return nil }

        let samplesPerDelta = (medianDelta * sampleRate).rounded()
        guard samplesPerDelta < 65_536 else { return nil }
        let estimated = Int(samplesPerDelta)
        let valid = [256, 512, 768, 1536]
        guard let snapped = valid.min(by: { abs($0 - estimated) < abs($1 - estimated) }) else { return nil }
        let tolerance = max(16, snapped / 8)
        guard abs(snapped - estimated) <= tolerance else { return nil }
        return UInt32(snapped)
    }

    public static func aacSamplesPerFrame(from magicCookie: Data?) -> UInt32 {
        guard let cookie = magicCookie, !cookie.isEmpty else { return 1024 }
        return UInt32(AACAudioSpecificConfigParser.parse(cookie)?.samplesPerFrame ?? 1024)
    }
}
