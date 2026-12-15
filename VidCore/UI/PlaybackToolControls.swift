import SwiftUI
import VidCoreEngine

/// Buttons in the playback bar's trailing tools group, in display order.
enum PlaybackTool: CaseIterable, Hashable {
    case video, audio, subtitles, disc, airPlay, pictureInPicture

    /// Fold order when the row is short: least used first, the disc's controls last.
    static var foldOrder: [PlaybackTool] {
        [.pictureInPicture, .airPlay, .video, .subtitles, .audio, .disc]
    }

    var accessibilityLabel: String {
        switch self {
        case .video: "Video"
        case .audio: "Audio Tracks"
        case .subtitles: "Subtitles"
        case .disc: "Disc"
        case .airPlay: "AirPlay"
        case .pictureInPicture: "Picture in Picture"
        }
    }

    func symbol(hasSelectedSubtitle: Bool = false) -> String {
        switch self {
        case .video: "film"
        case .audio: "waveform"
        case .subtitles: hasSelectedSubtitle ? "captions.bubble.fill" : "captions.bubble"
        case .disc: "opticaldisc"
        case .airPlay: "airplay.video"
        case .pictureInPicture: "pip.enter"
        }
    }
}

extension PlayerViewModel {
    private var showsSubtitleControl: Bool {
        switch playbackState {
        case .ready, .playing, .paused, .seeking, .scrubbing, .finished:
            return true
        case .idle, .loading, .error:
            return false
        }
    }

    var hasSelectedSubtitle: Bool {
        selectedSubtitleTrackIndex >= 0 || player.selectedSecondarySubtitleTrackIndex >= 0
    }

    /// The tools available for the current media, in the order they appear in the bar.
    var playbackTools: [PlaybackTool] {
        PlaybackTool.allCases.filter { tool in
            switch tool {
            case .video:
                return videoInfo != nil
            case .audio:
                return player.decoder != nil
            case .subtitles:
                return showsSubtitleControl
            case .disc:
                return discMenuActive || supportsDiscMenu || !discTitles.isEmpty
            case .airPlay, .pictureInPicture:
                return true
            }
        }
    }
}

struct PlaybackToolGlyph: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: PlayerControlsMetrics.toolGlyphSize, weight: .medium))
            .frame(width: PlayerControlsMetrics.toolButtonSize, height: PlayerControlsMetrics.toolButtonSize)
            .contentShape(Rectangle())
    }
}
