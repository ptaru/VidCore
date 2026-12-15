import AVFoundation
import Foundation

public enum DecodedFrame {
    case video(VideoFrame)
    /// Audio buffer and its presentation timestamp in seconds.
    case audio(AVAudioPCMBuffer, Double)
    case subtitle(SubtitleFrame)
}
