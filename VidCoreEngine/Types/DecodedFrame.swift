import AVFoundation
import Foundation

public enum DecodedFrame {
    case video(VideoFrame)
    /// Audio buffer and PTS in seconds.
    case audio(AVAudioPCMBuffer, Double)
    case subtitle(SubtitleFrame)
}
