import Foundation
import AudioToolbox

public enum MKVAudioFormatPolicy {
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

    static func alacConfiguration(_ cookie: Data) -> (frameLength: Int, sampleRate: Double)? {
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

    static func isMP3(codecID: String?) -> Bool {
        codecID == "A_MPEG/L3" || codecID == "A_MP3"
    }

    static func samplesPerFrame(codecID: String, sampleRate: Double?, aacConfig: AACAudioSpecificConfig?) -> Int? {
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

    public static func inferredEAC3FramesPerPacket(sampleRate: Double, samples: [MKVSampleModel]) -> UInt32? {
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

        let estimated = Int((medianDelta * sampleRate).rounded())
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
