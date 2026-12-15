import Foundation

/// Callbacks may arrive after cancellation or timeout; only the first result resumes the consumer.
private final class MKVAsyncByteRead: @unchecked Sendable {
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

public extension MKVByteSource {
    func readData(length: Int, from offset: Int64, context: IndexingContext? = nil, timeoutSeconds: TimeInterval = 10) async throws -> Data {
        try Task.checkCancellation()
        try context?.checkCancellation()
        guard length >= 0, offset >= 0, offset <= fileLength, Int64(length) <= fileLength - offset else {
            throw MKVProviderError.invalidData("Read outside source bounds")
        }
        if length == 0 { return Data() }
        let state = MKVAsyncByteRead()
        let observer = context?.cancellationToken.observeCancellation {
            state.finish(.failure(MKVProviderError.cancelled))
        }
        let timeout = min(timeoutSeconds, context?.timeoutSeconds ?? timeoutSeconds)
        let seconds = timeout.isFinite ? min(10, max(0, timeout)) : 10
        let timeoutWork = DispatchWorkItem { [weak state] in
            state?.finish(.failure(MKVProviderError.invalidData("Read timeout at offset \(offset), length \(length)")))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeoutWork)
        defer {
            timeoutWork.cancel()
            if let observer { context?.cancellationToken.removeCancellationObserver(observer) }
        }
        let data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.install(continuation)
                read(length: length, from: offset) { data, error in
                    if let error { state.finish(.failure(error)) }
                    else if let data, data.count == length { state.finish(.success(Data(data))) }
                    else { state.finish(.failure(MKVProviderError.invalidData("Short read"))) }
                }
            }
        } onCancel: {
            state.finish(.failure(MKVProviderError.cancelled))
        }
        try Task.checkCancellation()
        try context?.checkCancellation()
        return data
    }
}
