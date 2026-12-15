import SwiftUI
import VidCoreEngine

struct PlayerControlsView: View {
    @Bindable var viewModel: PlayerViewModel
    @Binding var isTrackMenuPresented: Bool
    @Binding var isSubtitleAppearanceOpen: Bool
    /// Widths that decide how many tools fold into More.
    @State private var rowWidth: CGFloat = 0
    @State private var leadingWidth: CGFloat = 0
    @State private var centreWidth: CGFloat = 0

    var body: some View {
        let isPlaybackDisabled = viewModel.playbackState == .loading || viewModel.playbackState == .idle
        let chromeOpacity = isSubtitleAppearanceOpen ? 0.0 : 1.0

        VStack(spacing: PlayerControlsMetrics.rowSpacing) {
            // The transport stays centred unless the side groups need the room; it never overlaps them.
            CentredControlsLayout {
                VolumeControlView(viewModel: viewModel)
                    .opacity(chromeOpacity)
                    .allowsHitTesting(!isSubtitleAppearanceOpen)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { leadingWidth = $0 }
                HStack(spacing: 0) {
                    PlaybackTransportControls(
                        isPlaying: viewModel.isPlaying,
                        isFinished: viewModel.playbackState == .finished,
                        isDisabled: isPlaybackDisabled,
                        style: .bar,
                        onSeekBackward: { viewModel.skip(by: -5) },
                        onTogglePlayPause: { viewModel.togglePlayPause() },
                        onSeekForward: { viewModel.skip(by: 5) }
                    )
                    .opacity(chromeOpacity)
                    .allowsHitTesting(!isSubtitleAppearanceOpen)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { centreWidth = $0 }
                }
                HStack(spacing: 0) {
                    if !isPlaybackDisabled {
                        TrackSelectorView(
                            viewModel: viewModel,
                            isMenuPresented: $isTrackMenuPresented,
                            isSubtitleAppearanceOpen: $isSubtitleAppearanceOpen,
                            // The transport stays clear of both sides; the rest is the buttons' room.
                            availableWidth: rowWidth > 0
                                ? rowWidth - leadingWidth - centreWidth - 2 * PlayerControlsMetrics.rowGap : nil
                        ) {
                            airPlayButton
                        } pictureInPicture: {
                            pictureInPictureButton
                        }
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }

            PlayerTimelineRow(viewModel: viewModel, isPlaybackDisabled: isPlaybackDisabled)
                .opacity(chromeOpacity)
                .allowsHitTesting(!isSubtitleAppearanceOpen)
                .frame(height: PlayerControlsMetrics.timelineRowHeight)
        }
        .padding(.horizontal, PlayerControlsMetrics.horizontalPadding)
        .padding(.top, PlayerControlsMetrics.topPadding)
        .padding(.bottom, PlayerControlsMetrics.bottomPadding)
    }

    private var airPlayButton: some View {
        RoutePickerButton(controller: viewModel.airPlay)
            .frame(width: PlayerControlsMetrics.toolButtonSize, height: PlayerControlsMetrics.toolButtonSize)
            .overlay {
                PlaybackToolGlyph(symbol: PlaybackTool.airPlay.symbol())
                    .foregroundStyle(viewModel.airPlay.isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.foreground))
                    .opacity(viewModel.airPlay.isRoutePickerPressed ? PlayerControlButtonStyle.pressedOpacity : 1)
                    .allowsHitTesting(false)
            }
            .help("AirPlay")
    }

    private var pictureInPictureButton: some View {
        let pip = viewModel.pictureInPicture
        let title = pip.isActive ? "Exit Picture in Picture" : "Enter Picture in Picture"
        return Button(action: pip.toggle) {
            PlaybackToolGlyph(symbol: pip.isActive ? "pip.exit" : PlaybackTool.pictureInPicture.symbol())
        }
        .buttonStyle(.playerControl)
        .disabled(!pip.canToggle)
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct PlayerTimelineRow: View {
    @Bindable var viewModel: PlayerViewModel
    let isPlaybackDisabled: Bool
    @AppStorage(Preferences.Key.showTimelinePreviews) private var showTimelinePreviews = true
    @State private var seekPosition: Double = 0.0
    @State private var pointer = TimelinePointer()
    @State private var isTracking = false
    @State private var previewID = 0
    @State private var hoverX: CGFloat?
    /// The chapter a marker click is seeking to; holds the slider there until the seek lands.
    @State private var markerSeekTarget: Double?
    @State private var sliderSize: CGSize = .zero
    /// The chapter the hover preview is snapped to, and when the last snap change finishes animating.
    @State private var snappedChapter: Double?
    @State private var snapAnimationEnd: Date = .distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let markerHitHeight: CGFloat = 14
    private static let markerHitRadius: CGFloat = 10
    private static let markerOffset: CGFloat = 13
    private static let snapAnimationDuration: TimeInterval = 0.2
    /// The native slider is 16 pt tall with its track centred, so this gives ±14 pt around the track.
    private static let hoverBandPadding: CGFloat = 6

    private var timelinePosition: Double {
        viewModel.trackpadPosition ?? (viewModel.isScrubbing ? seekPosition : markerSeekTarget ?? viewModel.displayedTime)
    }

    /// The trimmed span, or the whole file. Times shown are relative to its start.
    private var range: ClosedRange<Double> { viewModel.player.playbackRange }
    private var span: Double { range.upperBound - range.lowerBound }

    /// A disc menu loops a clip with no meaningful timeline, and seeking it is refused anyway.
    private var inDiscMenu: Bool { viewModel.discMenuOverlay != nil }

    var body: some View {
        HStack(spacing: 10) {
            Text(TimelineAnchor.formatTime(timelinePosition - range.lowerBound, duration: span))
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .opacity(inDiscMenu ? 0 : 1)
            .allowsHitTesting(false)
            .onAppear {
                if !viewModel.isScrubbing {
                    seekPosition = viewModel.currentTime
                }
            }
            .onChange(of: viewModel.currentTime) { _, newValue in
                if !viewModel.isScrubbing {
                    seekPosition = newValue
                }
            }

            if span > 0 && span.isFinite && !inDiscMenu {
                Slider(
                    value: Binding(
                        get: { timelinePosition },
                        set: { time in
                            seekPosition = time
                            viewModel.scrub(to: time)
                        }
                    ),
                    in: range,
                    onEditingChanged: { editing in
                        isTracking = editing
                        if editing {
                            hoverX = nil
                            viewModel.beginScrub()
                            viewModel.scrub(to: seekPosition)
                        } else {
                            viewModel.scrub(to: seekPosition)
                            viewModel.endScrub()
                            // AppKit can suspend hover events for the entire drag.
                            if showTimelinePreviews {
                                // Keep the existing AirPlay card and decoder across mouse-up.
                                if !viewModel.airPlay.isActive { previewID += 1 }
                                hoverX = pointer.currentX
                            }
                        }
                    }
                )
                .disabled(isPlaybackDisabled)
                .accessibilityLabel("Playback position")
                .background { pointer.allowsHitTesting(false) }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { sliderSize = $0 }
                .onChange(of: showTimelinePreviews) { _, enabled in
                    if !enabled { hoverX = nil }
                }
                .anchorPreference(key: TimelineAnchor.self, value: .bounds) { bounds in
                    guard showTimelinePreviews else { return nil }
                    let previewScrub = isTracking && viewModel.airPlay.isActive && !isPlaybackDisabled
                    let hovering = !isPlaybackDisabled && hoverX != nil
                    return TimelineAnchor(bounds: bounds, hoverX: isPlaybackDisabled ? nil : hoverX,
                                          scrubTime: previewScrub ? seekPosition : nil,
                                          chapterTime: hovering && !previewScrub ? snappedChapter : nil,
                                          previewID: previewID)
                }
                .overlay(alignment: .bottom) {
                    if !visibleChapters.isEmpty {
                        timelineMarkers
                            .offset(y: Self.markerOffset)
                    }
                }
                // Hover over a band centred on the track, extended down to cover the whole marker row.
                // The padding only extends the hover shape; layout is unchanged.
                .padding(.top, Self.hoverBandPadding)
                .padding(.bottom, hoverBandBottomPadding)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard showTimelinePreviews, !isTracking else { return }
                    switch phase {
                    case .active(let point):
                        if hoverX == nil { previewID += 1 }
                        // Over the marker row, hold a still preview of the nearest chapter, centred on its marker.
                        let markerRowTop = Self.hoverBandPadding + sliderSize.height
                            + Self.markerOffset - Self.markerHitHeight
                        let marker = point.y >= markerRowTop ? nearestMarker(to: point.x, width: sliderSize.width) : nil
                        let x = marker?.x ?? point.x  // x is unaffected by vertical padding
                        // Glide when the snap target changes. Keep animating pointer updates until that
                        // glide ends so the spring retargets smoothly instead of jumping to the pointer.
                        let now = Date()
                        if hoverX != nil, marker?.time != snappedChapter, !reduceMotion {
                            snapAnimationEnd = now.addingTimeInterval(Self.snapAnimationDuration)
                        }
                        snappedChapter = marker?.time
                        if now < snapAnimationEnd {
                            withAnimation(.smooth(duration: Self.snapAnimationDuration)) { hoverX = x }
                        } else {
                            hoverX = x
                        }
                    case .ended:
                        hoverX = nil
                        snappedChapter = nil
                        snapAnimationEnd = .distantPast
                    }
                }
                .padding(.top, -Self.hoverBandPadding)
                .padding(.bottom, -hoverBandBottomPadding)
            } else {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.secondary.opacity(0.4))
                    .frame(height: 4)
            }

            Text(TimelineAnchor.formatTime(span, duration: span))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .opacity(inDiscMenu ? 0 : 1)
                .allowsHitTesting(false)
        }
    }

    private var timelineMarkers: some View {
        let hitHeight = Self.markerHitHeight

        return GeometryReader { geometry in
            let markerCenterY = hitHeight / 2
            let width = geometry.size.width
            let chapters = visibleChapters
            let position = { markerX(for: $0, width: width) }

            Canvas { context, _ in
                for chapter in chapters {
                    context.fill(
                        Path(CGRect(x: position(chapter.startTime) - 0.5, y: markerCenterY - 2, width: 1, height: 4)),
                        with: .foreground
                    )
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { tap in
                // Leave the slider and its thumb to handle all input above the marker row.
                guard CGRect(origin: .zero, size: geometry.size).contains(tap.location),
                    !viewModel.isScrubbing, !viewModel.player.isSwitchingVideoTrack
                else { return }
                if let target = nearestMarker(to: tap.location.x, width: width),
                   viewModel.discMenu.allows(.timeSearch) {
                    // Animate the thumb like a native click on the track.
                    withAnimation(.easeOut(duration: 0.2)) { markerSeekTarget = target.time }
                    Task {
                        await viewModel.player.seek(to: target.time)
                        if markerSeekTarget == target.time { markerSeekTarget = nil }
                    }
                }
            })
            .accessibilityHidden(true)
        }
        .frame(height: hitHeight)
    }

    /// Matches the native slider, whose thumb centres sit 10 points in from each end at min and max.
    private func markerX(for time: Double, width: CGFloat) -> CGFloat {
        let thumbInset = min(10, width / 2)
        return thumbInset + (width - 2 * thumbInset) * min(max((time - range.lowerBound) / span, 0), 1)
    }

    private func nearestMarker(to x: CGFloat, width: CGFloat) -> (time: Double, x: CGFloat)? {
        visibleChapters
            .map { (time: $0.startTime, x: markerX(for: $0.startTime, width: width)) }
            .min { abs($0.x - x) < abs($1.x - x) }
            .flatMap { abs($0.x - x) <= Self.markerHitRadius ? $0 : nil }
    }

    private var hoverBandBottomPadding: CGFloat {
        visibleChapters.isEmpty ? Self.hoverBandPadding : max(Self.hoverBandPadding, Self.markerOffset)
    }

    private var visibleChapters: [MediaChapter] {
        viewModel.chapters.filter { range.contains($0.startTime) }
    }
}

/// Read the pointer in slider coordinates, including when the controls have moved.
@MainActor
private struct TimelinePointer: NSViewRepresentable {
    private let view = NSView()

    var currentX: CGFloat? {
        guard let window = view.window else { return nil }
        let event = NSApp.currentEvent
        let location = event?.window === window && event?.type == .leftMouseUp
            ? event?.locationInWindow : nil
        let point = view.convert(location ?? window.mouseLocationOutsideOfEventStream, from: nil)
        return view.bounds.contains(point) ? point.x : nil
    }

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// Resolve the slider bounds outside the interactive glass, which clips its
// descendants while pressed and draws its rim over them while hovering.
private struct TimelineAnchor: PreferenceKey {
    let bounds: Anchor<CGRect>
    let hoverX: CGFloat?
    let scrubTime: Double?
    /// The chapter the hover preview is snapped to, shown exactly rather than at its preceding keyframe.
    let chapterTime: Double?
    let previewID: Int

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
        let travel = max(1, sliderRect.width - 20)
        // During AirPlay tracking the receiver stays at its old time until release.
        // Follow the slider value even when the pointer leaves the track.
        let hoverX = slider.hoverX ?? 10
        let fraction = min(1, max(0, slider.scrubTime.map { ($0 - range.lowerBound) / span }
            ?? ((hoverX - 10) / travel)))
        let x = sliderRect.minX + (slider.scrubTime == nil ? hoverX : 10 + fraction * travel)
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
