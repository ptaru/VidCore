/// Main-actor slider input history; a turn invalidates outstanding work even if the pointer recrosses the same time.
struct ScrubTraversal {
    private var last: Double?
    private var arrival: ContinuousClock.Instant?
    private var velocity = 0.0
    private(set) var turn: UInt64 = 0
    // Use input velocity, not distance between worker updates: one long decode can coalesce tiny moves while the pointer settles.
    var preparingRelease: Bool {
        hasPreviewThisLeg && abs(velocity) < 24
    }

    private var hasPreviewThisLeg = false
    private(set) var hasScrubPicture = false
    private var lastComposite: ContinuousClock.Instant?

    mutating func notePreview(composited: Bool, now: ContinuousClock.Instant = .now) {
        hasPreviewThisLeg = true
        hasScrubPicture = true
        lastComposite = composited ? now : nil
    }

    /// Avoid a second intermediate GPU submission within one short decode slice; first pictures, turns and exact results bypass.
    func coalescesComposite(now: ContinuousClock.Instant = .now) -> Bool {
        guard hasPreviewThisLeg, let lastComposite else { return false }
        return now - lastComposite < .milliseconds(10)
    }

    var reversing: Bool { velocity < 0 }
    var steady: Bool { velocity != 0 && abs(velocity) <= 15 }

    mutating func append(_ time: Double, now: ContinuousClock.Instant = .now) {
        defer { last = time; arrival = now }
        guard let last, let arrival else { return }
        let delta = time - last
        let interval = (now - arrival).components
        let elapsed = Double(interval.seconds) + Double(interval.attoseconds) * 1e-18
        if delta * velocity < 0 || now - arrival > .milliseconds(100) {
            turn &+= 1
            hasPreviewThisLeg = false
            velocity = 0
        }
        let fresh = abs(delta) > 0.25 && now - arrival <= .milliseconds(100)
        let speed = delta / max(0.008, elapsed)
        velocity = velocity == 0 || !fresh ? speed : 0.6 * velocity + 0.4 * speed
    }

    /// Whether pointer events are still arriving closely enough for short decode slices.
    func isMoving(now: ContinuousClock.Instant = .now) -> Bool {
        guard let arrival else { return false }
        return now - arrival < .milliseconds(70)
    }
}

extension MediaPlayer {
    /// Only the current exact result may correct an overshoot during a drag.
    func shouldDisplayScrubProgress(
        _ frame: VideoFrame, toward latest: Double, replacing displayedPTS: Double?
    ) -> Bool {
        if frame.enhancement != nil, sliderRequests.coalescesComposite() { return false }
        guard let displayedPTS else { return true }
        let pts = frame.presentationTime
        // Before the first submission the displayed timestamp belongs to playback.
        if sliderRequests.hasScrubPicture, sliderRequests.isMoving(), sliderRequests.reversing {
            if pts > displayedPTS { return false }
            // Decoding forward from a keyframe falls short of pointer; showing it would step the covering
            // picture forwards again.
            let rate = videoInfo?.frameRate ?? 0
            if pts < latest - 1.5 / (rate > 0 ? rate : 24) { return false }
        }
        return abs(pts - latest) < abs(displayedPTS - latest)
    }
}
