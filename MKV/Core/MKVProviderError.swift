import Foundation

public enum MKVProviderError: Error {
    case invalidData(String)
    case unsupported(String)
    case cancelled
}
