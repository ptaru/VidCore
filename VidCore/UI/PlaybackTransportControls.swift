import SwiftUI

/// Back 5 s, play/pause and forward 5 s, shared by the Mac and iOS transport bars.
struct PlaybackTransportControls: View {
    let isPlaying: Bool
    let isFinished: Bool
    let isDisabled: Bool
    let style: PlaybackTransportStyle
    let onSeekBackward: () -> Void
    let onTogglePlayPause: () -> Void
    let onSeekForward: () -> Void

    var body: some View {
        HStack(spacing: style.spacing) {
            control("Back 5 seconds", "backward.fill",
                    size: style.sideGlyphSize, frame: style.sideFrame, action: onSeekBackward)
            control(isPlaying ? "Pause" : "Play", playIcon,
                    size: style.playGlyphSize, frame: style.playFrame, action: onTogglePlayPause)
            control("Forward 5 seconds", "forward.fill",
                    size: style.sideGlyphSize, frame: style.sideFrame, action: onSeekForward)
        }
        .buttonStyle(.playerControl)
        .disabled(isDisabled)
    }

    private var playIcon: String {
        if isFinished {
            return "arrow.counterclockwise"
        }
        return isPlaying ? "pause.fill" : "play.fill"
    }

    private func control(_ name: String, _ icon: String, size: CGFloat, frame: CGFloat,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .frame(width: frame, height: frame)
                .frame(minWidth: style.minimumHitSize, minHeight: style.minimumHitSize)
                .contentShape(Rectangle())
                .contentTransition(.identity)
                .transaction { $0.animation = nil }
        }
        .accessibilityLabel(name)
    }
}
