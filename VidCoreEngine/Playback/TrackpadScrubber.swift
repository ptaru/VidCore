#if canImport(AppKit)
import AppKit
#endif
import Foundation
import QuartzCore
import Observation

@MainActor
@Observable
public final class TrackpadScrubber {
    public private(set) var position: Double?
    public private(set) var isTracking = false

    @ObservationIgnored private var ownsMomentum = false
    @ObservationIgnored private var lastTimestamp: TimeInterval?
    @ObservationIgnored private var commitTask: Task<Void, Never>?
    @ObservationIgnored private var statisticsSpeed = 0.0
    @ObservationIgnored private var statisticsUpdated: TimeInterval = 0
    /// Smoothed touch speed in points per second, for acceleration.
    @ObservationIgnored private var pointerSpeed = 0.0

    @ObservationIgnored private var flingLink: DisplayLink?
    @ObservationIgnored private var fling: SurfaceFling?
    /// The glide a touch caught, which a flick the same way adds to.
    @ObservationIgnored private var caught: (remaining: Double, at: TimeInterval)?
    /// Touch on a glide lets it run until the finger moves (so a repeated flick never freezes); a still touch stops it.
    @ObservationIgnored private var catchDeadline: TimeInterval?
    public var isCoasting: Bool { flingLink != nil }

    isolated deinit { flingLink?.stop() }

    /// Touching a moving preview takes over the existing seek without a commit.
    public func catchFling(at timestamp: TimeInterval) -> Bool {
        guard isTracking, flingLink != nil, catchDeadline == nil else { return false }
        catchDeadline = timestamp + 0.05
        lastTimestamp = timestamp
        pointerSpeed = 0
        return true
    }

    private func takeOverFling() {
        guard catchDeadline != nil else { return }
        catchDeadline = nil
        flingLink?.stop()
        flingLink = nil
        caught = fling.map { ($0.remaining, CACurrentMediaTime()) }
        fling = nil
    }

    public func release(
        velocity: Double, for player: MediaPlayer, display: DisplayLinkSource? = nil,
        didCommit: @escaping @MainActor () -> Void = {}
    ) {
        takeOverFling()
        guard isTracking, flingLink == nil else { return }
        let now = CACurrentMediaTime()
        let carried = caught.flatMap { now - $0.at < 1 ? $0.remaining : nil } ?? 0
        caught = nil
        guard velocity.isFinite, abs(velocity) >= 180,
            var fling = SurfaceFling(rate: velocity / 100, carrying: carried)
        else {
            finish(for: player, didCommit: didCommit)
            return
        }
        let generation = player.scrubGeneration
        lastTimestamp = now
        var previous = now
        self.fling = fling
        let link = DisplayLink { [weak self, weak player] in
            guard let self else { return }
            guard let player, player.scrubGeneration == generation, player.isScrubbing,
                let position else {
                clear()
                return
            }
            let now = CACurrentMediaTime()
            if let catchDeadline, now >= catchDeadline {
                takeOverFling()
                return
            }
            let elapsed = now - previous
            previous = now
            let offset = fling.advance(by: elapsed, limit: Self.speedLimit)
            self.fling = fling
            if catchDeadline == nil { lastTimestamp = now }
            move(by: offset, elapsed: elapsed, to: player)
            if fling.isFinished || self.position == position {
                // A finger already down keeps the scrub; it commits on lift.
                if catchDeadline != nil { takeOverFling() } else { finish(for: player, didCommit: didCommit) }
            }
        }
        flingLink = link
        link.setSource(display)
        link.start()
    }

    public init() {}

    @discardableResult
    public func begin(
        for player: MediaPlayer,
        timestamp: TimeInterval? = nil,
        canBegin: () -> Bool = { true },
        willBegin: () -> Void = {}
    ) -> Bool {
        let duration = player.duration
        guard duration.isFinite, duration > 0, !isTracking, position == nil,
            !player.isScrubbing, !player.isSwitchingVideoTrack,
            [.ready, .playing, .paused, .finished, .scrubbing].contains(player.state),
            canBegin()
        else { return false }

        willBegin()
        // Controls refresh up to 100 ms, so clock can lag picture; start inside visible frame so equal moves
        // cross as many frames.
        var origin = player.currentTime
        if player.state == .playing, let visible = player.renderer?.thumbnailFrame {
            let fps = player.videoInfo?.frameRate ?? 0
            let step = fps.isFinite && fps > 0 ? 1 / fps : 0
            origin = player.clampedScrubTime(visible.presentationTime + step / 2) ?? origin
        }
        player.startScrub()
        position = origin
        isTracking = true
        lastTimestamp = timestamp
        pointerSpeed = 0
        return true
    }

    /// Advances an active scrub by a horizontal distance in points (positive moves forward).
    public func scrub(by delta: Double, timestamp: TimeInterval, for player: MediaPlayer) {
        guard isTracking else { return }
        let duration = player.duration
        guard duration.isFinite, duration > 0 else { return }
        #if os(iOS)
        takeOverFling()
        apply(delta: delta, timestamp: timestamp, to: player, accelerated: true)
        #else
        apply(delta: delta, timestamp: timestamp, to: player)
        #endif
        commitTask?.cancel()
        commitTask = nil
    }

    #if os(iOS)
    /// Advances a scroll scrub by horizontal points; system scroll deltas already carry acceleration.
    public func scrubScroll(by delta: Double, timestamp: TimeInterval, for player: MediaPlayer) {
        guard isTracking else { return }
        let duration = player.duration
        guard duration.isFinite, duration > 0 else { return }
        takeOverFling()
        apply(delta: delta, timestamp: timestamp, to: player, accelerated: false)
        commitTask?.cancel()
        commitTask = nil
    }
    #endif

    #if canImport(AppKit)
    public func handle(
        _ event: NSEvent, player: MediaPlayer,
        canBegin: () -> Bool, willBegin: () -> Void = {},
        didCommit: @escaping @MainActor () -> Void = {}
    ) -> Bool {
        let duration = player.duration
        guard duration.isFinite, duration > 0, event.hasPreciseScrollingDeltas else { return false }

        let delta = event.scrollingDeltaX
        let phase = event.phase
        let momentum = event.momentumPhase
        // The glide replaces system momentum (which stops when fingers touch); swallow momentum after an owned gesture.
        if !momentum.isEmpty {
            let handled = ownsMomentum
            if momentum.contains(.ended) || momentum.contains(.cancelled) { ownsMomentum = false }
            return handled
        }
        if phase.contains(.mayBegin) || phase.contains(.began) {
            ownsMomentum = false
            // Fingers on a gliding picture take it over, as a touch does on iOS.
            if catchFling(at: CACurrentMediaTime()) { ownsMomentum = true }
        }

        if !isTracking {
            guard abs(delta) > abs(event.scrollingDeltaY),
                begin(for: player, canBegin: canBegin, willBegin: willBegin)
            else { return false }
        }
        guard position != nil else { return false }

        commitTask?.cancel()
        commitTask = nil
        if delta != 0 {
            ownsMomentum = true
            takeOverFling()
            let direction = event.isDirectionInvertedFromDevice ? 1.0 : -1.0
            apply(delta: direction * delta, timestamp: event.timestamp, to: player)
        }

        if phase.contains(.ended) {
            // Fingers that stopped before lifting leave no glide.
            let moving = lastTimestamp.map { event.timestamp - $0 < 0.05 } ?? false
            release(
                velocity: moving ? pointerSpeed : 0, for: player,
                display: event.window, didCommit: didCommit
            )
        } else if phase.contains(.cancelled) {
            finish(for: player, didCommit: didCommit)
        } else if phase.isEmpty {
            // Precise deltas without phases have no lift to wait for.
            scheduleCommit(for: player, delay: .milliseconds(250), didCommit: didCommit)
        }
        return true
    }
    #endif

    /// Film seconds per second that drags, flicks and momentum are limited to.
    static let speedLimit = 4.0

    // 100 pt/s drives normal playback.
    static func displacement(points: Double, elapsed: TimeInterval, limit: Double) -> Double {
        let limit = limit * min(max(elapsed, 1.0 / 240), 1.0 / 20)
        return min(max(points / 100, -limit), limit)
    }

    /// Touch acceleration: 100 pt/film-s low speed, more above 150 pt/s; macOS deltas already accelerated.
    static func gain(pointsPerSecond speed: Double) -> Double {
        1 + max(0, abs(speed) - 150) / 450
    }

    private func apply(
        delta: Double, timestamp: TimeInterval, to player: MediaPlayer, accelerated: Bool = false
    ) {
        guard position != nil, delta != 0 else { return }
        let elapsed = lastTimestamp.map { timestamp - $0 } ?? 1.0 / 60
        lastTimestamp = timestamp
        let dt = min(max(elapsed, 1.0 / 240), 0.1)
        let speed = delta / dt
        // A reversal or pause restarts the estimate.
        let weight = pointerSpeed * speed <= 0 || elapsed > 0.07 ? 1 : 1 - exp(-dt / 0.032)
        pointerSpeed += weight * (speed - pointerSpeed)
        let points = accelerated ? delta * Self.gain(pointsPerSecond: pointerSpeed) : delta
        let offset = Self.displacement(points: points, elapsed: elapsed, limit: Self.speedLimit)
        move(by: offset, elapsed: elapsed, to: player)
    }

    private func move(by offset: Double, elapsed: TimeInterval, to player: MediaPlayer) {
        guard let position, offset != 0 else { return }
        let range = player.playbackRange
        let target = min(max(range.lowerBound, position + offset), range.upperBound)
        self.position = target
        player.scrub(to: target)
        publishStatistics(speed: (target - position) / max(elapsed, 1.0 / 240), for: player)
    }

    private func publishStatistics(speed: Double, for player: MediaPlayer) {
        guard player.isDebugOverlayVisible else { return }
        statisticsSpeed += 0.15 * (speed - statisticsSpeed)
        let now = ProcessInfo.processInfo.systemUptime
        guard now - statisticsUpdated >= 0.1 else { return }
        statisticsUpdated = now
        player.debugStats.surfaceScrub = SurfaceScrubStatistics(speed: statisticsSpeed, glide: fling?.remaining)
    }

    public func finish(for player: MediaPlayer, didCommit: @escaping @MainActor () -> Void = {}) {
        ownsMomentum = false
        guard isTracking else { return }
        commitTask?.cancel()
        resetTracking()
        scheduleCommit(for: player, delay: .zero, didCommit: didCommit)
    }

    /// Lets a slider drag take over the scrub session.
    public func clear() {
        commitTask?.cancel()
        commitTask = nil
        resetTracking()
        position = nil
    }

    private func scheduleCommit(
        for player: MediaPlayer, delay: Duration, didCommit: @escaping @MainActor () -> Void
    ) {
        let generation = player.scrubGeneration
        commitTask = Task { [weak self, weak player] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, let player else { return }
            resetTracking()
            if player.scrubGeneration == generation { await player.endScrub() }
            guard !Task.isCancelled else { return }
            // Keep the final gesture position visible until the seek has landed.
            position = nil
            commitTask = nil
            didCommit()
        }
    }

    private func resetTracking() {
        flingLink?.stop()
        flingLink = nil
        fling = nil
        catchDeadline = nil
        isTracking = false
        lastTimestamp = nil
    }
}

/// Momentum glide as film distance left; same-way flicks add to a cap, cruise at speed limit then decay exponentially;
/// exact integration makes 60 and 120 Hz displays travel the same distance.
struct SurfaceFling {
    /// Signed film seconds still to travel.
    private(set) var remaining: Double
    static let decay = 0.5
    /// Film seconds a flick travels per film second per second of release speed.
    static let reach = 0.3
    static let maximum = 10.0

    /// - Parameter rate: signed film seconds per second at release.
    init?(rate: Double, carrying carried: Double = 0) {
        guard rate.isFinite, abs(rate) >= 0.2 else { return nil }
        // A flick the same way adds to the glide, up to the cap, so a further flick never slows it.
        let distance = rate * Self.reach + (carried * rate > 0 ? carried : 0)
        remaining = min(max(distance, -Self.maximum), Self.maximum)
    }

    /// Film seconds per second the glide would move without a speed limit.
    var rate: Double { remaining / Self.decay }
    var isFinished: Bool { abs(rate) < 0.2 }

    /// Film seconds travelled over the next `elapsed` seconds.
    mutating func advance(by elapsed: Double, limit: Double) -> Double {
        guard elapsed > 0, !isFinished else { return 0 }
        let distance = abs(remaining)
        let tail = limit * Self.decay
        let left: Double
        if distance - limit * elapsed >= tail {
            left = distance - limit * elapsed
        } else if distance <= tail {
            left = distance * exp(-elapsed / Self.decay)
        } else {
            let cruise = (distance - tail) / limit
            left = tail * exp(-(elapsed - cruise) / Self.decay)
        }
        let travel = distance - left
        remaining = remaining < 0 ? -left : left
        return remaining < 0 ? -travel : travel
    }
}
