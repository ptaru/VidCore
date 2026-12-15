import Foundation

/// Byte-location timing plus native Opus edge trimming. Opus seek preroll is
/// accepted as best effort: MESampleCursor cannot publish ISO roll distance.
enum MKVAudioTimingPolicy {
    static func validateMetadata(codecDelay: Double?, seekPreRoll: Double?, codec: String? = nil) throws {
        for value in [codecDelay, seekPreRoll].compactMap({ $0 }) {
            guard value.isFinite, value >= 0,
                  MKVSampleModel(pts: value, dts: nil, duration: nil, offset: 0, size: 1, keyframe: true).pts.isFinite else {
                throw MKVProviderError.invalidData("Invalid codec delay or seek preroll")
            }
        }
        guard (seekPreRoll ?? 0) == 0 || codec == "A_OPUS" else {
            throw MKVProviderError.unsupported("SeekPreRoll requires decoder preroll; byte-location delivery cannot represent it")
        }
    }

    static func validateDiscardPadding(_ padding: Int64?, codec: String? = nil) throws {
        guard (padding ?? 0) == 0 || codec == "A_OPUS" else {
            throw MKVProviderError.unsupported("Signed DiscardPadding requires decoded trimming; packet duration is not a trim")
        }
    }

    static func addingInitialTrim(_ nanoseconds: Int64, to input: [MKVSampleModel]) throws -> [MKVSampleModel] {
        var samples = input
        var remaining = nanoseconds
        for i in samples.indices where remaining > 0 {
            guard let duration = samples[i].duration, duration.isFinite, duration > 0,
                  let length = Int64(exactly: (duration * 1_000_000_000).rounded()),
                  samples[i].trimStartNanoseconds >= 0, samples[i].trimEndNanoseconds >= 0,
                  samples[i].trimEndNanoseconds <= length,
                  samples[i].trimStartNanoseconds <= length - samples[i].trimEndNanoseconds else {
                throw MKVProviderError.invalidData("Invalid codec-delay trim evidence")
            }
            let available = length - samples[i].trimStartNanoseconds - samples[i].trimEndNanoseconds
            let trim = min(remaining, available)
            samples[i].trimStartNanoseconds += trim
            remaining -= trim
        }
        guard remaining == 0 else { throw MKVProviderError.unsupported("Codec delay exceeds available decoded audio") }
        return samples
    }

    static func packetDuration(codec: String, size: Int, frameDuration: Int64?, rate: Double?, count: Int?,
                               channels: UInt32?, bitDepth: UInt32?) throws -> Double? {
        if let rate, !rate.isFinite || rate <= 0 {
            throw MKVProviderError.invalidData("Invalid audio sample rate")
        }
        let upper = codec.uppercased()
        if upper.contains("PCM") {
            guard let rate, let channels, channels > 0, let bitDepth,
                  bitDepth > 0, bitDepth % 8 == 0 else {
                throw MKVProviderError.unsupported("PCM packet timing requires sample rate, channels and byte-aligned bit depth")
            }
            let bytesPerFrame = UInt64(channels) * UInt64(bitDepth / 8)
            guard size > 0, UInt64(size) % bytesPerFrame == 0 else {
                throw MKVProviderError.invalidData("PCM packet does not contain whole sample frames")
            }
            return Double(UInt64(size) / bytesPerFrame) / rate
        }
        if let frameDuration, frameDuration > 0 { return Double(frameDuration) / 1_000_000_000 }
        // Opus and MP3 packet timing comes from packet headers.
        if !upper.contains("OPUS"), !MKVAudioFormatPolicy.isMP3(codecID: upper),
           let rate, let count, count > 0 { return Double(count) / rate }
        return nil
    }
}
