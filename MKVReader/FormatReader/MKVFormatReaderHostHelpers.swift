import Foundation
import MediaCore
import AudioToolbox
import AVFoundation
import MKV

/// Sendable: the host calls these blocks exactly once, from any thread (the SDK does not mark them `@Sendable`).
struct HostCompletion<Value>: @unchecked Sendable {
    private let handler: (Value, (any Error)?) -> Void

    init(_ handler: @escaping (Value, (any Error)?) -> Void) {
        self.handler = handler
    }

    func callAsFunction(_ value: Value, _ error: (any Error)?) {
        handler(value, error)
    }

    /// Delivers on the main actor, as the format reader's host callbacks always have.
    func onMain(_ value: Value, _ error: (any Error)?) async {
        let result = HostResult(value: value)
        await MainActor.run { handler(result.value, error) }
    }

    /// Sendable: produced for the host and not touched again after delivery.
    private struct HostResult: @unchecked Sendable {
        let value: Value
    }
}

enum MKVFormatReaderHostHelpers {
    static func metadataItem(identifier: AVMetadataIdentifier, stringValue: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = stringValue as NSString
        return item
    }

    static func isSupportedVideoCodecForHost(_ track: MKVTrackModel) -> Bool {
        guard track.type == .video else { return true }
        if let fourcc = track.fourcc?.lowercased(),
           fourcc.starts(with: "vp09") || ["vp08", "av01", "mp2v", "mp1v"].contains(fourcc) {
            return true
        }
        let codec = track.codec.uppercased()
        return codec.contains("AVC") ||
            codec.contains("HEVC") ||
            codec == "V_VP8" ||
            codec.contains("VP9") ||
            codec.contains("MPEG2") ||
            codec.contains("MPEG-2") ||
            codec.contains("V_MPEG2") ||
            codec.contains("MPEG1") ||
            codec.contains("MPEG-1") ||
            codec.contains("V_MPEG1")
    }

    static func inferredAudioFourCC(from codecName: String) -> String? {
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

    static func resolvedAudioFormatID(for track: MKVTrackModel) -> AudioFormatID? {
        guard track.type == .audio else { return nil }
        let fourcc = track.fourcc ?? inferredAudioFourCC(from: track.codec)
        guard let fourcc else { return nil }
        if fourcc == "mp4a" {
            return kAudioFormatMPEG4AAC
        }
        guard let code = fourcc.fourCharCode else { return nil }
        return AudioFormatID(code)
    }

    static func exposedTracks(
        from snapshot: MKVIndexSnapshot,
        supportedAudioFormatIDs: Set<AudioFormatID>?
    ) -> [MKVTrackModel] {
        let filtered = snapshot.tracks.filter { track in
            guard track.type == .video || track.type == .audio else {
                return false
            }
            if track.type == .video, !isSupportedVideoCodecForHost(track) {
                return false
            }
            if track.type == .video {
                return true
            }
            guard let formatID = resolvedAudioFormatID(for: track) else {
                return false
            }
            if let supportedAudioFormatIDs {
                return supportedAudioFormatIDs.contains(formatID)
            }
            return true
        }
        return normalizedAudioSelection(in: filtered)
    }

    private static func normalizedAudioSelection(in tracks: [MKVTrackModel]) -> [MKVTrackModel] {
        var normalized = tracks
        let audioIndices = normalized.indices.filter { normalized[$0].type == .audio && normalized[$0].isEnabledTrack }
        guard !audioIndices.isEmpty else { return normalized }

        let defaultCandidates = audioIndices.filter { normalized[$0].isDefaultTrack }
        let selectedAudioIndex = defaultCandidates.first ?? audioIndices.first!

        for idx in audioIndices {
            normalized[idx].isDefaultTrack = (idx == selectedAudioIndex)
        }
        return normalized
    }
}
