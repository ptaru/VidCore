import VidCoreEngine
import SwiftUI
import AVKit
import UIKit.UIGestureRecognizerSubclass

/// Keep taps possible until horizontal intent is clear; UIKit's pan recogniser waits for
/// a larger translation before reporting its first sample.
@MainActor
private final class SurfacePan: UIGestureRecognizer {
    var catchOnContact: () -> Bool = { false }
    private var trackingTouch = false
    private var origin = CGPoint.zero
    private var last = CGPoint.zero
    private var sampleTime = 0.0
    private var lastMotion = 0.0
    private(set) var beganAt = 0.0
    private(set) var translation = 0.0
    /// Touch slop UIKit delivers in one or two steps as movement starts, left out of the scrub.
    private var absorbed = 0.0
    private var settleStart: Double?
    /// After the scrub starts, a step larger than this within the settle time is leftover slop;
    /// a slow drag moves well under this per frame.
    private static let slopStep = 3.0
    private static let slopSettle = 0.1
    var scrubTranslation: Double { translation - absorbed }
    private(set) var velocity = 0.0
    private(set) var timestamp = 0.0

    override func reset() {
        super.reset()
        trackingTouch = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !trackingTouch, touches.count == 1, let touch = touches.first else {
            state = state == .possible ? .failed : .cancelled
            return
        }
        trackingTouch = true
        origin = touch.location(in: nil)
        last = origin
        beganAt = touch.timestamp
        timestamp = beganAt
        sampleTime = beganAt
        lastMotion = beganAt
        translation = 0
        velocity = 0
        absorbed = 0
        settleStart = nil
        if catchOnContact() {
            // The picture is already gliding, so the slop in the first movement
            // report goes unnoticed. Absorbing it would stall a repeated flick.
            state = .began
        }
    }

    private func sample(_ touch: UITouch) {
        let point = touch.location(in: nil)
        timestamp = touch.timestamp
        translation = Double(point.x - origin.x)
        let dt = timestamp - sampleTime
        let dx = Double(point.x - last.x)
        if dx != 0, dt > 0 {
            let speed = dx / max(dt, 1.0 / 240)
            // A reversal immediately discards velocity from the previous leg.
            let weight = velocity * speed <= 0 || timestamp - lastMotion > 0.07
                ? 1 : 1 - exp(-dt / 0.032)
            velocity += weight * (speed - velocity)
            lastMotion = timestamp
        } else if timestamp - lastMotion > 0.07 {
            velocity = 0
        }
        last = point
        sampleTime = timestamp
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        let previous = translation
        sample(touch)
        if let settleStart, timestamp - settleStart < Self.slopSettle,
                  abs(translation - previous) > Self.slopStep {
            // Slop sometimes arrives in two parts a frame apart: absorb that once; later large steps are fast drags.
            absorbed += translation - previous
            self.settleStart = nil
        }
        if state == .possible {
            let vertical = abs(Double(last.y - origin.y))
            guard max(abs(translation), vertical) >= 3 else { return }
            if abs(translation) > vertical {
                // Start from here: the slop so far would otherwise jump the picture.
                absorbed = translation
                settleStart = timestamp
                state = .began
            } else {
                state = .failed
            }
        } else {
            state = .changed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state != .possible else { state = .failed; return }
        if let touch = touches.first {
            // Lift-off can move the contact centroid. Apply its distance without
            // turning that final tiny movement into a high-speed flick.
            timestamp = touch.timestamp
            translation = Double(touch.location(in: nil).x - origin.x)
            if timestamp - lastMotion > 0.07 || abs(translation) < 8 { velocity = 0 }
        }
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = state == .possible ? .failed : .cancelled
    }
}

struct PhoneVideo: UIViewRepresentable {
    let screen: VideoSurface
    var canBeginScrub: () -> Bool = { false }
    var isCoasting: () -> Bool = { false }
    var onScrubBegan: (TimeInterval) -> Bool = { _ in false }
    var onScrubChanged: (Double, TimeInterval) -> Void = { _, _ in }
    var onScrubEnded: (Double?) -> Void = { _ in }
    var onScrollBegan: (TimeInterval) -> Bool = { _ in false }
    var onScrollChanged: (Double, TimeInterval) -> Void = { _, _ in }
    var onScrollEnded: (Double?) -> Void = { _ in }
    /// Pinch or two-finger drag on the picture: returns false to ignore it.
    var onZoomBegan: (CGPoint) -> Bool = { _ in false }
    /// The fingers' centroid in the view and the pinch scale since the gesture began.
    var onZoomChanged: (CGPoint, Double) -> Void = { _, _ in }
    var onZoomEnded: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> VideoSurface {
        let coordinator = context.coordinator
        let pan = SurfacePan(target: coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.catchOnContact = { [weak coordinator] in coordinator?.parent.isCoasting() == true }
        pan.delegate = coordinator
        screen.addGestureRecognizer(pan)
        coordinator.panRecognizer = pan
        let scroll = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleScroll(_:)))
        scroll.allowedScrollTypesMask = [.continuous, .discrete]
        scroll.cancelsTouchesInView = false
        scroll.delegate = coordinator
        screen.addGestureRecognizer(scroll)
        coordinator.scrollRecognizer = scroll
        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleZoom(_:)))
        pinch.delegate = coordinator
        screen.addGestureRecognizer(pinch)
        coordinator.pinchRecognizer = pinch
        let drag = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleZoom(_:)))
        drag.minimumNumberOfTouches = 2
        drag.maximumNumberOfTouches = 2
        drag.allowedScrollTypesMask = []
        drag.delegate = coordinator
        screen.addGestureRecognizer(drag)
        coordinator.twoFingerRecognizer = drag
        return screen
    }

    func updateUIView(_ uiView: VideoSurface, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ uiView: VideoSurface, coordinator: Coordinator) {
        if let pan = coordinator.panRecognizer {
            uiView.removeGestureRecognizer(pan)
            coordinator.panRecognizer = nil
        }
        if let scroll = coordinator.scrollRecognizer {
            uiView.removeGestureRecognizer(scroll)
            coordinator.scrollRecognizer = nil
        }
        for recognizer in [coordinator.pinchRecognizer, coordinator.twoFingerRecognizer].compactMap({ $0 }) {
            uiView.removeGestureRecognizer(recognizer)
        }
        if coordinator.isZooming {
            coordinator.isZooming = false
            coordinator.parent.onZoomEnded()
        }
        if coordinator.isScrubbing || coordinator.parent.isCoasting() {
            coordinator.isScrubbing = false
            coordinator.parent.onScrubEnded(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: PhoneVideo
        weak var panRecognizer: UIGestureRecognizer?
        weak var scrollRecognizer: UIPanGestureRecognizer?
        weak var pinchRecognizer: UIPinchGestureRecognizer?
        weak var twoFingerRecognizer: UIPanGestureRecognizer?
        var isScrubbing = false
        var isZooming = false
        private var consumed = 0.0
        private var scrollCandidate = false
        private var scrollScrubbing = false
        private var scrollRejected = false
        private var scrollPreviousX: CGFloat = 0

        init(parent: PhoneVideo) {
            self.parent = parent
        }

        private var isZoomRecognizer: (UIGestureRecognizer) -> Bool {
            { [weak self] in $0 === self?.pinchRecognizer || $0 === self?.twoFingerRecognizer }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if isZoomRecognizer(gestureRecognizer) { return !isScrubbing }
            return parent.canBeginScrub()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === scrollRecognizer {
                // Scroll events have no touches; a finger, pencil or mouse click-drag belongs to SurfacePan.
                return touch.type != .direct && touch.type != .pencil && touch.type != .indirectPointer
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // Pointer drags still reach SurfacePan while the scroll recognizer observes indirect input.
            gestureRecognizer === scrollRecognizer || other === scrollRecognizer
                || (isZoomRecognizer(gestureRecognizer) && isZoomRecognizer(other))
        }

        private static func isActive(_ recognizer: UIGestureRecognizer) -> Bool {
            recognizer.state == .began || recognizer.state == .changed
        }

        /// Pinch and two-finger drag form one zoom: it starts with whichever begins first and
        /// ends once both have; the drag alone keeps a scale of 1.
        @objc func handleZoom(_ recognizer: UIGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let recognizers: [UIGestureRecognizer] = [pinchRecognizer, twoFingerRecognizer].compactMap { $0 }
            let active = recognizers.filter { Self.isActive($0) }
            switch recognizer.state {
            case .began, .changed:
                guard recognizer.numberOfTouches >= 2 else { return }
                let centroid = recognizer.location(in: view)
                if !isZooming {
                    guard parent.onZoomBegan(centroid) else { return }
                    isZooming = true
                } else if recognizer === pinchRecognizer, recognizer.state == .began {
                    // The pinch joins a drag: measure its scale from the framing so far.
                    _ = parent.onZoomBegan(centroid)
                }
                let scale = pinchRecognizer.map { Self.isActive($0) ? Double($0.scale) : 1 } ?? 1
                parent.onZoomChanged(centroid, scale)
            case .ended, .cancelled, .failed:
                guard isZooming else { return }
                guard active.isEmpty else {
                    // The pinch ended under a continuing drag: carry on from where it left the picture.
                    if recognizer === pinchRecognizer, let drag = active.first, drag.numberOfTouches >= 2 {
                        _ = parent.onZoomBegan(drag.location(in: view))
                    }
                    return
                }
                isZooming = false
                parent.onZoomEnded()
            default:
                break
            }
        }

        @objc func handlePan(_ recognizer: UIGestureRecognizer) {
            guard let pan = recognizer as? SurfacePan else { return }
            if pan.state == .began {
                guard parent.onScrubBegan(pan.beganAt) else { return }
                isScrubbing = true
                consumed = 0
            }
            guard isScrubbing else { return }
            if pan.state == .began || pan.state == .changed || pan.state == .ended {
                let delta = pan.scrubTranslation - consumed
                consumed = pan.scrubTranslation
                if delta != 0 { parent.onScrubChanged(delta, pan.timestamp) }
            }
            if pan.state == .ended || pan.state == .cancelled || pan.state == .failed {
                isScrubbing = false
                let fling = pan.state == .ended && !UIAccessibility.isReduceMotionEnabled
                parent.onScrubEnded(fling ? pan.velocity : nil)
            }
        }

        @objc func handleScroll(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began:
                // A button-drag pointer touch, if it reaches this recogniser, is SurfacePan's.
                scrollCandidate = recognizer.numberOfTouches == 0
                scrollScrubbing = false
                scrollRejected = false
                scrollPreviousX = 0
            case .changed:
                guard !scrollScrubbing, !scrollRejected else { return }
                if !scrollCandidate {
                    guard recognizer.numberOfTouches == 0, !isScrubbing else { return }
                    scrollCandidate = true
                }
                let translation = recognizer.translation(in: recognizer.view)
                if !scrollScrubbing {
                    guard abs(translation.x) >= 1 || abs(translation.y) >= 1 else { return }
                    guard abs(translation.x) > abs(translation.y) else {
                        scrollRejected = true
                        return
                    }
                    let now = CACurrentMediaTime()
                    guard !isScrubbing, parent.canBeginScrub(), parent.onScrollBegan(now) else { return }
                    isScrubbing = true
                    scrollScrubbing = true
                    scrollPreviousX = 0
                }
                let delta = Double(translation.x - scrollPreviousX)
                scrollPreviousX = translation.x
                if delta != 0 { parent.onScrollChanged(delta, CACurrentMediaTime()) }
            case .ended, .cancelled, .failed:
                if scrollScrubbing {
                    scrollScrubbing = false
                    isScrubbing = false
                    let fling = recognizer.state == .ended && !UIAccessibility.isReduceMotionEnabled
                    let velocity = fling ? Double(recognizer.velocity(in: recognizer.view).x) : nil
                    parent.onScrollEnded(velocity)
                }
                scrollCandidate = false
                scrollRejected = false
            default:
                break
            }
        }
    }
}

struct ShareFile: Identifiable {
    let url: URL
    var id: URL { url }
}

struct ShareSheet: UIViewControllerRepresentable {
    let file: ShareFile
    /// Deletes the file once the sheet closes; exports keep theirs so they can be shared again.
    var removesWhenDone = true
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let url = file.url
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if removesWhenDone {
            controller.completionWithItemsHandler = { _, _, _, _ in
                try? FileManager.default.removeItem(at: url)
            }
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
