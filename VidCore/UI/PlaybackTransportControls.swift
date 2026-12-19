import SwiftUI

/// Back 5 s, play/pause and forward 5 s, shared by the Mac and iOS transport bars, flanked by
/// or replaced with previous and next item when a playlist has them.
struct PlaybackTransportControls: View {
    let isPlaying: Bool
    let isFinished: Bool
    let isDisabled: Bool
    let style: PlaybackTransportStyle
    let onSeekBackward: () -> Void
    let onTogglePlayPause: () -> Void
    let onSeekForward: () -> Void
    var onPreviousItem: (() -> Void)? = nil
    var onNextItem: (() -> Void)? = nil
    var previousItemTitle: String? = nil
    var nextItemTitle: String? = nil
    var replacesSkipButtons: Bool = false
    var canSeek = true

    private var showsItemNavigation: Bool { onPreviousItem != nil || onNextItem != nil }

    var body: some View {
        HStack(spacing: style.spacing) {
            if replacesSkipButtons && showsItemNavigation {
                control("Previous item", "backward.end.fill",
                        size: style.sideGlyphSize, frame: style.sideFrame, action: onPreviousItem ?? {})
                    .help(previousItemTitle.map { "Previous: \($0)" } ?? "Previous item")
                    .disabled(onPreviousItem == nil)
                control(isPlaying ? "Pause" : "Play", playIcon,
                        size: style.playGlyphSize, frame: style.playFrame, action: onTogglePlayPause)
                control("Next item", "forward.end.fill",
                        size: style.sideGlyphSize, frame: style.sideFrame, action: onNextItem ?? {})
                    .help(nextItemTitle.map { "Next: \($0)" } ?? "Next item")
                    .disabled(onNextItem == nil)
            } else {
                if let onPreviousItem {
                    control("Previous item", "backward.end.fill",
                            size: style.sideGlyphSize, frame: style.sideFrame, action: onPreviousItem)
                        .help(previousItemTitle.map { "Previous: \($0)" } ?? "Previous item")
                }
                control("Back 5 seconds", "backward.fill",
                        size: style.sideGlyphSize, frame: style.sideFrame, action: onSeekBackward)
                    .disabled(!canSeek)
                control(isPlaying ? "Pause" : "Play", playIcon,
                        size: style.playGlyphSize, frame: style.playFrame, action: onTogglePlayPause)
                control("Forward 5 seconds", "forward.fill",
                        size: style.sideGlyphSize, frame: style.sideFrame, action: onSeekForward)
                    .disabled(!canSeek)
                if let onNextItem {
                    control("Next item", "forward.end.fill",
                            size: style.sideGlyphSize, frame: style.sideFrame, action: onNextItem)
                        .help(nextItemTitle.map { "Next: \($0)" } ?? "Next item")
                }
            }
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
