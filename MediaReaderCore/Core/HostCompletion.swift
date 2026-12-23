import Foundation

/// Sendable: the host calls these blocks exactly once, from any thread (the SDK does not mark them `@Sendable`).
public struct HostCompletion<Value>: @unchecked Sendable {
    private let handler: (Value, (any Error)?) -> Void

    public init(_ handler: @escaping (Value, (any Error)?) -> Void) {
        self.handler = handler
    }

    public func callAsFunction(_ value: Value, _ error: (any Error)?) {
        handler(value, error)
    }

    /// Delivers on the main actor, as the format reader's host callbacks always have.
    public func onMain(_ value: Value, _ error: (any Error)?) async {
        let result = HostResult(value: value)
        await MainActor.run { handler(result.value, error) }
    }

    /// Sendable: produced for the host and not touched again after delivery.
    private struct HostResult: @unchecked Sendable {
        let value: Value
    }
}
