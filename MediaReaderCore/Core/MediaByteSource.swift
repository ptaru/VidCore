import Foundation

public protocol MediaByteSource: Sendable {
    var diagnosticsMode: MediaDiagnosticsMode { get }
    var fileName: String { get }
    var fileLength: Int64 { get }
    var preferredSequentialReadSize: Int { get }
    /// Clusters a canonical forward scan may parse at once. nil uses six when `preferredSequentialReadSize` is at least 256 KiB, otherwise one.
    var maxConcurrentRangeParses: Int? { get }

    func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void)
}

public extension MediaByteSource {
    var diagnosticsMode: MediaDiagnosticsMode { .defaultMode }
    var preferredSequentialReadSize: Int { 0 }
    var maxConcurrentRangeParses: Int? { nil }
}
