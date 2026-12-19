import Foundation

/// Shared bounded dispatch admission: waiting jobs suspend tasks rather than occupying threads,
/// and bulk work leaves one worker available for demand.
actor EBMLBlockingWorkerPool {
    static let shared = EBMLBlockingWorkerPool(maximumWorkers: min(12, max(2, ProcessInfo.processInfo.activeProcessorCount)))
    @TaskLocal static var context: IndexingContext?
    @TaskLocal private static var jobCancellation: IndexingCancellationToken?
    private struct Waiting {
        let key: UUID
        let priority: IndexingWorkPriority
        let continuation: CheckedContinuation<Void, Error>
    }
    private let maximumWorkers: Int
    private var active: [UUID: IndexingWorkPriority] = [:]
    private var waiting: [Waiting] = []

    init(maximumWorkers: Int) { self.maximumWorkers = max(2, maximumWorkers) }

    func run<T: Sendable>(context: IndexingContext?, diagnosticsMode: MKVDiagnosticsMode,
                operation: @escaping @Sendable () throws -> T) async throws -> T {
        let key = UUID(), cancellation = IndexingCancellationToken()
        let priority = context?.workPriority ?? IndexingWorkPriority(priority: 0)
        priority.observe(self)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try context?.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !cancellation.isCancelled else { continuation.resume(throwing: MKVProviderError.cancelled); return }
                waiting.append(Waiting(key: key, priority: priority, continuation: continuation))
                drain()
            }
            defer { active.removeValue(forKey: key); drain() }
            let result: T = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try Self.$context.withValue(context) {
                            try Self.$jobCancellation.withValue(cancellation) {
                                try MKVIndexingLog.$mode.withValue(diagnosticsMode) {
                                    try Self.checkCancellation()
                                    let result = try operation()
                                    try Self.checkCancellation()
                                    return result
                                }
                            }
                        }
                        continuation.resume(returning: result)
                    } catch { continuation.resume(throwing: error) }
                }
            }
            guard !cancellation.isCancelled else { throw MKVProviderError.cancelled }
            try context?.checkCancellation()
            return result
        }, onCancel: {
            cancellation.cancel()
            Task { await self.cancel(key) }
        })
    }

    func state() -> (active: Int, queued: Int) { (active.count, waiting.count) }
    private func cancel(_ key: UUID) {
        if let index = waiting.firstIndex(where: { $0.key == key }) {
            waiting.remove(at: index).continuation.resume(throwing: MKVProviderError.cancelled)
        }
    }
    func priorityChanged() { drain() }
    private func drain() {
        while active.count < maximumWorkers {
            let bulkCount = active.values.filter { !$0.isDemand }.count
            guard let index = waiting.firstIndex(where: { $0.priority.isDemand }) ??
                    (bulkCount < maximumWorkers - 1 ? waiting.indices.first : nil) else { return }
            let job = waiting.remove(at: index)
            active[job.key] = job.priority
            job.continuation.resume()
        }
    }

    static func checkCancellation() throws {
        if jobCancellation?.isCancelled == true { throw MKVProviderError.cancelled }
        try context?.checkCancellation()
    }

    /// Polls only while a callback read is outstanding; deadlines keep the reader's limit and honour a shorter captured timeout.
    static func wait(_ semaphore: DispatchSemaphore, timeout: TimeInterval) throws -> DispatchTimeoutResult {
        let requested = min(timeout, context?.timeoutSeconds ?? timeout)
        let seconds = requested.isFinite ? max(0, requested) : timeout
        let deadline = DispatchTime.now() + seconds
        while true {
            try checkCancellation()
            let result = semaphore.wait(timeout: min(deadline, DispatchTime.now() + 0.05))
            if result == .success { try checkCancellation(); return result }
            if DispatchTime.now() >= deadline { return .timedOut }
        }
    }
}

final class EBMLStreamingRangeReader {
    private let byteSource: MKVByteSource?
    private let context: IndexingContext?
    private let sequentialPreference: Int
    private let rangeStart: Int64
    private let rangeEnd: Int64
    private let bufferSize: Int
    private var nextReadSize: Int
    private var adaptiveReadSize: Int
    private var slowReads = 0
    private let readClock: () -> UInt64
    private let maximumReadSize = 1024 * 1024

    private var buffer: Data = Data()
    private var bufferStart: Int64 = 0
    private var bufferEnd: Int64 = 0

    private(set) var requestedBytes: Int = 0
    private(set) var readCount = 0
    private(set) var readWaitNanoseconds: UInt64 = 0
    private(set) var absoluteOffset: Int64

    init(byteSource: MKVByteSource, start: Int64, length: Int, bufferSize: Int,
         context: IndexingContext? = nil, useSequentialPreference: Bool = true,
         readClock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.byteSource = byteSource
        self.context = context
        self.sequentialPreference = useSequentialPreference ? byteSource.preferredSequentialReadSize : 0
        self.rangeStart = start
        self.rangeEnd = start + Int64(length)
        self.bufferSize = max(1, bufferSize)
        self.nextReadSize = max(1, max(bufferSize, min(1024 * 1024, sequentialPreference)))
        self.adaptiveReadSize = self.nextReadSize
        self.readClock = readClock
        self.absoluteOffset = start
    }

    init(data: Data, start: Int64) {
        byteSource = nil
        context = nil
        sequentialPreference = 0
        rangeStart = start
        rangeEnd = start + Int64(data.count)
        bufferSize = max(1, data.count)
        nextReadSize = bufferSize
        adaptiveReadSize = bufferSize
        readClock = { DispatchTime.now().uptimeNanoseconds }
        absoluteOffset = start
        buffer = Data(data)
        bufferStart = start
        bufferEnd = rangeEnd
    }

    func seek(to offset: Int64) throws {
        guard offset >= rangeStart, offset <= rangeEnd else {
            throw MKVProviderError.invalidData("Seek out of cluster bounds")
        }
        // Sparse large packets benefit from small header reads, dense metadata from batching; cold sparse scans keep small reads.
        let distance = offset - absoluteOffset
        if distance < 0 || distance > Int64(maximumReadSize) {
            adaptiveReadSize = max(bufferSize, min(maximumReadSize, sequentialPreference))
            slowReads = 0
        }
        // Once repeated latency marks the forward scan expensive, retain batching across packet skips; seek itself issues no I/O.
        nextReadSize = adaptiveReadSize > bufferSize ? adaptiveReadSize :
            (distance >= 64 * 1024 ? min(bufferSize, 4 * 1024) : bufferSize)
        absoluteOffset = offset
    }

    func readByte() async throws -> UInt8 {
        guard absoluteOffset < rangeEnd else {
            throw MKVProviderError.invalidData("EOF")
        }
        try await ensureBuffered(at: absoluteOffset)
        let index = Int(absoluteOffset - bufferStart)
        guard index >= 0, index < buffer.count else {
            throw MKVProviderError.invalidData("Read beyond buffer bounds")
        }
        let byte = buffer[index]
        absoluteOffset += 1
        return byte
    }

    func readVINT(endingAt limit: Int64? = nil) async throws -> (value: Int64, length: Int, rawID: Int64) {
        try await ensureBuffered(at: absoluteOffset)
        let end = min(rangeEnd, limit ?? rangeEnd)
        if min(bufferEnd, end) - absoluteOffset >= 8 {
            var cursor = Int(absoluteOffset - bufferStart)
            let result = try buffer.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                try EBMLReadVINT { defer { cursor += 1 }; return bytes[cursor] }
            }
            absoluteOffset += Int64(result.length)
            return result
        }
        guard absoluteOffset < end else { throw MKVProviderError.invalidData("Truncated VINT") }
        let first = try await readByte()
        let length = first.leadingZeroBitCount + 1
        guard length <= 8, Int64(length - 1) <= end - absoluteOffset else {
            throw MKVProviderError.invalidData("Invalid or truncated VINT")
        }
        let remainder = try await readUInt(size: length - 1)
        let raw = (UInt64(first) << ((length - 1) * 8)) | remainder
        let mask = (UInt64(1) << (length * 7)) - 1
        return (Int64(raw & mask), length, Int64(raw))
    }

    func readUInt(size: Int) async throws -> UInt64 {
        guard size >= 0 else { throw MKVProviderError.invalidData("Invalid read size") }
        var value: UInt64 = 0
        var remaining = size
        while remaining > 0 {
            try await ensureBuffered(at: absoluteOffset)
            let start = Int(absoluteOffset - bufferStart)
            let count = min(remaining, Int(bufferEnd - absoluteOffset))
            buffer.withUnsafeBytes { bytes in
                for index in start..<(start + count) { value = (value << 8) | UInt64(bytes[index]) }
            }
            absoluteOffset += Int64(count)
            remaining -= count
        }
        return value
    }

    func readInt(size: Int) async throws -> Int64 {
        guard size > 0 else { return 0 }
        let unsigned = try await readUInt(size: size)
        if size >= 8 {
            return Int64(bitPattern: unsigned)
        }
        let bitWidth = size * 8
        let signBit = UInt64(1) << (bitWidth - 1)
        if (unsigned & signBit) == 0 {
            return Int64(unsigned)
        }
        return Int64(bitPattern: unsigned) - (Int64(1) << bitWidth)
    }

    func readData(size: Int) async throws -> Data {
        guard size >= 0 else {
            throw MKVProviderError.invalidData("Invalid read size")
        }
        var out = Data()
        out.reserveCapacity(size)
        var remaining = size
        while remaining > 0 {
            try await ensureBuffered(at: absoluteOffset)
            let start = Int(absoluteOffset - bufferStart)
            let count = min(remaining, Int(bufferEnd - absoluteOffset))
            buffer.withUnsafeBytes { bytes in
                out.append(contentsOf: bytes.bindMemory(to: UInt8.self)[start..<(start + count)])
            }
            absoluteOffset += Int64(count)
            remaining -= count
        }
        return out
    }

    private func ensureBuffered(at position: Int64) async throws {
        if position >= bufferStart, position < bufferEnd {
            return
        }
        try Task.checkCancellation()
        try context?.checkCancellation()
        let remaining = rangeEnd - position
        guard remaining > 0 else {
            throw MKVProviderError.invalidData("EOF")
        }
        let readLength = Int(min(Int64(nextReadSize), remaining))

        guard let byteSource else { throw MKVProviderError.invalidData("Read outside resident cluster") }
        requestedBytes += readLength
        readCount += 1
        let readStarted = readClock()
        let fetched = try await byteSource.readData(length: readLength, from: position, context: context)
        let readFinished = readClock()
        let elapsed = readFinished >= readStarted ? readFinished - readStarted : 0
        if byteSource.diagnosticsMode == .detailed { readWaitNanoseconds &+= elapsed }
        // Latency feedback runs in every mode (detailed telemetry stays opt-in); grow only after two expensive misses.
        if elapsed >= 2_000_000 {
            slowReads += 1
            if slowReads >= 2 {
                adaptiveReadSize = min(maximumReadSize, min(maximumReadSize, max(bufferSize, adaptiveReadSize)) * 4)
                slowReads = 0
            }
        } else {
            slowReads = 0
        }
        nextReadSize = adaptiveReadSize
        buffer = fetched
        bufferStart = position
        bufferEnd = position + Int64(fetched.count)
    }
}

struct EBMLDataReader: EBMLVINTReading {
    let data: Data
    var offset: Int = 0

    mutating func readVINTByte() throws -> UInt8 {
        guard offset < data.count else {
            throw MKVProviderError.invalidData("Unexpected EOF reading VINT")
        }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func readUInt(size: Int) throws -> UInt64 {
        guard size >= 0, offset + size <= data.count else {
            throw MKVProviderError.invalidData("Short read")
        }
        var value: UInt64 = 0
        for index in 0..<size {
            value = (value << 8) | UInt64(data[offset + index])
        }
        offset += size
        return value
    }

    mutating func readData(size: Int) throws -> Data {
        guard size >= 0, offset + size <= data.count else {
            throw MKVProviderError.invalidData("Short read")
        }
        let out = data.subdata(in: offset..<(offset + size))
        offset += size
        return out
    }

    mutating func seek(to newOffset: Int) {
        offset = min(max(0, newOffset), data.count)
    }
}

// MARK: - Pipelined chunked reader

/// Sendable: the parsing thread owns `offset` and the active chunk; byte-source callbacks touch
/// only the shared chunk cache and pending request identities, under `lock`.
final class EBMLReader: EBMLVINTReading, @unchecked Sendable {
    let byteSource: MKVByteSource
    var offset: Int64 = 0
    let fileSize: Int64

    private let chunkSize = 4 * 1024
    private let retainPreviousChunks = 1
    private let prefetchChunks = 3
    private var activeChunk: (start: Int64, data: Data)?
    private var preparedChunkStart: Int64?
    private var chunks: [Int64: Data] = [:]
    private var inFlight: [Int64: UInt64] = [:]
    private var requestIdentity: UInt64 = 0
    private var retentionRange: Range<Int64> = 0..<0
    private let lock = NSLock()
    private var chunkWaiters: [Int64: DispatchSemaphore] = [:]
    private let diagnosticsEnabled: Bool
    private(set) var chunkPreparationCount = 0

    /// Read-only retention view for focused diagnostics and callback regressions.
    var chunkCacheState: (cached: [Int64], pending: [Int64]) {
        lock.lock(); defer { lock.unlock() }
        return (chunks.keys.sorted(), inFlight.keys.sorted())
    }

    init(byteSource: MKVByteSource) {
        self.byteSource = byteSource
        self.fileSize = byteSource.fileLength
        self.diagnosticsEnabled = byteSource.diagnosticsMode != .minimal
    }

    func read(size: Int) throws -> Data {
        guard size >= 0 else { throw MKVProviderError.invalidData("Invalid read size") }
        guard size > 0 else { return Data() }
        if size > chunkSize {
            let data = try fetchImmediate(offset: offset, length: size, consume: true)
            activeChunk = nil
            // Large buffered payload reads do not add read-ahead at their end.
            prepareWindow(at: offset, prefetch: false)
            return data
        }
        var out = Data(); out.reserveCapacity(size)
        var remaining = size
        while remaining > 0 {
            let chunk = try bufferedChunk()
            let start = Int(offset - chunk.start)
            let count = min(remaining, chunk.data.count - start)
            chunk.data.withUnsafeBytes { bytes in
                out.append(contentsOf: bytes.bindMemory(to: UInt8.self)[start..<(start + count)])
            }
            offset += Int64(count)
            remaining -= count
        }
        return out
    }

    private func bufferedChunk() throws -> (start: Int64, data: Data) {
        guard offset >= 0, offset < fileSize else { throw MKVProviderError.invalidData("EOF") }
        if let chunk = activeChunk, offset >= chunk.start, offset - chunk.start < Int64(chunk.data.count) {
            return chunk
        }
        let start = (offset / Int64(chunkSize)) * Int64(chunkSize)
        if preparedChunkStart != start { prepareWindow(at: offset, prefetch: true) }
        let chunk = (start: start, data: try getOrFetchChunk(at: start))
        activeChunk = chunk
        return chunk
    }

    private func getOrFetchChunk(at chunkOffset: Int64) throws -> Data {
        while true {
            lock.lock()
            if let data = chunks[chunkOffset] {
                lock.unlock()
                return data
            }
            if inFlight[chunkOffset] == nil {
                requestIdentity &+= 1
                let identity = requestIdentity
                inFlight[chunkOffset] = identity
                lock.unlock()
                do {
                    let data = try fetchImmediate(offset: chunkOffset, length: chunkSize, consume: false)
                    finishRequest(at: chunkOffset, identity: identity, data: data)
                    return data
                } catch {
                    finishRequest(at: chunkOffset, identity: identity, data: nil)
                    throw error
                }
            }
            let arrival = DispatchSemaphore(value: 0)
            chunkWaiters[chunkOffset] = arrival
            lock.unlock()
            defer {
                lock.lock()
                if chunkWaiters[chunkOffset] === arrival { chunkWaiters.removeValue(forKey: chunkOffset) }
                lock.unlock()
            }
            let waitResult = try EBMLBlockingWorkerPool.wait(arrival, timeout: 5.0)
            if waitResult == .timedOut { throw MKVProviderError.invalidData("Read timeout") }

        }
    }

    /// Eviction and all prefetch reservations share one lock. Byte-source calls
    /// occur afterward because a source may invoke its completion synchronously.
    private func prepareWindow(at position: Int64, prefetch: Bool) {
        if diagnosticsEnabled { chunkPreparationCount += 1 }
        let start = (position / Int64(chunkSize)) * Int64(chunkSize)
        let lower = max(0, start - Int64(retainPreviousChunks * chunkSize))
        let upper = position < fileSize ? start + min(Int64((prefetchChunks + 1) * chunkSize), fileSize - start) : lower
        var requests: [(offset: Int64, length: Int, identity: UInt64)] = []
        lock.lock()
        let nextRange = lower..<upper
        if retentionRange != nextRange {
            retentionRange = nextRange
            for key in chunks.keys where !nextRange.contains(key) { chunks.removeValue(forKey: key) }
            for key in inFlight.keys where !nextRange.contains(key) { inFlight.removeValue(forKey: key) }
        }
        if prefetch, position < fileSize {
            for i in 1...prefetchChunks {
                let distance = Int64(i * chunkSize)
                guard distance < fileSize - start else { break }
                let nextOffset = start + distance
                guard chunks[nextOffset] == nil, inFlight[nextOffset] == nil else { continue }
                requestIdentity &+= 1
                inFlight[nextOffset] = requestIdentity
                requests.append((nextOffset, Int(min(Int64(chunkSize), fileSize - nextOffset)), requestIdentity))
            }
        }
        lock.unlock()
        preparedChunkStart = prefetch && position < fileSize ? start : nil
        // Merge adjacent reservations into one source call. Keep each chunk's
        // identity so a late batch cannot overwrite a newer seek's ownership.
        var index = 0
        while index < requests.count {
            let first = index
            var length = requests[index].length
            index += 1
            while index < requests.count,
                  requests[index].offset == requests[first].offset + Int64(length) {
                length += requests[index].length
                index += 1
            }
            let batch = Array(requests[first..<index])
            let start = batch[0].offset
            let expectedLength = length
            byteSource.read(length: expectedLength, from: start) { [weak self] data, error in
                let valid = error == nil && data?.count == expectedLength
                for request in batch {
                    let lower = Int(request.offset - start)
                    let chunk = valid ? data?.subdata(in: lower..<(lower + request.length)) : nil
                    self?.finishRequest(at: request.offset, identity: request.identity, data: chunk)
                }
            }
        }
    }

    private func finishRequest(at chunkOffset: Int64, identity: UInt64, data: Data?) {
        lock.lock()
        var waiter: DispatchSemaphore?
        // Only the matching reservation may complete a demanded wait; background prefetch must not credit unrelated reads.
        if inFlight[chunkOffset] == identity {
            if let data, retentionRange.contains(chunkOffset) { chunks[chunkOffset] = data }
            inFlight.removeValue(forKey: chunkOffset)
            waiter = chunkWaiters.removeValue(forKey: chunkOffset)
        }
        lock.unlock()
        waiter?.signal()
    }

    private func fetchImmediate(offset: Int64, length: Int, consume: Bool) throws -> Data {
        let actualLen = min(Int64(length), fileSize - offset)
        guard actualLen > 0 else { throw MKVProviderError.invalidData("EOF") }
        /// Sendable: callback writes before signalling; reader reads only after wait succeeds and abandons state on timeout.
        final class ReadState: @unchecked Sendable {
            let semaphore = DispatchSemaphore(value: 0)
            var data: Data?
            var error: Error?
        }
        let state = ReadState()
        byteSource.read(length: Int(actualLen), from: offset) { data, error in
            state.data = data
            state.error = error
            state.semaphore.signal()
        }
        let waitResult = try EBMLBlockingWorkerPool.wait(state.semaphore, timeout: 10.0)
        if waitResult == .timedOut {
            throw MKVProviderError.invalidData("Read timeout at offset \(offset), length \(actualLen)")
        }
        if let error = state.error { throw error }
        guard let d = state.data, d.count == Int(actualLen) else { throw MKVProviderError.invalidData("Short read") }
        if consume { self.offset += Int64(d.count) }
        return d
    }

    func seek(to: Int64) {
        offset = min(max(0, to), fileSize)
        activeChunk = nil
        // Metadata parsers seek repeatedly while skipping payloads; evict immediately but prefetch only if consumed.
        prepareWindow(at: offset, prefetch: false)
    }

    func readVINTByte() throws -> UInt8 { try readByte() }

    func readUInt(size: Int) throws -> UInt64 {
        guard size >= 0 else { throw MKVProviderError.invalidData("Invalid read size") }
        var value: UInt64 = 0
        var remaining = size
        while remaining > 0 {
            let chunk = try bufferedChunk()
            let start = Int(offset - chunk.start)
            let count = min(remaining, chunk.data.count - start)
            chunk.data.withUnsafeBytes { bytes in
                for index in start..<(start + count) { value = (value << 8) | UInt64(bytes[index]) }
            }
            offset += Int64(count)
            remaining -= count
        }
        return value
    }

    func readFloat(size: Int) throws -> Double {
        guard size >= 0, offset <= fileSize - Int64(size) else {
            throw MKVProviderError.invalidData("Invalid float read size")
        }
        if size == 4 {
            let val = try UInt32(readUInt(size: 4))
            return Double(Float32(bitPattern: val))
        } else if size == 8 {
            let val = try readUInt(size: 8)
            return Float64(bitPattern: val)
        }
        if size > 0 {
            seek(to: offset + Int64(size))
        }
        return 0
    }

    private func readByte() throws -> UInt8 {
        let chunk = try bufferedChunk()
        let index = Int(offset - chunk.start)
        let byte = chunk.data[chunk.data.startIndex + index]
        offset += 1
        return byte
    }
}
