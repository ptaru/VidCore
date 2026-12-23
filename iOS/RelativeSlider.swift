import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Relative-drag slider; a click sets the value under the pointer instead. Timeline adds vertical
/// slow-down and fling coasting caught by touch. Owns only gesture state; caller owns the value and
/// receives begin, change, end in order on the main actor; catching a coast continues the same drag.
struct TimelineHover: Equatable {
    /// Pointer position along the track (0...1).
    let fraction: Double
    /// Pointer position in the slider's coordinates.
    let x: CGFloat
    let chapterTime: Double?
}

struct RelativeSlider: View {
    let value: Double
    let range: ClosedRange<Double>
    var chapters: [Double] = []
    /// Slower speeds as the finger moves up. Volume uses a shorter coast at full speed.
    var scrubbing = true
    let label: String
    let valueText: (Double) -> String
    /// How far one VoiceOver adjustment moves the value.
    let step: Double
    var begin: () -> Void = {}
    let change: (Double) -> Void
    var end: () -> Void = {}
    /// VoiceOver adjustments; by default they go through `change`.
    var adjust: ((Double) -> Void)?
    /// Slower speed in use (e.g. "Half-speed scrubbing"), or nil at full speed.
    var speedChanged: (String?) -> Void = { _ in }
    /// Pointer hover position along the bar (snapped to a chapter), nil on leave; pointers only.
    var hoverChanged: ((TimelineHover?) -> Void)? = nil
    /// Bar active/inactive state, including hover, for aligned rows following the spring.
    var activeChanged: ((Bool) -> Void)? = nil
    /// Vertical control only: as each press begins, whether it is a mouse or trackpad click.
    var pressBegan: ((_ pointer: Bool) -> Void)? = nil
    /// The audio player reserves space outside the track for speaker symbols.
    var showsSpeakers = false
    /// A vertical volume control supplies its own artwork and handles taps separately.
    var verticalVolumeTap: (() -> Void)? = nil
    /// False while the control is not ready: the finger is tracked, but movement/flings change nothing.
    var acceptsMovement = true
    /// The system cancelled the touch; called before `end`.
    var cancelled: () -> Void = {}
    /// Self-advance rate (playback rate, else 0); between updates the bar extrapolates for smoothness.
    var advancing: Double = 0

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: Drag?
    @State private var haptics = UISelectionFeedbackGenerator()
    /// Whether a finger is down. The drag outlives it while a fling coasts.
    @State private var touching = false
    @State private var coast: Task<Void, Never>?
    @State private var pointerPress = false
    @State private var hovering = false
    @State private var valueDate = Date()
    /// Extrapolation stops this long after an update, so a stalled source doesn't run away.
    private static let maximumExtrapolation: TimeInterval = 0.5

    private struct Drag {
        var lastX: CGFloat
        var rate: Double
        var value: Double
    }

    /// Height of the touch area; the track sits at its vertical centre.
    private static let touchHeight: CGFloat = 32
    /// Track heights at rest and while touched; the active bar stays well inside the touch area.
    private static let idleHeight: CGFloat = 6
    private static let activeHeight: CGFloat = 14
    /// Fraction trimmed from each end at rest. Touching blooms the bar out to its full width.
    private static let idleWidthInset: CGFloat = 0.024
    private static let idleTrackOpacity = 0.22
    private static let activeTrackOpacity = 0.32
    private static let idleFillOpacity = 0.62
    private static let activeFillOpacity = 1.0

    /// Touch swells the bar with overshoot; release settles past rest like the system scrubber.
    static func growthAnimation(isActive: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return isActive
            ? .spring(response: 0.37, dampingFraction: 0.78)
            : .spring(response: 0.40, dampingFraction: 0.62)
    }

    static func widthInsetFraction(for grow: Double) -> CGFloat {
        (1 - min(1, CGFloat(grow))) * idleWidthInset
    }

    /// Brightens briskly on touch, then lingers and dims with a softer bounce; shared with aligned labels.
    static func brightnessAnimation(isActive: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return isActive
            ? .easeOut(duration: 0.14)
            : .spring(response: 0.30, dampingFraction: 0.50).delay(0.08)
    }

    /// Distance above the track at which each slower speed starts.
    private static let speeds: [(distance: CGFloat, rate: Double, name: String)] = [
        (0, 1, "Hi-speed scrubbing"),
        (60, 0.5, "Half-speed scrubbing"),
        (120, 0.25, "Quarter-speed scrubbing"),
        (180, 0.125, "Fine scrubbing"),
    ]

    /// Releases slower than this, in points per second, stop where they are.
    private static let flingThreshold: CGFloat = 180
    /// UIScrollView's fast deceleration per ms: a 1,000 pt/s flick coasts ~100 points; the normal rate five times as far.
    private static let deceleration = 0.99
    /// The furthest a coast travels, as a fraction of the bar.
    private var maximumCoast: Double { scrubbing ? 0.25 : 0.10 }

    private var span: Double { max(0.001, range.upperBound - range.lowerBound) }

    private func fraction(of value: Double) -> Double {
        min(1, max(0, (value - range.lowerBound) / span))
    }

    var body: some View {
        Group {
            if let verticalVolumeTap {
                GeometryReader { proxy in
                    interaction(length: max(1, proxy.size.height), verticalTap: verticalVolumeTap)
                }
                // The vertical control follows contact, not the coast after release.
                .onChange(of: touching) { _, down in
                    if down { pressBegan?(pointerPress) }
                    activeChanged?(down)
                }
                .onDisappear { activeChanged?(false) }
                .accessibilityHidden(true)
            } else {
                horizontalBar
            }
        }
        .onDisappear {
            // A coast or touch must not outlive the bar; the caller would never see `end`.
            coast?.cancel()
            coast = nil
            touching = false
            finished()
        }
    }

    private func interaction(length: CGFloat, verticalTap: (() -> Void)? = nil) -> some View {
        ImmediateDrag(
            changed: { location, isPointer in
                guard isPointer else { return moved(location: location, width: length) }
                // The vertical control moves relatively for a pointer too, as it does for a finger.
                guard verticalTap != nil else { return pointed(at: location, width: length) }
                if !touching { pointerPress = true }
                moved(location: location, width: length)
            },
            ended: { released(velocity: $0, width: length) },
            verticalTap: verticalTap,
            cancelled: cancelled,
            scrolls: verticalTap != nil && acceptsMovement
        )
    }

    private var horizontalBar: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let fraction = fraction(of: drag?.value ?? value)
            let extrapolates = drag == nil && advancing > 0 && !reduceMotion
            let active = drag != nil || hovering
            // Values set by events glide outside a drag; the timeline follows playback directly, so it doesn't animate.
            let glides = !scrubbing && drag == nil && !reduceMotion
            let trackView = AnimatableValue(value: active ? 1 : 0) { grow in
                AnimatableValue(value: active ? 1 : 0) { light in
                    TimelineView(.animation(paused: !extrapolates)) { context in
                        let elapsed = min(Self.maximumExtrapolation, max(0, context.date.timeIntervalSince(valueDate)))
                        let current = extrapolates ? self.fraction(of: value + elapsed * advancing) : fraction
                        AnimatableValue(value: current) { fraction in
                            track(width: width, fraction: fraction, grow: grow, light: light)
                                .overlay {
                                    if showsSpeakers {
                                        speakers(width: width, muted: fraction == 0, grow: grow, light: light)
                                    }
                                }
                        }
                        .animation(glides ? .smooth(duration: 0.25) : nil, value: fraction)
                    }
                }
                .animation(Self.brightnessAnimation(isActive: active, reduceMotion: reduceMotion), value: active)
            }
            .animation(Self.growthAnimation(isActive: active, reduceMotion: reduceMotion), value: active)
            .frame(maxHeight: .infinity)
            .onChange(of: value) { valueDate = Date() }
            .onChange(of: drag?.rate) { _, rate in
                speedChanged(rate.flatMap { rate in rate < 1 ? Self.speeds.first { $0.rate == rate }?.name : nil })
            }
            .overlay {
                // UIKit, not a SwiftUI drag: begins on contact instead of waiting for the video surface's recognisers.
                interaction(length: width)
            }
            trackView.onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let point):
                    if !hovering { hovering = true }
                    // As on the Mac, the preview hides while the button is down on the bar.
                    guard let hoverChanged, !pointerPress else { return }
                    hoverChanged(TimelineHover(
                        fraction: Double(min(max(point.x / width, 0), 1)),
                        x: min(max(point.x, 0), width),
                        chapterTime: nearestChapter(to: point.x, width: width)))
                case .ended:
                    // A click ends hover too; the press keeps the bar active meanwhile.
                    hovering = false
                    hoverChanged?(nil)
                }
            }
        }
        .frame(height: Self.touchHeight)
        .onChange(of: drag != nil || hovering) { _, active in
            activeChanged?(active)
        }
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(valueText(value))
        .accessibilityAdjustableAction { direction in
            let delta: Double
            switch direction {
            case .increment: delta = step
            case .decrement: delta = -step
            @unknown default: return
            }
            if let adjust { adjust(delta) } else { change(min(range.upperBound, max(range.lowerBound, value + delta))) }
        }
    }

    /// A click sets the value under the pointer; dragging keeps it there, without slow-down or flings.
    private func pointed(at location: CGPoint, width: CGFloat) {
        guard isEnabled else { return }
        let target = range.lowerBound + Double(min(max(location.x / width, 0), 1)) * span
        if !touching {
            touching = true
            pointerPress = true
            hoverChanged?(nil)
            coast?.cancel()
            coast = nil
            if drag == nil { begin() }
            drag = Drag(lastX: location.x, rate: 1, value: drag?.value ?? value)
        }
        guard var current = drag else { return }
        current.value = apply(target, from: current.value)
        drag = current
    }

    private func moved(location: CGPoint, width: CGFloat) {
        guard isEnabled else { return }
        // Distance above the track's centre; dragging below the bar keeps full speed.
        let above = scrubbing ? max(0, Self.touchHeight / 2 - location.y) : 0
        let rate = Self.speeds.last { above >= $0.distance }?.rate ?? 1
        if !touching {
            touching = true
            haptics.prepare()
            if let caught = drag {
                // Catch a coasting fling: carry on from where it got to.
                coast?.cancel()
                coast = nil
                drag = Drag(lastX: location.x, rate: rate, value: caught.value)
            } else {
                drag = Drag(lastX: location.x, rate: rate, value: value)
                begin()
            }
            return
        }
        guard var current = drag else { return }
        guard acceptsMovement else {
            current.lastX = location.x
            drag = current
            return
        }
        if rate != current.rate {
            current.rate = rate
            haptics.selectionChanged()
        }
        // Consume every step, including across a speed boundary; reversing at a track end takes effect at once.
        let target = current.value + Double((location.x - current.lastX) / width) * span * rate
        current.lastX = location.x
        current.value = apply(target, from: current.value)
        drag = current
    }

    private func apply(_ target: Double, from previous: Double) -> Double {
        let clamped = min(range.upperBound, max(range.lowerBound, target))
        guard clamped != previous else { return clamped }
        let low = min(clamped, previous), high = max(clamped, previous)
        if chapters.contains(where: { $0 > low && $0 <= high }) { haptics.selectionChanged() }
        change(clamped)
        return clamped
    }

    private func released(velocity: CGFloat, width: CGFloat) {
        let velocity = acceptsMovement ? velocity : 0
        touching = false
        if pointerPress {
            pointerPress = false
            // The click ended hover, which resumes only when the pointer moves over the bar again; marking
            // hovered here could stick.
            return finished()
        }
        guard let current = drag else { return }
        guard isEnabled, !reduceMotion, abs(velocity) >= Self.flingThreshold else { return finished() }
        // Value per point at the speed the finger was using.
        let scale = span * current.rate / Double(width)
        let limit = Double(width) * maximumCoast
        coast = Task {
            // Coast from v travels v / -ln(deceleration) / 1000 points; cap speed so hard flicks stop at the limit.
            let fastest = limit * 1000 * -log(Self.deceleration)
            var speed = min(abs(Double(velocity)), fastest) * (velocity < 0 ? -1 : 1)
            var travelled = 0.0
            var last = ContinuousClock.now
            while !Task.isCancelled, abs(speed) > 20, var state = drag {
                try? await Task.sleep(for: .milliseconds(8))
                guard !Task.isCancelled else { return }
                let now = ContinuousClock.now
                let ms = Double((now - last).components.attoseconds) / 1e15 + Double((now - last).components.seconds) * 1000
                last = now
                let decay = pow(Self.deceleration, ms)
                // Distance covered while decaying exponentially over this interval.
                var distance = speed * (1 - decay) / -log(Self.deceleration) / 1000
                speed *= decay
                // Guards rounding only; the speed scaling keeps coasts inside the limit.
                if travelled + abs(distance) >= limit {
                    distance = (limit - travelled) * (distance < 0 ? -1 : 1)
                    speed = 0
                }
                travelled += abs(distance)
                let previous = state.value
                state.value = apply(previous + distance * scale, from: previous)
                drag = state
                if state.value == range.lowerBound || state.value == range.upperBound { break }
            }
            guard !Task.isCancelled else { return }
            coast = nil
            finished()
        }
    }

    private func finished() {
        guard drag != nil else { return }
        drag = nil
        end()
    }

    /// A chapter marker within the pointer's hit radius, matching the Mac timeline's feel.
    private static let chapterHoverRadius: CGFloat = 10

    private func nearestChapter(to x: CGFloat, width: CGFloat) -> Double? {
        let candidates = chapters.compactMap { time -> (time: Double, x: CGFloat)? in
            guard time > range.lowerBound, time < range.upperBound else { return nil }
            let markerX = width * (time - range.lowerBound) / span
            guard markerX > 3, markerX < width - 3 else { return nil }
            return (time, markerX)
        }
        return candidates
            .min { abs($0.x - x) < abs($1.x - x) }
            .flatMap { abs($0.x - x) <= Self.chapterHoverRadius ? $0.time : nil }
    }

    // Anchor glyph inner edges to the moving caps so unequal symbol widths leave equal gaps.
    private static let speakerGap: CGFloat = 14
    private static let speakerPointSize: CGFloat = 15

    /// Pads speakers to line up with a full-width slider's resting caps; measured unmuted so muting doesn't
    /// move the bar.
    @MainActor static var speakerAlignedPadding: (leading: CGFloat, trailing: CGFloat) {
        let config = UIImage.SymbolConfiguration(font: .systemFont(ofSize: speakerPointSize))
        func ink(_ name: String) -> CGFloat {
            guard let image = UIImage(systemName: name, withConfiguration: config) else { return 0 }
            let insets = image.alignmentRectInsets
            return image.size.width - insets.left - insets.right
        }
        let left = ink("speaker.fill"), right = ink("speaker.wave.3.fill")
        // The bar's resting inset is a fraction of its own width, so solve both sides together.
        let total = (2 * speakerGap + left + right) / (1 - 2 * idleWidthInset)
        return ((total + left - right) / 2, (total - left + right) / 2)
    }

    private func speakers(width: CGFloat, muted: Bool, grow: Double, light: Double) -> some View {
        let gap = Self.speakerGap
        let inset = width * Self.widthInsetFraction(for: grow)
        let scale = 1 + 0.1 * CGFloat(grow)
        return HStack(spacing: 0) {
            Image(systemName: muted ? "speaker.slash.fill" : "speaker.fill")
                .fixedSize()
                .scaleEffect(scale, anchor: .trailing)
                .frame(width: 0, alignment: .trailing)
            Spacer(minLength: 0)
            Image(systemName: "speaker.wave.3.fill")
                .fixedSize()
                .scaleEffect(scale, anchor: .leading)
                .frame(width: 0, alignment: .leading)
        }
        .frame(width: width + 2 * (gap - inset))
        .font(.system(size: Self.speakerPointSize))
        .foregroundStyle(.white)
        .opacity(0.76 + 0.24 * light)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func track(width: CGFloat, fraction: Double, grow: Double, light: Double) -> some View {
        Canvas { context, size in
            let inset = width * Self.widthInsetFraction(for: grow)
            let barWidth = width - 2 * inset
            let idle: CGFloat = scrubbing ? Self.idleHeight : 7
            let expanded: CGFloat = scrubbing ? Self.activeHeight : 17
            let barHeight = max(1, idle + (expanded - idle) * CGFloat(grow))
            let barRect = CGRect(x: inset, y: (size.height - barHeight) / 2, width: barWidth, height: barHeight)
            let bar = Path(roundedRect: barRect, cornerRadius: barHeight / 2, style: .continuous)
            let trackLift = (Self.activeTrackOpacity - Self.idleTrackOpacity) * light
            let fillLift = (Self.activeFillOpacity - Self.idleFillOpacity) * light
            let trackOpacity = min(1, max(0, Self.idleTrackOpacity + trackLift))
            let fillOpacity = min(1, max(0, Self.idleFillOpacity + fillLift))
            context.fill(bar, with: .color(.white.opacity(trackOpacity)))
            let filled = barWidth * CGFloat(fraction)
            var played = context
            played.clip(to: Path(CGRect(x: barRect.minX, y: barRect.minY, width: filled, height: barRect.height)))
            played.fill(bar, with: .color(.white.opacity(fillOpacity)))
            context.clip(to: bar)
            // Lines within the rounded ends would sit on the curve, so leave them out.
            for time in chapters {
                guard time > range.lowerBound, time < range.upperBound else { continue }
                let x = barRect.minX + barWidth * CGFloat((time - range.lowerBound) / span)
                guard x > barRect.minX + 3, x < barRect.maxX - 3 else { continue }
                context.fill(Path(CGRect(x: x - 0.5, y: barRect.minY, width: 1, height: barRect.height)),
                             with: .color(.gray.opacity(0.45)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Aligns a row beneath a slider to the bar's leading/trailing edges as it swells and springs back.
struct RelativeSliderAlignedRow<Content: View>: View {
    let active: Bool
    let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(active: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.active = active
        self.content = content
    }

    var body: some View {
        AnimatableValue(value: active ? 1 : 0) { grow in
            TrackAlignedLayout(fraction: RelativeSlider.widthInsetFraction(for: grow)) {
                content()
            }
        }
        .animation(RelativeSlider.growthAnimation(isActive: active, reduceMotion: reduceMotion), value: active)
    }
}

private struct TrackAlignedLayout: Layout {
    let fraction: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        guard let width = proposal.width else { return subview.sizeThatFits(proposal) }
        let inset = fraction * width
        let size = subview.sizeThatFits(ProposedViewSize(width: max(0, width - 2 * inset), height: proposal.height))
        return CGSize(width: width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let inset = fraction * bounds.width
        subview.place(at: CGPoint(x: bounds.minX + inset, y: bounds.minY), anchor: .topLeading,
                      proposal: ProposedViewSize(width: max(0, bounds.width - 2 * inset), height: bounds.height))
    }
}

/// Re-evaluates its content with the interpolated value while SwiftUI runs an animation.
private struct AnimatableValue<Content: View>: View, Animatable {
    var value: Double
    let content: (Double) -> Content

    var animatableData: Double {
        get { value }
        set { value = newValue }
    }

    var body: some View { content(value) }
}

/// Reports one touch from touchdown: location on changes, then release velocity in pt/s (0 if cancelled).
private struct ImmediateDrag: UIViewRepresentable {
    /// Location, and whether the touch is a mouse or trackpad click.
    let changed: (CGPoint, Bool) -> Void
    let ended: (CGFloat) -> Void
    let verticalTap: (() -> Void)?
    let cancelled: () -> Void
    /// Two-finger trackpad scrolls and mouse wheels move the value as a pointer drag would.
    var scrolls = false

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let recognizer = ContactPan(target: context.coordinator, action: #selector(Coordinator.handle(_:)))
        recognizer.vertical = verticalTap != nil
        recognizer.delegate = context.coordinator
        view.addGestureRecognizer(recognizer)
        let scroll = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.scroll(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        scroll.delegate = context.coordinator
        view.addGestureRecognizer(scroll)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ImmediateDrag
        private var tapOrigin: CGPoint?

        init(parent: ImmediateDrag) { self.parent = parent }

        /// A scroll is reported as a relative pointer drag along the slider: fingers up raise it.
        @objc func scroll(_ recognizer: UIPanGestureRecognizer) {
            let along = -recognizer.translation(in: recognizer.view).y
            switch recognizer.state {
            case .began:
                guard parent.scrolls else { return }
                parent.changed(.zero, true)
            case .changed:
                guard parent.scrolls else { return }
                parent.changed(CGPoint(x: along, y: 0), true)
            case .ended, .cancelled, .failed:
                parent.ended(0)
            default: break
            }
        }

        @objc func handle(_ recognizer: ContactPan) {
            let location = recognizer.locationForSlider
            let pointer = recognizer.isPointer
            switch recognizer.state {
            case .began:
                if parent.verticalTap != nil {
                    tapOrigin = location
                    // Touch catches a coast immediately. A pointer sets the level only on drag.
                    if pointer { return }
                }
                parent.changed(location, pointer)
            case .changed, .ended:
                if let origin = tapOrigin {
                    if abs(location.x - origin.x) < 3 {
                        if recognizer.state == .ended {
                            tapOrigin = nil
                            if !pointer { parent.ended(0) }
                            parent.verticalTap?()
                        }
                        return
                    }
                    tapOrigin = nil
                }
                if recognizer.state == .changed || recognizer.hasFinalMovement {
                    parent.changed(location, pointer)
                }
                if recognizer.state == .ended { parent.ended(recognizer.velocity) }
            case .cancelled, .failed:
                tapOrigin = nil
                parent.cancelled()
                parent.ended(0)
            default: break
            }
        }

        // The bar's touch wins over anything behind it, such as the video's scrub pan.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { false }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf other: UIGestureRecognizer) -> Bool { false }
    }
}

/// Begins on touch-down, unlike UIPanGestureRecognizer, which waits for movement.
@MainActor
private final class ContactPan: UIGestureRecognizer {
    var vertical = false
    /// Project screen movement onto the increasing axis of either slider.
    private func position(_ point: CGPoint) -> CGFloat { vertical ? -point.y : point.x }
    private(set) var velocity: CGFloat = 0
    /// The touch is a mouse or trackpad click (`UIApplicationSupportsIndirectInputEvents`).
    private(set) var isPointer = false
    /// The touch exactly where it is in the view. A pointer has no slop or glass press to correct for.
    private var rawLocation = CGPoint.zero
    private var startLocal = CGPoint.zero
    private var startWindow = CGPoint.zero
    private var current = CGPoint.zero
    /// Screen movement since touchdown, each step divided by the view's scale at the time.
    private var travel = CGPoint.zero
    /// Touch in view coordinates from screen travel; dividing by scale keeps it under the finger if the view
    /// grows while pressed.
    var locationForSlider: CGPoint {
        let point = isPointer ? rawLocation : CGPoint(x: startLocal.x + travel.x, y: startLocal.y + travel.y)
        guard vertical else { return point }
        return CGPoint(x: (view?.bounds.height ?? 0) - point.y, y: point.x)
    }
    private(set) var hasFinalMovement = false
    private static let pause: TimeInterval = 0.07
    private var lastTime: TimeInterval = 0
    private var lastMotion: TimeInterval = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .possible, touches.count == 1, let touch = touches.first else {
            if state == .possible { state = .failed }
            return
        }
        isPointer = touch.type == .indirectPointer
        startLocal = touch.location(in: view)
        rawLocation = startLocal
        startWindow = touch.location(in: nil)
        current = startWindow
        travel = .zero
        hasFinalMovement = false
        lastTime = touch.timestamp
        lastMotion = touch.timestamp
        velocity = 0
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        rawLocation = touch.location(in: view)
        record(touch.location(in: nil), at: touch.timestamp)
        state = .changed
    }

    /// On-screen points per view point, including any scale effects applied above the view.
    private var displayScale: CGFloat {
        guard let view, view.bounds.width > 0 else { return 1 }
        return max(0.01, view.convert(view.bounds, to: nil).width / view.bounds.width)
    }

    private func record(_ point: CGPoint, at time: TimeInterval) {
        let scale = displayScale
        let lastX = position(travel)
        travel.x += (point.x - current.x) / scale
        travel.y += (point.y - current.y) / scale
        current = point
        let x = position(travel)
        let dt = time - lastTime
        if dt > 0, x != lastX {
            let speed = (x - lastX) / max(dt, 1.0 / 240)
            // Smooth over ~30 ms; a reversal or pause discards the old leg.
            let weight = velocity * speed <= 0 || time - lastMotion > Self.pause ? 1 : 1 - exp(-dt / 0.032)
            velocity += weight * (speed - velocity)
            lastMotion = time
        }
        lastTime = time
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else {
            state = .cancelled
            return
        }
        let end = touch.location(in: nil)
        let paused = touch.timestamp - lastMotion > Self.pause
        // A short swipe can arrive as down/up alone; ignore sub-point lift jitter and roll-off after a pause.
        if isPointer {
            let point = touch.location(in: view)
            hasFinalMovement = point != rawLocation
            rawLocation = point
        } else if !paused && abs(position(end) - position(current)) >= 1 {
            record(end, at: touch.timestamp)
            hasFinalMovement = true
        }
        // Reject lift jitter, then ease into full momentum for longer swipes.
        let distance = abs(position(current) - position(startWindow))
        if paused || distance < 4 {
            velocity = 0
        } else {
            velocity *= min(1, distance / 12)
        }
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .cancelled
    }
}
