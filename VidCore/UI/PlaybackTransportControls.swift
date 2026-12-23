import SwiftUI
import VidCoreEngine

struct PlaybackTransportControls: View {
    let isPlaying: Bool
    let isFinished: Bool
    let isDisabled: Bool
    let style: PlaybackTransportStyle
    let onTogglePlayPause: () -> Void
    /// Called with the signed skip length chosen in Settings.
    let onSkip: (Double) -> Void
    /// Goes back an item, or restarts this one.
    let onPreviousItem: () -> Void
    let onNextItem: () -> Void
    /// Nil when there is no such item; Next is then disabled, and Previous only restarts.
    var previousItemTitle: String? = nil
    var nextItemTitle: String? = nil
    var canSeek = true
    @NavigationButtons(for: .video) private var navigationButtons
    @SkipSeconds(.back, for: .video) private var skipBack
    @SkipSeconds(.forward, for: .video) private var skipForward

    var body: some View {
        HStack(spacing: style.spacing) {
            if navigationButtons != .hidden {
                control("Previous item", "backward.fill",
                        size: style.sideGlyphSize, frame: style.sideFrame, action: onPreviousItem)
                    .help(previousItemTitle.map { "Previous: \($0)" } ?? "Previous item")
                    .disabled(!canSeek && previousItemTitle == nil)
            }
            if navigationButtons != .replaceSkip {
                control("Back \(SkipInterval.label(skipBack))", "gobackward.\(skipBack)",
                        size: style.sideGlyphSize, frame: style.sideFrame, action: { onSkip(-Double(skipBack)) })
                    .disabled(!canSeek)
            }
            control(isPlaying ? "Pause" : "Play", playIcon,
                    size: style.playGlyphSize, frame: style.playFrame, action: onTogglePlayPause)
            if navigationButtons != .replaceSkip {
                control("Forward \(SkipInterval.label(skipForward))", "goforward.\(skipForward)",
                        size: style.sideGlyphSize, frame: style.sideFrame, action: { onSkip(Double(skipForward)) })
                    .disabled(!canSeek)
            }
            if navigationButtons != .hidden {
                control("Next item", "forward.fill",
                        size: style.sideGlyphSize, frame: style.sideFrame, action: onNextItem)
                    .help(nextItemTitle.map { "Next: \($0)" } ?? "Next item")
                    .disabled(nextItemTitle == nil)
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

/// Shared by the audio transports: a long line stays still and fades at the trailing edge; VoiceOver reads
/// the full string.
struct NowPlayingLabel: View {
    let text: String
    var alignment: Alignment = .leading
    @Environment(\.layoutDirection) private var direction
    @State private var textWidth: CGFloat = 0
    private static let fade: CGFloat = 28

    private var label: some View { Text(verbatim: text).lineLimit(1).fixedSize() }

    var body: some View {
        // Measure the unabridged line before fitting the overlay to the available space.
        label.hidden()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
            .frame(minWidth: 0, maxWidth: .infinity)
            .overlay {
                GeometryReader { proxy in
                    let width = proxy.size.width
                    let fits = textWidth <= width
                    // One label whose fade and alignment change avoids cross-fading two copies at different positions.
                    label.frame(width: width, alignment: fits ? alignment : .leading)
                        .mask { fadeMask(width: width, fading: !fits) }
                }
            }
            .clipped()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: text))
    }

    private func fadeMask(width: CGFloat, fading: Bool) -> some View {
        let start = fading ? max(0, 1 - Self.fade / max(1, width)) : 1
        let rightToLeft = direction == .rightToLeft
        return LinearGradient(stops: [
            .init(color: .white, location: 0),
            .init(color: .white, location: start),
            .init(color: .clear, location: 1)
        ], startPoint: rightToLeft ? .trailing : .leading, endPoint: rightToLeft ? .leading : .trailing)
    }
}

extension View {
    /// Starts separator below the row start, not its text; only when another row follows (a last row's
    /// full-width section edge requires no guide).
    @ViewBuilder
    func fullWidthRowSeparator(_ apply: Bool = true) -> some View {
        if apply {
            alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        } else {
            self
        }
    }
}

/// Like `Label` but without its separator guide, so a section's bottom edge stays full width when it is last.
struct IconRowLabel: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: systemImage)
                .frame(width: 28, alignment: .leading)
                .padding(.trailing, 12)
                .accessibilityHidden(true)
            Text(title)
        }
    }
}
