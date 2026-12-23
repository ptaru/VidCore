import Foundation

enum PlaybackSpeed {
    /// The full range offered by the video player's playback controls.
    static let all: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.25, 2.5, 2.75, 3]
    /// The shorter range offered in the audio player's Now Playing controls.
    static let nowPlaying: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    static func label(_ rate: Double) -> String {
        rate.formatted() + "×"
    }
}
