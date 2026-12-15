import Foundation

public protocol MKVByteSource: Sendable {
    var diagnosticsMode: MKVDiagnosticsMode { get }
    var fileName: String { get }
    var fileLength: Int64 { get }
    var preferredSequentialReadSize: Int { get }
    /// Clusters a canonical forward scan may parse at once. nil uses six when `preferredSequentialReadSize` is at least 256 KiB, otherwise one.
    var maxConcurrentClusterParses: Int? { get }

    func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void)
}

public extension MKVByteSource {
    var diagnosticsMode: MKVDiagnosticsMode { .defaultMode }
    var preferredSequentialReadSize: Int { 0 }
    var maxConcurrentClusterParses: Int? { nil }
}
