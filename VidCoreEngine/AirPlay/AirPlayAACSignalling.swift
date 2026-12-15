// How a copied AAC stream signals SBR: HLS requires explicit SBR for HE-AAC in fMP4 (item 2.24), so implicit-SBR streams are re-encoded.

import Foundation

enum AirPlayAACSignalling {
    /// FFmpeg's profile for HE-AAC (object type 5 minus one) and HE-AAC v2 (29 minus one).
    static let heAACProfile = 4
    static let heAACv2Profile = 28

    /// True when AAC uses SBR its AudioSpecificConfig doesn't declare (type not SBR 5/PS 29, no sync extension)
    /// yet probing decodes HE-AAC or twice the configured rate; with no config (ADTS) probed SBR is implicit.
    /// `probedProfile` is FFmpeg's profile (-1 if unprobed); `probedSampleRate` is the decoded output rate.
    static func signalsSBRImplicitly(audioSpecificConfig: Data?, probedProfile: Int, probedSampleRate: Int) -> Bool {
        let decodedSBR = probedProfile == heAACProfile || probedProfile == heAACv2Profile
        guard let config = audioSpecificConfig, let parsed = parse(config) else { return decodedSBR }
        if parsed.explicitSBR { return false }
        return decodedSBR || (parsed.sampleRate > 0 && probedSampleRate == parsed.sampleRate * 2)
    }

    /// For a demuxed AAC track: nil when the demuxer did not probe it.
    static func signalsSBRImplicitly(_ track: FFmpegAudioTrackInfo) -> Bool? {
        guard track.probedAACProfile >= 0 else { return nil }
        return signalsSBRImplicitly(
            audioSpecificConfig: track.audioSpecificConfig,
            probedProfile: Int(track.probedAACProfile), probedSampleRate: Int(track.sampleRate))
    }

    /// Probes with libavformat (decodes first frames) for demuxers that don't (native Matroska); false if unreadable.
    static func probeSignalsSBRImplicitly(url: URL, streamIndex: Int) -> Bool {
        guard let demuxer = try? FFmpegDemuxer(url: url, videoStreamIndex: -1, playlistID: nil) else { return false }
        defer { demuxer.close() }
        return demuxer.getAudioTracks()?.first { $0.streamIndex == streamIndex }
            .flatMap { signalsSBRImplicitly($0) } ?? false
    }

    private static let sampleRates = [
        96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350,
    ]

    /// Core sample rate and whether SBR is explicit: hierarchical (type 5/29) or sync extension (0x2B7).
    static func parse(_ config: Data) -> (sampleRate: Int, explicitSBR: Bool)? {
        var reader = BitReader(bytes: [UInt8](config))
        func objectType() -> Int? {
            guard let type = reader.read(5) else { return nil }
            guard type == 31 else { return type }
            return reader.read(6).map { 32 + $0 }
        }
        func sampleRate() -> Int? {
            guard let index = reader.read(4) else { return nil }
            if index == 15 { return reader.read(24) }
            return index < sampleRates.count ? sampleRates[index] : 0
        }
        guard let type = objectType(), let rate = sampleRate(), reader.read(4) != nil else { return nil }
        if type == 5 || type == 29 { return (rate, true) }
        // Backward-compatible extension after GASpecificConfig: frame length, core-coder and extension flags.
        guard [1, 2, 3, 4, 6, 7].contains(type),
              reader.read(1) != nil, let dependsOnCore = reader.read(1)
        else { return (rate, false) }
        if dependsOnCore == 1 { guard reader.read(14) != nil else { return (rate, false) } }
        guard reader.read(1) != nil else { return (rate, false) }
        if reader.remaining >= 16, reader.read(11) == 0x2B7,
           let extensionType = objectType(), extensionType == 5,
           let sbrPresent = reader.read(1) {
            return (rate, sbrPresent == 1)
        }
        return (rate, false)
    }

    private struct BitReader {
        let bytes: [UInt8]
        var position = 0
        var remaining: Int { bytes.count * 8 - position }

        mutating func read(_ count: Int) -> Int? {
            guard count <= remaining else { return nil }
            var value = 0
            for _ in 0..<count {
                let bit = (bytes[position >> 3] >> (7 - UInt8(position & 7))) & 1
                value = (value << 1) | Int(bit)
                position += 1
            }
            return value
        }
    }
}
