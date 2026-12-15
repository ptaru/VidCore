import Foundation

public struct ProcessingLag: Equatable, Sendable {
    /// What the frames go through: the processing chain and VideoToolbox enhancement.
    public var processing: String
    /// Share of frames dropped over the last few seconds, in percent.
    public var dropPercent: Int
}

/// Watches dropped-frame share while processing runs, so the player can warn rather than change settings.
struct ProcessingLoadMonitor {
    /// Seconds of drops each judgement covers.
    static let window = 4.0
    /// Seconds ignored after playback (re)starts: models load and warm up then.
    static let grace = 3.0
    /// Shares of dropped frames that raise and clear the notice.
    static let raiseShare = 0.10
    static let clearShare = 0.02

    private struct Sample {
        var time: Double
        var mediaTime: Double
        var scheduled: Int
        var dropped: Int
    }

    private var samples: [Sample] = []
    private var startTime: Double?
    private var processing = ""
    private(set) var lag: ProcessingLag?

    mutating func reset() {
        samples = []
        startTime = nil
        lag = nil
    }

    /// Records presenter counters at uptime `time` (`processing` empty means none); returns the lag to show or nil.
    mutating func record(
        time: Double, mediaTime: Double, scheduled: Int, dropped: Int, processing: String, playingAtNormalSpeed: Bool
    ) -> ProcessingLag? {
        guard playingAtNormalSpeed, !processing.isEmpty else {
            reset()
            return nil
        }
        if processing != self.processing {
            self.processing = processing
            reset()
        }
        // A seek or stall: media time no longer follows the wall clock.
        if let last = samples.last, abs((mediaTime - last.mediaTime) - (time - last.time)) > 0.5 {
            reset()
        }
        guard let start = startTime else {
            startTime = time
            return lag
        }
        guard time - start >= Self.grace else { return lag }
        if let last = samples.last, time - last.time < 0.25 { return lag }
        samples.append(Sample(time: time, mediaTime: mediaTime, scheduled: scheduled, dropped: dropped))
        samples.removeAll { time - $0.time > Self.window }
        guard let first = samples.first, time - first.time >= Self.window - 0.5 else { return lag }

        let shown = scheduled - first.scheduled
        let lost = dropped - first.dropped
        guard shown + lost > 0 else { return lag }
        let share = Double(lost) / Double(shown + lost)
        if share > Self.raiseShare || (lag != nil && share >= Self.clearShare) {
            // Whole steps of 5%, so the notice doesn't change with every sample.
            lag = ProcessingLag(processing: processing, dropPercent: max(5, Int((share * 20).rounded()) * 5))
        } else {
            lag = nil
        }
        return lag
    }
}

extension MediaPlayer {
    func monitorProcessingLoad() {
        let stats = videoPresentationStatistics
        let processing = [stats.processingChain, stats.enhancement]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        let lag = processingLoadMonitor.record(
            time: ProcessInfo.processInfo.systemUptime, mediaTime: currentTime,
            scheduled: stats.scheduledFrames, dropped: stats.droppedFrames,
            processing: processing, playingAtNormalSpeed: isPlaying && abs(playbackRate - 1) < 0.01)
        if lag != processingLag { processingLag = lag }
    }
}
