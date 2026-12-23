import Foundation
import CoreMedia

public struct MediaTrackSampleMetrics {
    public let inferredSampleRate: Double?
    public let sampleDurationSeconds: Double

    public init(
        mediaType: CMMediaType,
        frameDurationNanos: Int64,
        samplesPerFrame: Int,
        samples: [MediaSample],
        analysis: MediaCursorSampleAnalysis
    ) {
        let averageExplicitDuration = analysis.averageExplicitSampleDuration
        let inferredSampleRate: Double?
        if mediaType == kCMMediaType_Audio,
           samplesPerFrame > 0,
           let averageExplicitDuration,
           averageExplicitDuration.isFinite,
           averageExplicitDuration > 0 {
            inferredSampleRate = Double(samplesPerFrame) / averageExplicitDuration
        } else {
            inferredSampleRate = nil
        }
        self.inferredSampleRate = inferredSampleRate

        let sampleDurationSeconds: Double
        if let averageExplicitDuration,
           averageExplicitDuration.isFinite,
           averageExplicitDuration > 0 {
            sampleDurationSeconds = averageExplicitDuration
        } else if frameDurationNanos > 0 {
            sampleDurationSeconds = Double(frameDurationNanos) / 1_000_000_000.0
        } else if mediaType == kCMMediaType_Audio,
                  let inferredSampleRate,
                  inferredSampleRate.isFinite,
                  inferredSampleRate > 0,
                  samplesPerFrame > 0 {
            sampleDurationSeconds = Double(samplesPerFrame) / inferredSampleRate
        } else {
            sampleDurationSeconds = 0.0
        }
        self.sampleDurationSeconds = sampleDurationSeconds

    }
}
