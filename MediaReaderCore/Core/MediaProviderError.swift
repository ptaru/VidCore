import Foundation

public enum MediaProviderError: Error {
    case invalidData(String)
    case unsupported(String)
    case cancelled
}
