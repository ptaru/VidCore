import Foundation

public enum PlaybackState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case playing
    case paused
    case seeking
    case scrubbing
    case finished
    case error(MediaPlayerError)
}
