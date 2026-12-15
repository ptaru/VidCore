import Foundation

/// Two reconstruction lanes. Speculation/bulk may occupy only one lane;
/// adjacent demand retains a lane. Queued bulk work ages after eight grants.
public actor MKVRefillScheduler {
    private struct Waiting {
        let key: String
        var priority: Int
        let enqueued: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiting: [Waiting] = []
    private var active: [String: Int] = [:]
    private var grants: UInt64 = 0
    private var stopped = false
    private var promotions: [String: Int] = [:]

    public init() {}
    public func acquire(key: String, priority: Int) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled, !stopped else { continuation.resume(throwing: CancellationError()); return }
                waiting.append(Waiting(key: key, priority: min(priority, promotions[key] ?? priority), enqueued: grants, continuation: continuation))
                drain()
            }
        }, onCancel: { Task { await self.cancel(key: key) } })
        if Task.isCancelled { release(key: key); throw CancellationError() }
    }
    public func promote(key: String, priority: Int = 0) {
        promotions[key] = min(priority, promotions[key] ?? priority)
        if let index = waiting.firstIndex(where: { $0.key == key }) { waiting[index].priority = min(priority, waiting[index].priority) }
        if let old = active[key] { active[key] = min(old, priority) }
        drain()
    }
    public func release(key: String) { active.removeValue(forKey: key); promotions.removeValue(forKey: key); drain() }
    /// Pause at a safe parser checkpoint with private state retained by the job.
    public func checkpoint(key: String) async throws {
        guard let priority = active.removeValue(forKey: key) else { throw CancellationError() }
        drain()
        await Task.yield()
        try await acquire(key: key, priority: priority)
    }
    public func state() -> (active: Set<String>, queued: Set<String>) {
        (Set(active.keys), Set(waiting.map(\.key)))
    }
    private func cancel(key: String) {
        if let index = waiting.firstIndex(where: { $0.key == key }) { waiting.remove(at: index).continuation.resume(throwing: CancellationError()) }
    }
    public func stop() {
        stopped = true
        let cancelled = waiting; waiting.removeAll()
        for job in cancelled { job.continuation.resume(throwing: CancellationError()) }
    }
    private func drain() {
        while !stopped, active.count < 2 {
            let candidates = waiting.indices.filter { waiting[$0].priority == 0 || !active.values.contains(where: { $0 > 0 }) }
            guard let index = candidates.min(by: {
                let left = waiting[$0], right = waiting[$1]
                let lp = left.priority == 1 && grants - left.enqueued >= 8 ? 0 : left.priority
                let rp = right.priority == 1 && grants - right.enqueued >= 8 ? 0 : right.priority
                return lp == rp ? left.enqueued < right.enqueued : lp < rp
            }) else { return }
            let job = waiting.remove(at: index)
            active[job.key] = job.priority; grants &+= 1
            job.continuation.resume()
        }
    }
}
