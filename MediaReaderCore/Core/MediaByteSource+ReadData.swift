import Foundation

public protocol MediaReadContext: Sendable {
    var timeoutSeconds: TimeInterval { get }
    func checkCancellation() throws
    func observeCancellation(_ callback: @escaping @Sendable () -> Void) -> UUID
    func removeCancellationObserver(_ id: UUID)
}

/// Callbacks may arrive after cancellation/timeout; only first result resumes consumer.
private final class MediaAsyncByteRead: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var result: Result<Data, Error>?

    func install(_ continuation: CheckedContinuation<Data, Error>) {
        lock.lock()
        if let result { lock.unlock(); continuation.resume(with: result) }
        else { self.continuation = continuation; lock.unlock() }
    }

    func finish(_ result: Result<Data, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

public extension MediaByteSource {
    func readData(length: Int, from offset: Int64, context: (any MediaReadContext)? = nil, timeoutSeconds: TimeInterval = 10) async throws -> Data {
        try Task.checkCancellation()
        try context?.checkCancellation()
        guard length >= 0, offset >= 0, offset <= fileLength, Int64(length) <= fileLength - offset else {
            throw MediaProviderError.invalidData("Read outside source bounds")
        }
        if length == 0 { return Data() }
        let state = MediaAsyncByteRead()
        let observer = context?.observeCancellation {
            state.finish(.failure(MediaProviderError.cancelled))
        }
        let timeout = min(timeoutSeconds, context?.timeoutSeconds ?? timeoutSeconds)
        let seconds = timeout.isFinite ? min(10, max(0, timeout)) : 10
        let timeoutWork = DispatchWorkItem { [weak state] in
            state?.finish(.failure(MediaProviderError.invalidData("Read timeout at offset \(offset), length \(length)")))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeoutWork)
        defer {
            timeoutWork.cancel()
            if let observer { context?.removeCancellationObserver(observer) }
        }
        let data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.install(continuation)
                read(length: length, from: offset) { data, error in
                    if let error { state.finish(.failure(error)) }
                    else if let data, data.count == length { state.finish(.success(Data(data))) }
                    else { state.finish(.failure(MediaProviderError.invalidData("Short read"))) }
                }
            }
        } onCancel: {
            state.finish(.failure(MediaProviderError.cancelled))
        }
        try Task.checkCancellation()
        try context?.checkCancellation()
        return data
    }
}
