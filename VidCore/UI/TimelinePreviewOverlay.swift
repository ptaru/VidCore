import SwiftUI
import VidCoreEngine

/// Timeline hover preview shared by the Mac and iPad players: the slider publishes a
/// `TimelineAnchor`, and the card is drawn over a container outside the controls' glass.

// Resolve the slider bounds outside the interactive glass, which clips its
// descendants while pressed and draws its rim over them while hovering.
struct TimelineAnchor: PreferenceKey {
    let bounds: Anchor<CGRect>
    /// Pointer position in the slider's coordinates.
    let hoverX: CGFloat?
    let scrubTime: Double?
    /// The chapter the hover preview is snapped to, shown exactly rather than at its preceding keyframe.
    let chapterTime: Double?
    let previewID: Int
    /// Distance from each end of the slider to the ends of its travel (the Mac knob's radius).
    var trackInset: CGFloat = 10

    static let defaultValue: TimelineAnchor? = nil

    static func reduce(value: inout TimelineAnchor?, nextValue: () -> TimelineAnchor?) {
        value = nextValue() ?? value
    }

    static func formatTime(_ seconds: Double, duration: Double) -> String {
        guard seconds.isFinite, duration.isFinite else { return "--:--" }
        let totalSeconds = Int(max(0, seconds))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60

        if duration >= 3600 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else if duration >= 600 {
            return String(format: "%02d:%02d", minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }
}

extension View {
    func timelinePreviewOverlay(viewModel: PlayerViewModel, hidden: Bool) -> some View {
        overlayPreferenceValue(TimelineAnchor.self) { slider in
            if let slider, !hidden {
                GeometryReader { geometry in
                    let rect = geometry[slider.bounds]
                    TimelinePreviewOverlay(
                        viewModel: viewModel, slider: slider, sliderRect: rect, width: geometry.size.width
                    )
                    .frame(width: geometry.size.width, height: rect.height, alignment: .bottom)
                    .offset(y: rect.minY - rect.height / 2 - 18)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct TimelinePreviewOverlay: View {
    let viewModel: PlayerViewModel
    let slider: TimelineAnchor
    let sliderRect: CGRect
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let range = viewModel.player.playbackRange
        let span = range.upperBound - range.lowerBound
        let inset = slider.trackInset
        let travel = max(1, sliderRect.width - inset * 2)
        // During AirPlay tracking the receiver stays at its old time until release.
        // Follow the slider value even when the pointer leaves the track.
        let hoverX = slider.hoverX ?? inset
        let fraction = min(1, max(0, slider.scrubTime.map { ($0 - range.lowerBound) / span }
            ?? ((hoverX - inset) / travel)))
        let x = sliderRect.minX + (slider.scrubTime == nil ? hoverX : inset + fraction * travel)
        let visible = slider.scrubTime != nil || slider.hoverX != nil
        let time = slider.chapterTime ?? range.lowerBound + fraction * span
        // Keep the bottom edge fixed as the outgoing card leaves the layout.
        Color.clear.overlay(alignment: .bottom) {
            if visible {
                TimelinePreview(
                    viewModel: viewModel, time: time, accurate: slider.chapterTime != nil,
                    label: TimelineAnchor.formatTime(time - range.lowerBound, duration: span), x: x
                )
                .id(viewModel.player.decoder.map(ObjectIdentifier.init))
                .id(slider.previewID)
                .fixedSize()
                .transition(TimelinePreviewTransition(x: x, playerWidth: width, reduceMotion: reduceMotion))
            }
        }
        .animation(visible ? nil : .easeIn(duration: 0.16), value: visible)
    }
}

/// Apply the horizontal offset after scaling to keep the card’s bottom centre stationary.
private struct TimelinePreviewTransition: Transition {
    let x: CGFloat
    let playerWidth: CGFloat
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let leaving = phase == .didDisappear
        return content
            .scaleEffect(leaving && !reduceMotion ? 0.01 : 1, anchor: .bottom)
            .opacity(leaving ? 0 : 1)
            .visualEffect { content, geometry in
                let inset = geometry.size.width / 2 + 4
                let limit = max(0, playerWidth / 2 - inset)
                return content.offset(x: min(limit, max(-limit, x - playerWidth / 2)))
            }
    }
}
