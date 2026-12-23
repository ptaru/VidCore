import Foundation

/// Byte-location timing plus native Opus edge trimming; Opus seek preroll is best effort (no ISO roll distance).
public enum MediaAudioTimingPolicy {
    public static func validateMetadata(codecDelay: Double?, seekPreRoll: Double?, codec: String? = nil) throws {
        for value in [codecDelay, seekPreRoll].compactMap({ $0 }) {
            guard value.isFinite, value >= 0,
                  MediaSample(pts: value, dts: nil, duration: nil, offset: 0, size: 1, keyframe: true).pts.isFinite else {
                throw MediaProviderError.invalidData("Invalid codec delay or seek preroll")
            }
        }
        guard (seekPreRoll ?? 0) == 0 || codec == "A_OPUS" else {
            throw MediaProviderError.unsupported("SeekPreRoll requires decoder preroll; byte-location delivery cannot represent it")
        }
    }

    /// Seconds to subtract from Matroska audio timestamps: `CodecDelay` puts block clock ahead of source and Core Media
    /// compensates fixed priming for some codecs, given back here (none without `CodecDelay`; HE-AAC/Opus excluded).
    public static func presentationDelay(codecDelay: Double?, codec: String, sampleRate: Double?,
                                         extradata: Data?) -> Double {
        guard let delay = codecDelay, delay > 0 else { return codecDelay ?? 0 }
        guard let rate = sampleRate, rate.isFinite, rate > 0 else { return delay }
        let upper = codec.uppercased()
        let priming: Double
        if upper.hasPrefix("A_AAC") {
            // SBR may be signalled only implicitly, which a core rate of 24 kHz or less allows.
            let sbr = upper.contains("SBR") || extradata.flatMap(AACAudioSpecificConfigParser.parse)?.hasSBR == true
            guard !sbr, rate > 24_000 else { return delay }
            priming = 2112
        } else if upper.hasPrefix("A_AC3") || upper.hasPrefix("A_EAC3") {
            priming = 256
        } else if MediaAudioFormatPolicy.isMP3(codecID: upper) {
            priming = 529
        } else {
            return delay
        }
        return delay - priming / rate
    }

    public static func addingInitialTrim(_ nanoseconds: Int64, to input: [MediaSample]) throws -> [MediaSample] {
        var samples = input
        var remaining = nanoseconds
        for i in samples.indices where remaining > 0 {
            guard let duration = samples[i].duration, duration.isFinite, duration > 0,
                  let length = Int64(exactly: (duration * 1_000_000_000).rounded()),
                  samples[i].trimStartNanoseconds >= 0, samples[i].trimEndNanoseconds >= 0,
                  samples[i].trimEndNanoseconds <= length,
                  samples[i].trimStartNanoseconds <= length - samples[i].trimEndNanoseconds else {
                throw MediaProviderError.invalidData("Invalid codec-delay trim evidence")
            }
            let available = length - samples[i].trimStartNanoseconds - samples[i].trimEndNanoseconds
            let trim = min(remaining, available)
            samples[i].trimStartNanoseconds += trim
            remaining -= trim
        }
        guard remaining == 0 else { throw MediaProviderError.unsupported("Codec delay exceeds available decoded audio") }
        return samples
    }

    public static func packetDuration(codec: String, size: Int, frameDuration: Int64?, rate: Double?, count: Int?,
                               channels: UInt32?, bitDepth: UInt32?) throws -> Double? {
        if let rate, !rate.isFinite || rate <= 0 {
            throw MediaProviderError.invalidData("Invalid audio sample rate")
        }
        let upper = codec.uppercased()
        if upper.contains("PCM") {
            guard let rate, let channels, channels > 0, let bitDepth,
                  bitDepth > 0, bitDepth % 8 == 0 else {
                throw MediaProviderError.unsupported("PCM packet timing requires sample rate, channels and byte-aligned bit depth")
            }
            let bytesPerFrame = UInt64(channels) * UInt64(bitDepth / 8)
            guard size > 0, UInt64(size) % bytesPerFrame == 0 else {
                throw MediaProviderError.invalidData("PCM packet does not contain whole sample frames")
            }
            return Double(UInt64(size) / bytesPerFrame) / rate
        }
        if let frameDuration, frameDuration > 0 { return Double(frameDuration) / 1_000_000_000 }
        // Opus and MP3 packet timing comes from packet headers.
        if !upper.contains("OPUS"), !MediaAudioFormatPolicy.isMP3(codecID: upper),
           let rate, let count, count > 0 { return Double(count) / rate }
        return nil
    }
}
