import Foundation

/// Fixed-source byte cache shared by parser jobs. Reads schedule only their containing blocks
/// (never seeks), coalesce pending blocks, and complete each consumer exactly once.
public final class MKVBufferedByteSource: MKVByteSource, @unchecked Sendable {
    private typealias Completion = @Sendable (Data?, Error?) -> Void
    private struct Entry {
        let data: Data
        var older: Int64?
        var newer: Int64?
    }
    private let base: MKVByteSource
    private let lock = NSLock()
    private let blockSize: Int
    private let maximumBytes: Int
    private let maximumReadSize: Int
    private var cache: [Int64: Entry] = [:]
    private var pending: [Int64: [Completion]] = [:]
    private var residentBytes = 0
    private var oldest: Int64?
    private var newest: Int64?
    public let fileName: String
    public let fileLength: Int64
    public let diagnosticsMode: MKVDiagnosticsMode
    private let baseSequentialReadSize: Int
    private var adaptiveSequentialReadSize: Int
    private var slowSourceReadStreak = 0
    private var fastSourceReadStreak = 0

    public var preferredSequentialReadSize: Int {
        lock.lock(); defer { lock.unlock() }
        return adaptiveSequentialReadSize
    }

    public init(base: MKVByteSource, blockSize: Int = 64 * 1024,
                maximumBytes: Int = 32 * 1024 * 1024,
                preferredSequentialReadSize: Int = 64 * 1024) {
        self.base = base
        self.blockSize = min(1024 * 1024, max(1, blockSize))
        self.maximumBytes = max(0, maximumBytes)
        self.maximumReadSize = 2 * 1024 * 1024
        let clampedSequential = min(1024 * 1024, max(0, preferredSequentialReadSize))
        self.baseSequentialReadSize = clampedSequential
        self.adaptiveSequentialReadSize = clampedSequential
        fileName = base.fileName
        fileLength = base.fileLength
        diagnosticsMode = base.diagnosticsMode
    }

    var storageState: (bytes: Int, entries: Int, pending: Int) {
        lock.lock(); defer { lock.unlock() }
        return (residentBytes, cache.count, pending.count)
    }

    private final class Assembly: @unchecked Sendable {
        private let lock = NSLock()
        private var parts: [Data?]
        private var remaining: Int
        private var error: Error?
        private let firstSkip: Int
        private let length: Int
        private let completion: Completion
        init(count: Int, firstSkip: Int, length: Int, completion: @escaping Completion) {
            parts = Array(repeating: nil, count: count); remaining = count
            self.firstSkip = firstSkip; self.length = length; self.completion = completion
        }
        func receive(_ index: Int, data: Data?, error: Error?) {
            lock.lock()
            parts[index] = data
            if self.error == nil { self.error = error }
            remaining -= 1
            guard remaining == 0 else { lock.unlock(); return }
            let parts = self.parts, failure = self.error
            lock.unlock()
            if let failure { completion(nil, failure); return }
            if parts.count == 1, let part = parts[0] {
                let lower = part.startIndex + firstSkip
                guard firstSkip + length <= part.count else {
                    completion(nil, MKVProviderError.invalidData("Short buffered block")); return
                }
                completion(Data(part[lower..<(lower + length)]), nil)
                return
            }
            var output = Data(); output.reserveCapacity(length)
            for (index, part) in parts.enumerated() {
                guard let part else { completion(nil, MKVProviderError.invalidData("Missing buffered block")); return }
                let skip = index == 0 ? firstSkip : 0
                let count = min(part.count - skip, length - output.count)
                guard count >= 0 else { completion(nil, MKVProviderError.invalidData("Short buffered block")); return }
                part.withUnsafeBytes { bytes in
                    output.append(contentsOf: bytes.bindMemory(to: UInt8.self)[skip..<(skip + count)])
                }
            }
            guard output.count == length else { completion(nil, MKVProviderError.invalidData("Short buffered read")); return }
            completion(output, nil)
        }
    }

    public func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
        guard length > 0, length <= maximumReadSize, offset >= 0, offset < fileLength,
              maximumBytes >= blockSize else {
            base.read(length: length, from: offset, completionHandler: completionHandler)
            return
        }
        let actual = Int(min(Int64(length), fileLength - offset))
        let start = offset / Int64(blockSize) * Int64(blockSize)
        let last = (offset + Int64(actual) - 1) / Int64(blockSize) * Int64(blockSize)
        // Bound assembly/pending bookkeeping even for a custom tiny block size.
        guard (last - start) / Int64(blockSize) < 64 else {
            base.read(length: length, from: offset, completionHandler: completionHandler)
            return
        }
        if start == last {
            lock.lock()
            if let entry = cache[start] {
                touch(start)
                let data = entry.data
                lock.unlock()
                let lower = data.startIndex + Int(offset - start)
                completionHandler(Data(data[lower..<(lower + actual)]), nil)
                return
            }
            lock.unlock()
        }
        let offsets = stride(from: start, through: last, by: blockSize).map { $0 }
        // Reserve a wholly missing span at once so its initiator can use the source buffer directly; others join per-block requests.
        lock.lock()
        let fullMiss = offsets.allSatisfy { cache[$0] == nil && pending[$0] == nil }
        if fullMiss { for block in offsets { pending[block] = [] } }
        lock.unlock()
        if fullMiss {
            let count = Int(last - start) + Int(min(Int64(blockSize), fileLength - last))
            let started = DispatchTime.now().uptimeNanoseconds
            base.read(length: count, from: start) { [self] data, error in
                if error == nil {
                    let finished = DispatchTime.now().uptimeNanoseconds
                    recordSourceReadLatency(finished >= started ? finished - started : 0)
                }
                let failure = finish(blocks: offsets, start: start, length: count, data: data, error: error)
                guard failure == nil, let data else { completionHandler(nil, failure); return }
                let lower = data.startIndex + Int(offset - start)
                completionHandler(Data(data[lower..<(lower + actual)]), nil)
            }
            return
        }
        let assembly = Assembly(count: offsets.count, firstSkip: Int(offset - start),
                                length: actual, completion: completionHandler)
        var cached: [(Int, Data)] = []
        var missing: [Int64] = []
        lock.lock()
        for (index, block) in offsets.enumerated() {
            if let entry = cache[block] {
                touch(block)
                cached.append((index, entry.data))
            } else {
                let callback: Completion = { data, error in assembly.receive(index, data: data, error: error) }
                if pending[block] != nil { pending[block]!.append(callback) }
                else { pending[block] = [callback]; missing.append(block) }
            }
        }
        lock.unlock()
        for (index, data) in cached { assembly.receive(index, data: data, error: nil) }
        var index = 0
        while index < missing.count {
            let first = index
            index += 1
            while index < missing.count, missing[index] - missing[index - 1] == Int64(blockSize) { index += 1 }
            let blocks = Array(missing[first..<index])
            let start = blocks[0]
            let last = blocks[blocks.count - 1]
            let count = Int(last - start) + Int(min(Int64(blockSize), fileLength - last))
            let started = DispatchTime.now().uptimeNanoseconds
            base.read(length: count, from: start) { [self] data, error in
                if error == nil {
                    let finished = DispatchTime.now().uptimeNanoseconds
                    recordSourceReadLatency(finished >= started ? finished - started : 0)
                }
                finish(blocks: blocks, start: start, length: count, data: data, error: error)
            }
        }
    }

    private func recordSourceReadLatency(_ elapsedNs: UInt64) {
        guard baseSequentialReadSize > 0, baseSequentialReadSize < 1024 * 1024 else { return }
        lock.lock()
        if elapsedNs >= 2_000_000 {
            slowSourceReadStreak += 1
            fastSourceReadStreak = 0
            if slowSourceReadStreak >= 2 {
                adaptiveSequentialReadSize = 1024 * 1024
                slowSourceReadStreak = 0
            }
        } else if elapsedNs < 1_000_000 {
            fastSourceReadStreak += 1
            slowSourceReadStreak = 0
            if fastSourceReadStreak >= 8 {
                adaptiveSequentialReadSize = baseSequentialReadSize
                fastSourceReadStreak = 0
            }
        } else {
            slowSourceReadStreak = 0
            fastSourceReadStreak = 0
        }
        lock.unlock()
    }

    @discardableResult
    private func finish(blocks: [Int64], start: Int64, length: Int, data: Data?, error: Error?) -> Error? {
        let failure = error ?? (data?.count == length ? nil : MKVProviderError.invalidData("Short buffered source read"))
        let parts: [Data?] = blocks.map { offset in
            guard failure == nil, let data else { return nil }
            let lower = data.startIndex + Int(offset - start)
            // Copy slices so a surviving block does not retain an evicted source batch.
            return data.subdata(in: lower..<min(data.endIndex, lower + blockSize))
        }
        var deliveries: [(Completion, Data?)] = []
        lock.lock()
        for (index, offset) in blocks.enumerated() {
            guard let callbacks = pending.removeValue(forKey: offset) else { continue }
            if let part = parts[index] {
                cache[offset] = Entry(data: part, older: newest, newer: nil)
                if let newest { cache[newest]?.newer = offset } else { oldest = offset }
                newest = offset
                residentBytes += part.count
            }
            for callback in callbacks { deliveries.append((callback, parts[index])) }
        }
        while residentBytes > maximumBytes {
            guard let key = oldest, let entry = cache.removeValue(forKey: key) else { break }
            oldest = entry.newer
            if let oldest { cache[oldest]?.older = nil } else { newest = nil }
            residentBytes -= entry.data.count
        }
        lock.unlock()
        for (callback, part) in deliveries { callback(part, failure) }
        return failure
    }

    /// Caller holds `lock`. Links store keys, so eviction cannot form cycles or retain removed blocks.
    private func touch(_ key: Int64) {
        guard newest != key, var entry = cache[key] else { return }
        if let older = entry.older { cache[older]?.newer = entry.newer }
        else { oldest = entry.newer }
        if let newer = entry.newer { cache[newer]?.older = entry.older }
        entry.older = newest
        entry.newer = nil
        if let newest { cache[newest]?.newer = key }
        cache[key] = entry
        newest = key
    }
}
