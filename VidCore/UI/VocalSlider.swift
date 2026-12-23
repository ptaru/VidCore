import MediaCore
import SwiftUI
import VidCoreEngine

struct VocalSlider: View {
    let player: MediaPlayer
    let stem: String
    /// Starts karaoke as the slider appears, after the button set it up.
    @Binding var startsAtOnce: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @State private var touching = false
    /// The last press came from a pointer. Kept after release so the spring back keeps its anchor.
    @State private var pointerPress = false
    /// Bumped for each light tap: a press, a tap on the button, or a drag reaching 0 or 100%.
    @State private var haptic = 0
    @State private var atLimit = false
    /// Finger press started karaoke at 100% on touch-down; lifting before `holdDelay` taps, holding lets the
    /// same touch drag.
    @State private var pressStarted = false
    @State private var holding = false
    @State private var holdTimer: Task<Void, Never>?
    private static let holdDelay: Duration = .milliseconds(300)
    /// When the slider began magnifying under the current finger, for the release tap.
    @State private var magnifiedSince: Date?
    /// About as long as the growth spring takes to settle.
    private static let fullMagnification: TimeInterval = 0.3
    private var ready: Bool { active && !loading }
    @GestureState private var pressingButton = false
    #else
    /// The level when the current drag began; the drag moves it relatively, like the iOS slider.
    @State private var dragStart: Float?
    #endif
    /// Set once karaoke has been starting for a second, so a quick start shows no progress ring.
    @State private var slowToStart = false
    /// While paused the playback clock does not move, so the fill glides here instead.
    @State private var pausedFill: Float?
    private let diameter = NowPlaying.buttonDiameter
    private let height: CGFloat = 104
    private static let fadeCurve = Animation.timingCurve(0.42, 0, 0.58, 1, duration: StemFade.duration)

    private var level: Float { stemLevel(player, stem).wrappedValue }
    private var active: Bool { player.stemLevels.gain(stem) < 1 }
    private var loading: Bool {
        active && player.stemError == nil && player.stemProgress?.phase != .running
    }

    private func setLevel(_ value: Float) {
        stemLevel(player, stem).wrappedValue = value
    }

    private var pausedGlide: Bool { !player.isPlaying && !reduceMotion }

    private func toggle() {
        // Ignore taps mid-glide, but let a tap cancel karaoke while it is still loading.
        guard pausedFill == nil || loading else { return }
        if active {
            guard pausedGlide, !loading else { return player.restoreStem(stem) }
            pausedFill = level
            withAnimation(Self.fadeCurve) { pausedFill = 1 } completion: {
                pausedFill = nil
                player.restoreStem(stem)
            }
        } else {
            guard reduceMotion || player.presentedStemGain(stem) == nil else { return }
            startAtUsualLevel()
        }
    }

    private func startAtUsualLevel() {
        var levels = player.stemLevels
        levels.gains[stem] = StemCurve.gain(fromSlider: StemCurve.startingLevel)
        // A fade follows the playback clock and would hold at full volume while paused; set the level directly then.
        if pausedGlide { pausedFill = 1 }
        player.setStemLevels(levels, fadingIn: player.isPlaying ? stem : nil)
    }

    #if os(iOS)
    /// Press on expanded slider taps at once; a finger on the collapsed button starts karaoke at 100%, its
    /// tap waiting until draggable.
    private func pressChanged(_ down: Bool) {
        touching = down
        holdTimer?.cancel()
        holdTimer = nil
        guard down else {
            pressStarted = false
            holding = false
            // Releasing a fully magnified slider taps again as it shrinks back.
            if let since = magnifiedSince, Date.now.timeIntervalSince(since) >= Self.fullMagnification {
                haptic += 1
            }
            magnifiedSince = nil
            return
        }
        atLimit = level <= 0 || level >= Float(1).nextDown
        if ready {
            haptic += 1
            if !pointerPress, !reduceMotion { magnifiedSince = .now }
        }
        guard !active, !pointerPress, pausedFill == nil,
              reduceMotion || player.presentedStemGain(stem) == nil else { return }
        pressStarted = true
        setLevel(Float(1).nextDown)
        holdTimer = Task {
            try? await Task.sleep(for: Self.holdDelay)
            guard !Task.isCancelled, touching, pressStarted else { return }
            holding = true
            if ready { slidersTookOver() }
        }
    }

    /// The held press can now drag: tap and count the magnification from here.
    private func slidersTookOver() {
        haptic += 1
        atLimit = true
        if !reduceMotion { magnifiedSince = .now }
    }

    private func pressEnded() {
        if pressStarted {
            // Lifted quickly without dragging, or while still loading: settle at the usual level.
            if loading || (!holding && level == Float(1).nextDown) {
                startAtUsualLevel()
                glideDown(ready)
                return
            }
        }
        if ready, level == Float(1).nextDown { setLevel(1) }
    }

    /// The system took the touch away, so undo what it started.
    private func pressCancelled() {
        guard pressStarted else { return }
        pressStarted = false
        setLevel(1)
    }
    #endif

    /// Starts the paused 100 → level glide once the slider has expanded, after the fade's usual delay.
    private func glideDown(_ expanded: Bool) {
        guard expanded, pausedFill == 1, active else { return }
        withAnimation(Self.fadeCurve.delay(StemFade.delay)) { pausedFill = level } completion: {
            pausedFill = nil
        }
    }

    var body: some View {
        let ticking = player.hasStemFade(stem) && player.isPlaying && !loading && !reduceMotion
        TimelineView(.animation(paused: !ticking)) { _ in
            slider(gain: reduceMotion ? nil : player.presentedStemGain(stem))
        }
        .onAppear {
            guard startsAtOnce else { return }
            startsAtOnce = false
            if !active { toggle() }
        }
        .onChange(of: active && !loading) { _, expanded in glideDown(expanded) }
        .task(id: loading) {
            slowToStart = false
            guard loading, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            slowToStart = true
        }
        #if os(iOS)
        .onChange(of: ready) { _, ready in
            if ready, holding, touching { slidersTookOver() }
        }
        #endif
        // Cancelled or failed before the slider expanded: drop the pending glide.
        .onChange(of: active) { _, active in if !active, pausedFill == 1 { pausedFill = nil } }
    }

    private func slider(gain: Float?) -> some View {
        let restoring = !active && gain != nil
        let expanded = restoring || (active && !loading)
        let displayed = pausedFill ?? gain.map { StemCurve.slider(fromGain: $0) } ?? level
        let label = restoring ? "Restoring vocals" : loading ? "Cancel karaoke" : active ? "Turn off karaoke" : "Turn on karaoke"
        return ZStack(alignment: .bottom) {
            // Size fill with capsule; only the playback clock changes its fraction, so the full slider stays
            // filled through collapse.
            Rectangle().fill(.white)
                .scaleEffect(x: 1, y: expanded ? CGFloat(displayed) : 1, anchor: .bottom)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16).delay(expanded ? 0 : 0.26)) { fill in
                    fill.opacity(expanded ? 1 : 0)
                }
            ZStack {
                if loading && slowToStart {
                    KaraokeLoadingRing(phase: player.stemProgress?.phase, reduceMotion: reduceMotion)
                } else {
                    KaraokeGlyph()
                        .foregroundStyle(.white)
                        .blendMode(.difference)
                }
            }
            .frame(width: diameter, height: diameter)
        }
        .frame(width: diameter, height: expanded ? height : diameter)
        .compositingGroup()
        .clipShape(Capsule())
        .contentShape(Capsule())
        #if os(iOS)
        .overlay {
            // One slider for every state, so a press held on the collapsed button can become a drag.
            RelativeSlider(
                value: Double(displayed), range: 0...1, scrubbing: false,
                label: "Vocals", valueText: { $0.formatted(.percent) }, step: 0.05,
                change: { value in
                    guard ready else { return }
                    let limit = value <= 0 || value >= 1
                    if limit && !atLimit { haptic += 1 }
                    atLimit = limit
                    // Let the finger reverse from the top before turning karaoke off.
                    setLevel(min(Float(value), Float(1).nextDown))
                },
                end: pressEnded,
                activeChanged: pressChanged,
                pressBegan: { pointerPress = $0 },
                verticalVolumeTap: {
                    // `pressEnded` has already settled a press that started karaoke.
                    if pressStarted {
                        if !holding { haptic += 1 }
                        return
                    }
                    if !ready { haptic += 1 }
                    toggle()
                },
                acceptsMovement: ready,
                cancelled: pressCancelled
            )
        }
        .nowPlayingGlass(in: Capsule(), interactive: !expanded)
        .sensoryFeedback(.impact(weight: .light), trigger: haptic)
        .animation(RelativeSlider.growthAnimation(isActive: touching, reduceMotion: reduceMotion)) { content in
            // A finger enlarges from the bottom-right corner clear of the thumb; a pointer keeps subtler
            // centred magnification.
            content.scaleEffect(touching && expanded && !reduceMotion ? (pointerPress ? 1.3 : 2) : 1,
                                anchor: pointerPress ? .center : .bottomTrailing)
        }
        #else
        .gesture(drag.exclusively(before: TapGesture().onEnded { toggle() }))
        .background(ScrollWheelReader(enabled: expanded && !restoring && active && !loading) { delta, finished in
            scrolled(by: delta, finished: finished)
        })
        .nowPlayingGlass(in: Capsule())
        #endif
        .animation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.14), value: expanded)
        .help(expanded && !restoring ? "Drag to adjust vocals. Click anywhere on the slider to turn off karaoke." : label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(expanded ? "Vocals" : label)
        .accessibilityValue(expanded ? displayed.formatted(.percent) : loading ? "Loading" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .accessibilityAdjustableAction { direction in
            guard expanded, !restoring else { return }
            setLevel(level + (direction == .increment ? 0.05 : -0.05))
        }
        .alert("Karaoke unavailable", isPresented: showsError) { Button("OK") {} } message: {
            Text(player.stemError ?? "")
        }
    }

    private var showsError: Binding<Bool> {
        Binding(
            get: { active && player.stemError != nil },
            set: { if !$0 { player.dismissStemError(); setLevel(1) } }
        )
    }

    #if os(macOS)
    private var drag: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                guard active, !loading else { return }
                let start = dragStart ?? level
                dragStart = start
                // Keep the separator warm until release if the drag crosses the top.
                setLevel(min(max(start - Float(value.translation.height / height), 0), Float(1).nextDown))
            }
            .onEnded { _ in
                defer { dragStart = nil }
                guard active, !loading, level == Float(1).nextDown else { return }
                setLevel(1)
            }
    }

    /// Scroll moves the level as a drag would; ending at the top turns karaoke off.
    private func scrolled(by delta: CGFloat, finished: Bool) {
        guard active, !loading else { return }
        if finished {
            if level == Float(1).nextDown { setLevel(1) }
            return
        }
        setLevel(min(max(level + Float(delta / height), 0), Float(1).nextDown))
    }
    #endif
}

#if os(macOS)
/// Reports scroll movement in points (positive up) and `finished` on lift; ignores momentum; local monitor
/// takes no clicks.
private struct ScrollWheelReader: NSViewRepresentable {
    let enabled: Bool
    let scrolled: (CGFloat, Bool) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView() }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.enabled = enabled
        view.scrolled = scrolled
    }

    @MainActor
    final class ReaderView: NSView {
        var enabled = false
        var scrolled: (CGFloat, Bool) -> Void = { _, _ in }
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.handle(event) == true }
                return handled ? nil : event
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard enabled, let window, event.window === window,
                  bounds.contains(convert(event.locationInWindow, from: nil)) else { return false }
            guard event.momentumPhase.isEmpty else { return true }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                scrolled(0, true)
                return true
            }
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
            scrolled(event.isDirectionInvertedFromDevice ? -delta : delta, false)
            return true
        }

        private func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        isolated deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
#endif
