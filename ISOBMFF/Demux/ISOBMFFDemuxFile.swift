import Foundation
import os

public enum ISOBMFFDemuxError: Error, Sendable, Equatable {
    case invalidData(String)
    case unsupported(String)
    case io(Int32)
    case interrupted
}

/// Worker-thread positional reader with 16 KB header windows (payloads fetch only what windows lack;
/// unselected tracks are not fetched beyond them).
/// Not Sendable: one serial caller owns `windows`; other threads only call abort/deadline via locked
/// `Shared`, interrupting stalled reads.
final class ISOBMFFDemuxFile {
    static let windowSize = 16 * 1024
    static let cachedWindows = 4

    let size: Int64
    let fileName: String
    private let shared: ISOBMFFDemuxReadShared
    /// Least recently used first.
    private var windows: [(offset: Int64, data: Data)] = []

    init(url: URL) throws {
        fileName = url.lastPathComponent
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw ISOBMFFDemuxError.io(errno) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw ISOBMFFDemuxError.io(code)
        }
        size = Int64(info.st_size)
        _ = fcntl(descriptor, F_RDAHEAD, 1)
        let shared = ISOBMFFDemuxReadShared(descriptor: descriptor)
        self.shared = shared
        let thread = Thread { shared.run() }
        thread.name = "ISOBMFFDemuxFile reads"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    deinit { shared.close() }

    // MARK: - Interruption

    func requestAbort() { shared.setAborted(true) }
    func clearAbort() { shared.setAborted(false) }

    /// Reads waiting longer than `seconds` from now fail as interrupted; 0 removes the bound.
    func setDeadline(seconds: Double) { shared.setDeadline(seconds: seconds) }

    func reposition(to offset: Int64) {
        guard offset >= 0, offset < size, window(containing: offset, count: 1) == nil else { return }
        shared.prefetch(offset: offset, count: windowCount(at: offset))
    }

    // MARK: - Reads

    func read(at offset: Int64, count: Int) throws -> Data {
        guard count >= 0, offset >= 0, offset + Int64(count) <= size else {
            throw ISOBMFFDemuxError.invalidData("Read past the end of the file")
        }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { try read(at: offset, into: $0) }
        return data
    }

    func readUInt(at offset: Int64, count: Int) throws -> UInt64 {
        guard count <= 8 else { throw ISOBMFFDemuxError.invalidData("Integer wider than 8 bytes") }
        return try read(at: offset, count: count).reduce(0) { $0 << 8 | UInt64($1) }
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws {
        guard buffer.count > 0 else { return }
        guard offset >= 0, offset + Int64(buffer.count) <= size else {
            throw ISOBMFFDemuxError.invalidData("Read past the end of the file")
        }
        if let cached = window(containing: offset, count: buffer.count) {
            copy(cached, from: offset, into: buffer)
            return
        }
        if buffer.count > Self.windowSize / 4 {
            // A payload: whatever a window already holds of its start, then the rest alone.
            var done = 0
            if let cached = try window(startingFor: offset) {
                done = Int(cached.offset + Int64(cached.data.count) - offset)
                copy(cached, from: offset, into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<done]))
            }
            let rest = try shared.read(offset: offset + Int64(done), count: buffer.count - done)
            rest.withUnsafeBytes { (buffer.baseAddress! + done).copyMemory(from: $0.baseAddress!, byteCount: rest.count) }
            return
        }
        let fetched = try shared.takePrefetched(covering: offset, count: buffer.count)
            ?? (offset, try shared.read(offset: offset, count: max(buffer.count, windowCount(at: offset))))
        keep(fetched)
        copy(fetched, from: offset, into: buffer)
    }

    /// Retain a window slice or have the worker read straight into the final payload; only header bytes need copying on a split.
    func videoPayload(at offset: Int64, count: Int, prefix: Data) throws -> Data {
        guard count >= 0, offset >= 0, offset <= size - Int64(count) else {
            throw ISOBMFFDemuxError.invalidData("Read past the end of the file")
        }
        guard count > 0 else { return prefix }
        var leading = prefix
        var done = 0
        if let cached = try window(startingFor: offset) {
            let start = Int(offset - cached.offset)
            done = min(count, cached.data.count - start)
            let bytes = cached.data[start..<(start + done)]
            if leading.isEmpty { leading = bytes } else { leading.append(bytes) }
            if done == count { return leading }
        }
        return try shared.read(offset: offset + Int64(done), count: count - done, prefix: leading)
    }

    private func keep(_ window: (offset: Int64, data: Data)) {
        windows.append(window)
        if windows.count > Self.cachedWindows { windows.removeFirst() }
    }

    /// Cached or prefetched window covering `offset`, so it is not read twice.
    private func window(startingFor offset: Int64) throws -> (offset: Int64, data: Data)? {
        if let cached = window(containing: offset, count: 1) { return cached }
        guard let prefetched = try shared.takePrefetched(covering: offset, count: 1) else { return nil }
        keep(prefetched)
        return prefetched
    }

    private func windowCount(at offset: Int64) -> Int {
        Int(min(Int64(Self.windowSize), size - offset))
    }

    /// Cached window covering `offset`/`count`, marked most recently used.
    private func window(containing offset: Int64, count: Int) -> (offset: Int64, data: Data)? {
        guard let index = windows.lastIndex(where: {
            offset >= $0.offset && offset + Int64(count) <= $0.offset + Int64($0.data.count)
        }) else { return nil }
        let found = windows.remove(at: index)
        windows.append(found)
        return found
    }

    private func copy(_ window: (offset: Int64, data: Data), from offset: Int64, into buffer: UnsafeMutableRawBufferPointer) {
        let start = Int(offset - window.offset)
        window.data.withUnsafeBytes { source in
            buffer.baseAddress!.copyMemory(from: source.baseAddress! + start, byteCount: buffer.count)
        }
    }
}

private struct ISOBMFFDemuxReadFailure: Error { let code: Int32 }

/// Sendable: mutable state is guarded by `condition`; `descriptor` is immutable and closed only by the read thread on exit.
private final class ISOBMFFDemuxReadShared: @unchecked Sendable {
    private struct Request {
        let offset: Int64
        let count: Int
        let prefix: Data
    }

    let descriptor: Int32
    private let condition = NSCondition()

    /// Reads a reader is waiting for, by id, served before the prefetch.
    private var demand: [UInt64] = []
    private var requests: [UInt64: Request] = [:]
    private var results: [UInt64: Result<Data, ISOBMFFDemuxError>] = [:]
    private var nextID: UInt64 = 0
    private var running: UInt64?
    /// The sole in-flight demand has no waiter after an abort or deadline.
    private var discardRunningResult = false
    /// One window read ahead of demand, kept until a read it covers takes it or a newer one replaces it.
    private var prefetchRequest: Request?
    private var prefetchRunning: Request?
    private var prefetched: (request: Request, data: Data)?
    private var aborted = false
    /// Uptime in nanoseconds; 0 for none.
    private var deadline: UInt64 = 0
    private var closed = false

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    // MARK: Control

    func setAborted(_ value: Bool) {
        condition.lock()
        aborted = value
        condition.broadcast()
        condition.unlock()
    }

    func setDeadline(seconds: Double) {
        condition.lock()
        deadline = seconds > 0 ? DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1e9) : 0
        condition.broadcast()
        condition.unlock()
    }

    func prefetch(offset: Int64, count: Int) {
        condition.lock()
        prefetched = nil
        prefetchRequest = Request(offset: offset, count: count, prefix: Data())
        condition.broadcast()
        condition.unlock()
    }

    func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    // MARK: Reader side

    /// The prefetched window if it covers `count` bytes at `offset`, waiting while it is still being read.
    func takePrefetched(covering offset: Int64, count: Int) throws -> (offset: Int64, data: Data)? {
        condition.lock()
        defer { condition.unlock() }
        func covers(_ request: Request) -> Bool {
            offset >= request.offset && offset + Int64(count) <= request.offset + Int64(request.count)
        }
        while prefetched == nil, let pending = prefetchRunning ?? prefetchRequest, covers(pending) {
            try checkInterruption()
            waitBriefly()
        }
        guard let done = prefetched, covers(done.request) else { return nil }
        prefetched = nil
        return (done.request.offset, done.data)
    }

    func read(offset: Int64, count: Int, prefix: Data = Data()) throws -> Data {
        condition.lock()
        defer { condition.unlock() }
        nextID &+= 1
        let id = nextID
        requests[id] = Request(offset: offset, count: count, prefix: prefix)
        demand.append(id)
        condition.broadcast()
        while true {
            if let result = results.removeValue(forKey: id) { return try result.get() }
            do {
                try checkInterruption()
            } catch {
                // A request not yet started is withdrawn; a running one's result is dropped.
                requests[id] = nil
                demand.removeAll { $0 == id }
                if running == id { discardRunningResult = true }
                throw error
            }
            waitBriefly()
        }
    }

    /// Caller holds the lock.
    private func checkInterruption() throws {
        if aborted || closed { throw ISOBMFFDemuxError.interrupted }
        if deadline != 0, DispatchTime.now().uptimeNanoseconds >= deadline { throw ISOBMFFDemuxError.interrupted }
    }

    /// Caller holds the lock. Wakes on any broadcast, or every 50 ms so a deadline is noticed.
    private func waitBriefly() {
        _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
    }

    // MARK: Read thread

    func run() {
        condition.lock()
        while true {
            while !closed, demand.isEmpty, prefetchRequest == nil { condition.wait() }
            if closed { break }
            if let id = demand.first {
                demand.removeFirst()
                guard let request = requests.removeValue(forKey: id) else { continue }
                running = id
                condition.unlock()
                let result = read(request)
                condition.lock()
                running = nil
                if !discardRunningResult {
                    results[id] = result.mapError { ISOBMFFDemuxError.io($0.code) }
                }
                discardRunningResult = false
            } else if let request = prefetchRequest {
                prefetchRequest = nil
                prefetchRunning = request
                condition.unlock()
                let result = read(request)
                condition.lock()
                prefetchRunning = nil
                // Dropped if a newer prefetch was asked for meanwhile; a failure is retried on demand.
                if prefetchRequest == nil, case .success(let data) = result { prefetched = (request, data) }
            }
            condition.broadcast()
        }
        condition.unlock()
        Darwin.close(descriptor)
    }

    /// Runs on the read thread, without the lock.
    private func read(_ request: Request) -> Result<Data, ISOBMFFDemuxReadFailure> {
        var data = Data(count: request.prefix.count + request.count)
        let code: Int32 = data.withUnsafeMutableBytes { buffer in
            request.prefix.copyBytes(to: buffer)
            let destination = buffer.baseAddress! + request.prefix.count
            var done = 0
            while done < request.count {
                let result = pread(descriptor, destination + done, request.count - done, off_t(request.offset) + off_t(done))
                if result < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                if result == 0 { return EIO }
                done += result
            }
            return 0
        }
        if code == 0 { ISOBMFFDemuxByteCounts.add(read: Int64(request.count)) }
        return code == 0 ? .success(data) : .failure(ISOBMFFDemuxReadFailure(code: code))
    }
}

/// Process-wide totals of bytes read from files and payload bytes handed to the player, for `--stats-json`; lock-protected.
public enum ISOBMFFDemuxByteCounts {
    private static let totals = OSAllocatedUnfairLock(initialState: (read: Int64(0), payload: Int64(0)))

    public static var current: (read: Int64, payload: Int64) { totals.withLock { $0 } }

    static func add(read: Int64 = 0, payload: Int64 = 0) {
        totals.withLock {
            $0.read += read
            $0.payload += payload
        }
    }
}
