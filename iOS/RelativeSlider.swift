import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A slider moved by relative drags: a drag anywhere moves the value by drag distance.
/// A mouse or trackpad click instead sets the value under the pointer and drags absolutely, as on
/// the Mac; fingers never jump the value.
/// The timeline adds vertical slow-down (half/quarter/eighth speed, re-anchored so the picture
/// doesn't jump) and fling coasting like a scroll view, where touching again catches it.
/// The view owns only gesture state; the caller owns the value and receives `begin`, `change`,
/// `end` in that order for each drag on the main actor. A coast belongs to its drag: `end`
/// comes when it stops; catching it continues the same drag without another `begin`.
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
    /// Slower speeds as the finger moves up, and momentum on release.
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
    /// Pointer position along the bar while hovering (snapped to a nearby chapter marker),
    /// nil when it leaves. Pointer devices only; touch drags are unchanged.
    var hoverChanged: ((TimelineHover?) -> Void)? = nil

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: Drag?
    @State private var haptics = UISelectionFeedbackGenerator()
    /// Whether a finger is down. The drag outlives it while a fling coasts.
    @State private var touching = false
    @State private var coast: Task<Void, Never>?
    /// The current press is a mouse or trackpad click.
    @State private var pointerPress = false
    /// Where the click is now, in the bar's coordinates.
    @State private var pointerLocation: CGPoint?
    /// A pointer is over the bar; it looks as it does while touched.
    @State private var hovering = false

    private struct Drag {
        var anchorX: CGFloat
        var anchorValue: Double
        var rate: Double
        var value: Double
    }

    /// Height of the touch area; the track sits at its vertical centre.
    private static let touchHeight: CGFloat = 32
    /// Distance above the track at which each slower speed starts.
    private static let speeds: [(distance: CGFloat, rate: Double, name: String)] = [
        (0, 1, "Hi-speed scrubbing"),
        (60, 0.5, "Half-speed scrubbing"),
        (120, 0.25, "Quarter-speed scrubbing"),
        (180, 0.125, "Fine scrubbing"),
    ]

    /// Releases slower than this, in points per second, stop where they are.
    private static let flingThreshold: CGFloat = 500
    /// UIScrollView's fast deceleration per ms: a 1,000 pt/s flick coasts ~100 points; the normal rate five times as far.
    private static let deceleration = 0.99
    /// The furthest a coast travels, as a fraction of the bar.
    private static let maximumCoast = 0.25

    private var span: Double { max(0.001, range.upperBound - range.lowerBound) }

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let shown = drag?.value ?? value
            let fraction = min(1, max(0, (shown - range.lowerBound) / span))
            // Idle, the bar is slim and translucent; a touch or the pointer brings it forward at once.
            let active = drag != nil || hovering
            let trackView = track(width: width, fraction: fraction, active: active)
            .frame(height: active ? 10 : 6)
            .frame(maxHeight: .infinity)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: active)
            .onChange(of: drag?.rate) { _, rate in
                speedChanged(rate.flatMap { rate in rate < 1 ? Self.speeds.first { $0.rate == rate }?.name : nil })
            }
            .overlay {
                // UIKit, not a SwiftUI drag: begins on contact instead of waiting for the video surface's recognisers.
                ImmediateDrag(
                    changed: { location, isPointer in
                        isPointer ? pointed(at: location, width: width) : moved(location: location, width: width)
                    },
                    ended: { released(velocity: $0, width: width) }
                )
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
        .onDisappear {
            // A coast or touch must not outlive the bar; the caller would never see `end`.
            coast?.cancel()
            coast = nil
            touching = false
            finished()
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
        pointerLocation = location
        if !touching {
            touching = true
            pointerPress = true
            hoverChanged?(nil)
            coast?.cancel()
            coast = nil
            if drag == nil { begin() }
            drag = Drag(anchorX: location.x, anchorValue: target, rate: 1, value: drag?.value ?? value)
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
                drag = Drag(anchorX: location.x, anchorValue: caught.value, rate: rate, value: caught.value)
            } else {
                drag = Drag(anchorX: location.x, anchorValue: value, rate: rate, value: value)
                begin()
            }
            return
        }
        guard var current = drag else { return }
        if rate != current.rate {
            current.anchorX = location.x
            current.anchorValue = current.value
            current.rate = rate
            haptics.selectionChanged()
        }
        let target = current.anchorValue + Double((location.x - current.anchorX) / width) * span * rate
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
        touching = false
        if pointerPress {
            pointerPress = false
            // Hover doesn't resume until the pointer moves; show the preview where the button
            // came up, as the Mac does on mouse-up.
            if let point = pointerLocation, point.y >= 0, point.y <= Self.touchHeight,
               point.x >= 0, point.x <= width {
                hovering = true
                hoverChanged?(TimelineHover(fraction: Double(point.x / width), x: point.x,
                                           chapterTime: nearestChapter(to: point.x, width: width)))
            }
            pointerLocation = nil
            return finished()
        }
        guard let current = drag else { return }
        guard isEnabled, scrubbing, !reduceMotion, abs(velocity) >= Self.flingThreshold else { return finished() }
        // Seconds of film per point at the speed the finger was using.
        let scale = span * current.rate / Double(width)
        let limit = Double(width) * Self.maximumCoast
        coast = Task {
            // A coast from speed v travels v / -ln(deceleration) / 1000 points. Slow a hard flick
            // so it would travel exactly the limit and eases to a stop there instead of hitting it.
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

    private func track(width: CGFloat, fraction: Double, active: Bool) -> some View {
        // Lines within the rounded ends would sit on the curve, so leave them out.
        let xs = chapters.compactMap { time -> CGFloat? in
            guard time > range.lowerBound, time < range.upperBound else { return nil }
            let x = width * (time - range.lowerBound) / span
            return x > 3 && x < width - 3 ? x : nil
        }
        let filled = width * fraction
        return Canvas { context, size in
            let bar = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2, style: .continuous)
            context.fill(bar, with: .color(.white.opacity(active ? 0.32 : 0.22)))
            var played = context
            played.clip(to: Path(CGRect(x: 0, y: 0, width: filled, height: size.height)))
            played.fill(bar, with: .color(.white.opacity(active ? 1 : 0.62)))
            context.clip(to: bar)
            for x in xs {
                context.fill(Path(CGRect(x: x - 0.5, y: 0, width: 1, height: size.height)),
                             with: .color(.gray.opacity(0.45)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Reports a single touch from touchdown: location on every change, then horizontal release
/// velocity in points per second (0 when cancelled).
private struct ImmediateDrag: UIViewRepresentable {
    /// Location, and whether the touch is a mouse or trackpad click.
    let changed: (CGPoint, Bool) -> Void
    let ended: (CGFloat) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let recognizer = ContactPan(target: context.coordinator, action: #selector(Coordinator.handle(_:)))
        recognizer.delegate = context.coordinator
        view.addGestureRecognizer(recognizer)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    /// A finger rolls a few points as it lifts; at phone widths that is seconds of film. Movement
    /// after a rest is held briefly and dropped if the finger lifts meanwhile.
    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ImmediateDrag
        private var lastInput = 0.0
        private var held: CGPoint?
        private var reportedMove = false
        private var heldGeneration = 0
        /// Movement after the finger has rested this long is held back…
        private static let rest = 0.08
        /// …for this long, and dropped if the finger lifts in the meantime.
        private static let liftWindow = 0.06

        init(parent: ImmediateDrag) { self.parent = parent }

        @objc func handle(_ recognizer: ContactPan) {
            let now = CACurrentMediaTime()
            switch recognizer.state {
            case .began:
                held = nil
                reportedMove = false
                lastInput = now
                parent.changed(recognizer.isPointer ? recognizer.rawLocation : recognizer.stableLocation,
                               recognizer.isPointer)
            case .changed:
                // A pointer doesn't roll as it lifts; follow it exactly.
                if recognizer.isPointer { return parent.changed(recognizer.rawLocation, true) }
                let location = recognizer.stableLocation
                defer { lastInput = now }
                if held != nil { held = location; return }
                // The first movement starts the drag; only later pauses can precede a lift.
                guard reportedMove, now - lastInput >= Self.rest else {
                    reportedMove = true
                    return parent.changed(location, false)
                }
                held = location
                heldGeneration &+= 1
                let generation = heldGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.liftWindow) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.heldGeneration == generation, let location = self.held else { return }
                        self.held = nil
                        self.parent.changed(location, false)
                    }
                }
            case .ended, .cancelled, .failed:
                // A lift inside the window drops the held roll, and with it any flick it implied.
                let dropped = held != nil
                held = nil
                heldGeneration &+= 1
                parent.ended(recognizer.state == .ended && !dropped ? recognizer.velocity : 0)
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
    private(set) var velocity: CGFloat = 0
    /// The touch is a mouse or trackpad click (`UIApplicationSupportsIndirectInputEvents`).
    private(set) var isPointer = false
    /// The touch exactly where it is in the view. A pointer has no slop or glass press to correct for.
    private(set) var rawLocation = CGPoint.zero
    private var startLocal = CGPoint.zero
    private var startWindow = CGPoint.zero
    private var current = CGPoint.zero
    /// The touch in view coordinates, measured as screen movement from touchdown. Interactive
    /// glass scales the panel while pressed, so raw view coordinates would move a resting finger.
    var stableLocation: CGPoint {
        CGPoint(x: startLocal.x + current.x - startWindow.x, y: startLocal.y + current.y - startWindow.y)
    }
    private var originX: CGFloat = 0
    private(set) var hasMoved = false
    private var firstMove: TimeInterval = 0
    /// After movement starts, a step larger than this within the settle time is leftover slop;
    /// a slow drag moves under a point per frame.
    private static let slopStep: CGFloat = 3
    private static let slopSettle: TimeInterval = 0.1
    private var lastX: CGFloat = 0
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
        hasMoved = false
        lastX = startWindow.x
        originX = lastX
        lastTime = touch.timestamp
        lastMotion = touch.timestamp
        velocity = 0
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        let previous = current
        current = touch.location(in: nil)
        rawLocation = touch.location(in: view)
        if !hasMoved {
            // UIKit reports no movement until the finger has passed its touch slop, then reports
            // the whole few points at once. Start from here so the bar moves smoothly instead of jumping.
            hasMoved = true
            firstMove = touch.timestamp
            startWindow = current
        } else if touch.timestamp - firstMove < Self.slopSettle,
                  abs(current.x - previous.x) > Self.slopStep {
            // The slop sometimes arrives in two parts, the second a frame later: absorb that too.
            startWindow.x += current.x - previous.x
            startWindow.y += current.y - previous.y
        }
        let x = current.x
        let dt = touch.timestamp - lastTime
        if dt > 0, x != lastX {
            let speed = (x - lastX) / max(dt, 1.0 / 240)
            // Smooth over ~30 ms; a reversal or pause discards the old leg.
            let weight = velocity * speed <= 0 || touch.timestamp - lastMotion > 0.07 ? 1 : 1 - exp(-dt / 0.032)
            velocity += weight * (speed - velocity)
            lastMotion = touch.timestamp
        }
        lastX = x
        lastTime = touch.timestamp
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        // A paused finger, or a tap that only rolled a few points, is not a flick.
        if let touch = touches.first,
           touch.timestamp - lastMotion > 0.07 || abs(touch.location(in: nil).x - originX) < 8 {
            velocity = 0
        }
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .cancelled
    }
}
