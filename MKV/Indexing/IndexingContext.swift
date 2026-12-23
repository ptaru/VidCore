import Foundation
import MediaReaderCore

public enum IndexingIntent: Hashable, Sendable {
    case header
    case metadataRangeProbe(Range<Int64>, trackIndex: Int?)
    case canonicalRangeProbe(Range<Int64>, trackIndex: Int?)

    public var rangeScope: (range: Range<Int64>, trackIndex: Int?)? {
        switch self {
        case let .metadataRangeProbe(range, trackIndex),
             let .canonicalRangeProbe(range, trackIndex):
            return (range, trackIndex)
        case .header:
            return nil
        }
    }
}

public enum IndexingPhase: Hashable, Sendable {
    case headerParsed
    case tracksParsed
    case clusterRangeIndexed(Range<Int64>)
    case readyForPlayback
    case complete
}

// The lock protects every read and write of the cancellation state.
public final class IndexingCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var observers: [UUID: @Sendable () -> Void] = [:]

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        let callbacks = Array(observers.values)
        observers.removeAll()
        lock.unlock()
        for callback in callbacks { callback() }
    }

    func observeCancellation(_ callback: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        if cancelled { lock.unlock(); callback() }
        else { observers[id] = callback; lock.unlock() }
        return id
    }

    func removeCancellationObserver(_ id: UUID) {
        lock.lock(); observers.removeValue(forKey: id); lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Coalesced request admission priority shared across parser stages; promotion changes scheduling only, never
/// cancellation or evidence.
public final class IndexingWorkPriority: @unchecked Sendable {
    private let lock = NSLock()
    private var priority: Int
    private var pools: [ObjectIdentifier: EBMLBlockingWorkerPool] = [:]
    public init(priority: Int) { self.priority = max(0, priority) }
    var isDemand: Bool { lock.lock(); defer { lock.unlock() }; return priority == 0 }
    func observe(_ pool: EBMLBlockingWorkerPool) {
        lock.lock(); pools[ObjectIdentifier(pool)] = pool; lock.unlock()
    }
    public func promote(to priority: Int) {
        lock.lock()
        let next = min(self.priority, max(0, priority))
        guard next < self.priority else { lock.unlock(); return }
        self.priority = next
        let pools = Array(pools.values)
        lock.unlock()
        Task { for pool in pools { await pool.priorityChanged() } }
    }
}

public struct IndexingContext: Sendable {
    public let requestID: UUID
    public let intent: IndexingIntent
    public let timeoutSeconds: TimeInterval
    public let cancellationToken: IndexingCancellationToken
    public let operationID: String?
    public let workPriority: IndexingWorkPriority
    public let reconstructionCheckpoint: @Sendable () async throws -> Void
    public let emitPhase: @Sendable (IndexingPhase) -> Void

    public init(
        requestID: UUID = UUID(),
        intent: IndexingIntent,
        timeoutSeconds: TimeInterval = 10.0,
        cancellationToken: IndexingCancellationToken = IndexingCancellationToken(),
        operationID: String? = nil,
        workPriority: IndexingWorkPriority? = nil,
        reconstructionCheckpoint: @escaping @Sendable () async throws -> Void = {},
        emitPhase: @escaping @Sendable (IndexingPhase) -> Void = { _ in }
    ) {
        self.requestID = requestID
        self.intent = intent
        self.timeoutSeconds = timeoutSeconds
        self.cancellationToken = cancellationToken
        self.operationID = operationID
        self.workPriority = workPriority ?? IndexingWorkPriority(priority: 0)
        self.reconstructionCheckpoint = reconstructionCheckpoint
        self.emitPhase = emitPhase
    }

    public func checkCancellation() throws {
        if cancellationToken.isCancelled || Task.isCancelled {
            MKVIndexingLog.emit(
                .cancellationObserved(requestID: requestID.uuidString, intent: intent)
            )
            throw MKVProviderError.cancelled
        }
    }
}

extension IndexingContext: MediaReadContext {
    public func observeCancellation(_ callback: @escaping @Sendable () -> Void) -> UUID {
        cancellationToken.observeCancellation(callback)
    }

    public func removeCancellationObserver(_ id: UUID) {
        cancellationToken.removeCancellationObserver(id)
    }
}
