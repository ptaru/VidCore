import Foundation

public enum MediaPlayerError: Error, Equatable, LocalizedError, Sendable {
    case decoderInitFailed(String)
    case decodingFailed(String)
    case seekFailed

    /// Whether seeking again can recover: the file opened, so only the position's decode failed.
    var isRecoverableBySeeking: Bool {
        if case .decoderInitFailed = self { return false }
        return true
    }

    public var errorDescription: String? {
        switch self {
        case .decoderInitFailed(let message):
            return "Failed to initialise decoder: \(message)"
        case .decodingFailed(let message):
            return "Decoding failed: \(message)"
        case .seekFailed:
            return "Failed to seek to the specified time."
        }
    }
}
