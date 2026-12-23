import AVFoundation
import CoreMedia
import Foundation
import os

/// Owns media timeline; audio renderer syncs timebase to audio device, video reads it to decide frame due.
public actor PlaybackClock: VideoPresentationClock {
    private nonisolated let synchronizer: AVSampleBufferRenderSynchronizer
    /// Host time of the presenter's next refresh; nil when it doesn't draw video; set by the presenter.
    private nonisolated let startAnchor = OSAllocatedUnfairLock<(@Sendable () async -> CFTimeInterval?)?>(
        uncheckedState: nil)
    /// Bumped by every timeline change so a start waiting for the presenter doesn't override a later
    /// pause/seek/rate change.
    private var generation = 0

    public init(audioRenderer: AVSampleBufferAudioRenderer?) {
        self.synchronizer = AVSampleBufferRenderSynchronizer()
        if let audioRenderer {
            synchronizer.addRenderer(audioRenderer)
        }
        synchronizer.setRate(0.0, time: .zero)
    }

    /// Uses a synchronizer already configured by the audio backend.
    init(synchronizer: AVSampleBufferRenderSynchronizer) {
        self.synchronizer = synchronizer
        synchronizer.setRate(0.0, time: .zero)
    }

    /// Starts timeline; from a stop, at presenter's next refresh with audio so that refresh shows current picture.
    public func play(rate: Double = 1.0) async {
        generation += 1
        let started = generation
        if synchronizer.rate == 0, let anchor = startAnchor.withLockUnchecked({ $0 }),
           let hostTime = await anchor()
        {
            // The actor is reentrant: a pause, seek or newer start wins.
            guard generation == started else { return }
            let host = CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000)
            synchronizer.setRate(Float(rate), time: synchronizer.currentTime(), atHostTime: host)
            return
        }
        guard generation == started else { return }
        synchronizer.setRate(Float(rate), time: .invalid)
    }

    public func pause() {
        generation += 1
        synchronizer.setRate(0.0, time: .invalid)
    }

    public func setRate(_ rate: Double) {
        generation += 1
        synchronizer.setRate(Float(rate), time: .invalid)
    }

    public func seek(to seconds: Double) {
        generation += 1
        let time = CMTime(seconds: seconds, preferredTimescale: 60000)
        synchronizer.setRate(0.0, time: time)
    }

    /// Seeks without changing rate.
    public func setTime(_ seconds: Double) {
        generation += 1
        let time = CMTime(seconds: seconds, preferredTimescale: 60000)
        synchronizer.setRate(synchronizer.rate, time: time)
    }

    /// Supplies the refresh `play(rate:)` starts at; nil starts at once.
    nonisolated func setStartAnchor(_ anchor: (@Sendable () async -> CFTimeInterval?)?) {
        startAnchor.withLockUnchecked { $0 = anchor }
    }

    nonisolated var timebase: CMTimebase { synchronizer.timebase }

    public nonisolated func getCurrentTime() -> Double {
        synchronizer.currentTime().seconds
    }

    public nonisolated var rate: Double {
        Double(synchronizer.rate)
    }

    nonisolated func observeRateChanges(_ callback: @escaping @Sendable () -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: AVSampleBufferRenderSynchronizer.rateDidChangeNotification,
            object: synchronizer, queue: nil
        ) { _ in callback() }
    }

    /// The media time at a host time, exact to the timebase's anchor and rate.
    public nonisolated func mediaTime(atHostTime hostTime: CFTimeInterval) -> (seconds: Double, rate: Double) {
        let timebase = synchronizer.timebase
        let host = CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000)
        let time = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: timebase)
        return (time.seconds, CMTimebaseGetRate(timebase))
    }
}
