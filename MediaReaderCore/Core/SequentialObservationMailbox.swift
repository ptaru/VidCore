import Foundation

/// Tokens carry invalidation independently of actor delivery; no cursor is retained.
public final class SequentialObservationToken: @unchecked Sendable {
    public let id: String
    public let track: Int
    private let lock = NSLock()
    private var sequence: UInt64 = 0
    private var generation: UInt64 = 0
    private var consumed: UInt64 = 0
    private var ended = false
    public init(id: String, track: Int) { self.id = id; self.track = track }

    public func event(kind: SequentialObservationEvent.Kind = .observation, offset: Int64 = 0,
               seconds: Double = 0, direction: SeekContinuationDirection = .forward) -> SequentialObservationEvent {
        lock.lock(); defer { lock.unlock() }
        sequence += 1
        if kind != .observation { generation += 1 }
        if kind == .terminalEnd { ended = true }
        return .init(token: self, sequence: sequence, generation: generation, kind: kind, offset: offset, seconds: seconds, direction: direction)
    }
    public func consume(_ event: SequentialObservationEvent) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard event.sequence == sequence, event.generation == generation, event.sequence > consumed,
              !ended || event.kind == .terminalEnd else { return false }
        consumed = event.sequence
        return true
    }
    public func permits(generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !ended && self.generation == generation
    }
}

public struct SequentialObservationEvent: Sendable {
    public enum Kind: Sendable { case observation, end, terminalEnd }
    public let token: SequentialObservationToken
    public let sequence: UInt64
    public let generation: UInt64
    public let kind: Kind
    public let offset: Int64
    public let seconds: Double
    public let direction: SeekContinuationDirection
}

/// Synchronous ingress, one serial drainer, at most 32 pending events per track.
/// Dropping advisory events cannot affect published cursor state or memory validity.
public final class SequentialObservationMailbox: @unchecked Sendable {
    private struct Pending { let event: SequentialObservationEvent; let order: UInt64 }
    private let lock = NSLock()
    private var pending: [String: Pending] = [:]
    private var nextOrder: UInt64 = 0
    private var draining = false
    private var stopped = false
    private var task: Task<Void, Never>?
    private let deliver: @Sendable (SequentialObservationEvent) async -> Void
    public init(deliver: @escaping @Sendable (SequentialObservationEvent) async -> Void) { self.deliver = deliver }

    public func submit(_ event: SequentialObservationEvent) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        if let old = pending[event.token.id], old.event.sequence >= event.sequence { lock.unlock(); return }
        if pending[event.token.id] == nil {
            let sameTrack = pending.filter { $0.value.event.token.track == event.token.track }
            if sameTrack.count >= 32, let oldest = sameTrack.min(by: { $0.value.order < $1.value.order }) {
                pending.removeValue(forKey: oldest.key)
            }
        }
        nextOrder += 1
        pending[event.token.id] = .init(event: event, order: nextOrder)
        if !draining {
            draining = true
            task = Task { [weak self] in await self?.drain() }
        }
        lock.unlock()
    }
    private func take() -> [SequentialObservationEvent]? {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, !pending.isEmpty else {
            draining = false; task = nil
            return nil
        }
        let events = pending.values.sorted { $0.order < $1.order }.map(\.event)
        pending.removeAll(keepingCapacity: true)
        return events
    }
    private func drain() async {
        while !Task.isCancelled, let events = take() {
            for event in events {
                if Task.isCancelled { return }
                await deliver(event)
            }
        }
    }
    public func stop() {
        lock.lock()
        stopped = true; pending.removeAll()
        let oldTask = task; task = nil
        lock.unlock()
        oldTask?.cancel()
    }
    public var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return pending.count }
}
