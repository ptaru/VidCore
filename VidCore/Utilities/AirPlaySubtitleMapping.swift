import AVFoundation
import Foundation
import VidCoreEngine

/// Subtitle-rendition mapping shared by Mac and iOS AirPlay controllers: one rendition
/// per text track plus a forced fallback in the audio's language when subtitles are off.
enum AirPlaySubtitleMapping {
    /// Forced track shown with subtitles off.
    static func forcedFallback(in info: AirPlayHLSStreamInfo) -> AirPlayHLSSubtitleRendition? {
        info.subtitleRenditions.first {
            $0.isForced && $0.language != nil && $0.language == info.audioRenditions.first?.language
        }
    }

    static func subtitleIndex(
        forPlaylistName name: String?, tracks: [SubtitleTrackInfo],
        currentIndex: Int, info: AirPlayHLSStreamInfo
    ) -> Int {
        let rendition = name.flatMap { name in info.subtitleRenditions.first { $0.name == name } }
        var index = rendition.flatMap { rendition in
            tracks.firstIndex { $0.id == rendition.trackID }
        } ?? -1
        if let rendition, rendition.isForced, rendition.id == forcedFallback(in: info)?.id,
           currentIndex == -1 {
            index = -1
        }
        return index
    }

    /// Off (-1) shows the forced fallback.
    static func rendition(
        forPlayerIndex index: Int, tracks: [SubtitleTrackInfo], info: AirPlayHLSStreamInfo
    ) -> AirPlayHLSSubtitleRendition? {
        if tracks.indices.contains(index) {
            return info.subtitleRenditions.first { $0.trackID == tracks[index].id }
        }
        return forcedFallback(in: info)
    }

    static func option(
        for rendition: AirPlayHLSSubtitleRendition?, in group: AVMediaSelectionGroup
    ) async -> AVMediaSelectionOption? {
        guard let rendition else { return nil }
        for candidate in group.options where await candidate.loadPlaylistName() == rendition.name {
            return candidate
        }
        return nil
    }
}

extension AVMediaSelectionOption {
    func loadPlaylistName() async -> String? {
        guard let item = commonMetadata.first(where: { $0.identifier?.rawValue == "m3u8/NAME" }) else { return nil }
        return try? await item.load(.stringValue)
    }
}
