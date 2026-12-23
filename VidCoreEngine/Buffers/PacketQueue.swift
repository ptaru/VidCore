import Foundation

public actor PacketQueue {
    private var packets: [FFmpegDemuxerPacket] = []
    private var headIndex: Int = 0
    public nonisolated let maxSize: Int
    private var waitingConsumers: [(UUID, CheckedContinuation<FFmpegDemuxerPacket?, Never>)] = []
    private var waitingProducers: [(UUID, CheckedContinuation<Void, Never>)] = []
    private var isClosed = false
    private var isSuspended = false

    public init(maxSize: Int = 15) {
        self.maxSize = maxSize
    }

    private func dequeuePacket() -> FFmpegDemuxerPacket? {
        guard headIndex < packets.count else { return nil }
        let packet = packets[headIndex]
        headIndex += 1
        if headIndex == packets.count {
            packets.removeAll(keepingCapacity: true)
            headIndex = 0
        } else if headIndex >= 64 && headIndex * 2 >= packets.count {
            packets.removeFirst(headIndex)
            headIndex = 0
        }
        return packet
    }

    private func wakeProducers(upTo limit: Int = 1) {
        var woken = 0
        while woken < limit && !waitingProducers.isEmpty {
            let (_, producer) = waitingProducers.removeFirst()
            producer.resume()
            woken += 1
        }
    }

    public func push(_ packet: FFmpegDemuxerPacket) async {
        guard !isClosed && !isSuspended else { return }

        while count >= maxSize && !isClosed && !isSuspended && !Task.isCancelled {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waitingProducers.append((waiterID, continuation))
                }
            } onCancel: {
                Task { await self.cancelProducer(waiterID) }
            }
        }

        guard !isClosed && !isSuspended && !Task.isCancelled else { return }

        if !waitingConsumers.isEmpty {
            let (_, consumer) = waitingConsumers.removeFirst()
            consumer.resume(returning: packet)
        } else {
            packets.append(packet)
        }
    }

    /// Returns any packets that were not enqueued because the queue was closed, suspended, or the task was cancelled.
    @discardableResult
    public func pushBatch(_ batch: [FFmpegDemuxerPacket]) async -> [FFmpegDemuxerPacket] {
        for (index, packet) in batch.enumerated() {
            guard !isClosed && !isSuspended && !Task.isCancelled else {
                return Array(batch[index...])
            }
            while count >= maxSize && !isClosed && !isSuspended && !Task.isCancelled {
                let waiterID = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        waitingProducers.append((waiterID, continuation))
                    }
                } onCancel: {
                    Task { await self.cancelProducer(waiterID) }
                }
            }
            guard !isClosed && !isSuspended && !Task.isCancelled else {
                return Array(batch[index...])
            }

            if !waitingConsumers.isEmpty {
                let (_, consumer) = waitingConsumers.removeFirst()
                consumer.resume(returning: packet)
            } else {
                packets.append(packet)
            }
        }
        return []
    }

    /// Single demux producer must finish the read before quiescing; suspension may exceed the limit
    /// by one batch (at most 32 packets), kept by buffered seek and reset by decoder seek.
    func pushDemuxBatch(_ batch: [FFmpegDemuxerPacket]) async {
        let suffix = await pushBatch(batch)
        guard !suffix.isEmpty, !isClosed, !Task.isCancelled else { return }
        packets.append(contentsOf: suffix)
    }

    /// Returns `nil` if closed, suspended or cancelled.
    public func pop() async -> FFmpegDemuxerPacket? {
        if let packet = dequeuePacket() {
            wakeProducers()
            return packet
        }

        if isClosed || isSuspended || Task.isCancelled {
            return nil
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waitingConsumers.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelConsumer(waiterID) }
        }
    }

    public func popBatch(maxCount: Int) async -> [FFmpegDemuxerPacket] {
        guard maxCount > 0 else { return [] }

        if !isEmpty {
            var batch: [FFmpegDemuxerPacket] = []
            batch.reserveCapacity(min(maxCount, count))
            while batch.count < maxCount, let packet = dequeuePacket() {
                batch.append(packet)
            }
            wakeProducers(upTo: batch.count)
            return batch
        }

        if isClosed || isSuspended || Task.isCancelled {
            return []
        }

        let waiterID = UUID()
        let firstPacket = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waitingConsumers.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelConsumer(waiterID) }
        }

        guard let firstPacket else { return [] }
        var batch = [firstPacket]
        var extraCount = 0
        while batch.count < maxCount, let packet = dequeuePacket() {
            batch.append(packet)
            extraCount += 1
        }
        if extraCount > 0 {
            wakeProducers(upTo: extraCount)
        }
        return batch
    }

    public func close() {
        isClosed = true
        wakeConsumersAndProducers()
    }

    public func reset() {
        packets.removeAll()
        headIndex = 0
        isClosed = false
        isSuspended = false
        wakeConsumersAndProducers()
        wakeResumers()
    }

    private var waitingResumers: [(UUID, CheckedContinuation<Void, Never>)] = []

    /// Waiting operations will return immediately with `nil`.
    public func suspend() {
        isSuspended = true
        wakeConsumersAndProducers()
    }

    public func resume() {
        isSuspended = false
        wakeResumers()
    }

    private func wakeConsumersAndProducers() {
        for (_, consumer) in waitingConsumers {
            consumer.resume(returning: nil)
        }
        waitingConsumers.removeAll()

        for (_, producer) in waitingProducers {
            producer.resume()
        }
        waitingProducers.removeAll()
    }

    private func wakeResumers() {
        for (_, resumer) in waitingResumers {
            resumer.resume()
        }
        waitingResumers.removeAll()
    }

    public func waitUntilResumed() async {
        // EOF closes the producer. A paused consumer still needs to wait before draining.
        guard isSuspended, !Task.isCancelled else { return }

        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !isSuspended || Task.isCancelled {
                    continuation.resume()
                } else {
                    waitingResumers.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelResumer(waiterID) }
        }
    }

    public var suspended: Bool {
        isSuspended
    }

    public var count: Int {
        packets.count - headIndex
    }

    public var isClosedQueue: Bool {
        isClosed
    }

    public var isEmpty: Bool {
        headIndex >= packets.count
    }

    public var firstPresentationTime: Double? {
        for index in headIndex..<packets.count {
            let pts = packets[index].presentationTime
            if pts.isFinite { return pts }
        }
        return nil
    }

    public var lastPresentationTime: Double? {
        var index = packets.count - 1
        while index >= headIndex {
            let pts = packets[index].presentationTime
            if pts.isFinite { return pts }
            index -= 1
        }
        return nil
    }

    public func popAll() -> [FFmpegDemuxerPacket] {
        guard headIndex < packets.count else { return [] }
        let remaining = Array(packets[headIndex...])
        packets.removeAll(keepingCapacity: true)
        headIndex = 0
        wakeProducers(upTo: remaining.count)
        return remaining
    }

    public func prepend(_ batch: [FFmpegDemuxerPacket]) {
        guard !batch.isEmpty else { return }
        if headIndex >= packets.count {
            packets = batch
            headIndex = 0
        } else if headIndex >= batch.count {
            let start = headIndex - batch.count
            packets.replaceSubrange(start..<headIndex, with: batch)
            headIndex = start
        } else {
            let remaining = Array(packets[headIndex...])
            packets = batch + remaining
            headIndex = 0
        }
    }

    public func dropPackets(while predicate: (FFmpegDemuxerPacket) -> Bool) {
        var dropped = 0
        while headIndex < packets.count, predicate(packets[headIndex]) {
            headIndex += 1
            dropped += 1
        }
        if headIndex == packets.count {
            packets.removeAll(keepingCapacity: true)
            headIndex = 0
        } else if headIndex >= 64 && headIndex * 2 >= packets.count {
            packets.removeFirst(headIndex)
            headIndex = 0
        }
        if dropped > 0 {
            wakeProducers(upTo: dropped)
        }
    }

    private func cancelProducer(_ id: UUID) {
        if let index = waitingProducers.firstIndex(where: { $0.0 == id }) {
            let (_, producer) = waitingProducers.remove(at: index)
            producer.resume()
        }
    }

    private func cancelConsumer(_ id: UUID) {
        if let index = waitingConsumers.firstIndex(where: { $0.0 == id }) {
            let (_, consumer) = waitingConsumers.remove(at: index)
            consumer.resume(returning: nil)
        }
    }

    private func cancelResumer(_ id: UUID) {
        if let index = waitingResumers.firstIndex(where: { $0.0 == id }) {
            let (_, resumer) = waitingResumers.remove(at: index)
            resumer.resume()
        }
    }
}
