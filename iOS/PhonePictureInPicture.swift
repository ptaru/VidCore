import AVKit
import CoreMedia
import Observation
import VidCoreEngine
import os

@MainActor @Observable
final class PhonePictureInPicture: NSObject {
    private static let logger = Logger(subsystem: "uk.tarun.vidcore", category: "PictureInPicture")
    private weak var player: MediaPlayer?
    private weak var target: VideoPresentationTarget?
    private var controller: AVPictureInPictureController?
    @ObservationIgnored private var possibleObservation: NSKeyValueObservation?
    @ObservationIgnored private var startTimeoutTask: Task<Void, Never>?
    /// Once the controller reports willStart it always reports start/failure, so the timeout no longer applies.
    @ObservationIgnored private var systemWillStart = false
    /// Set when the app returns while PiP is starting; honoured once started.
    @ObservationIgnored private var stopAfterStart = false
    @ObservationIgnored var onRestoreUserInterface: (() -> Void)?
    @ObservationIgnored private var isRestoring = false
    @ObservationIgnored private var pendingRestoreCompletion: ((Bool) -> Void)?
    @ObservationIgnored private var restoreTimeoutTask: Task<Void, Never>?

    private(set) var isPossible = false
    private(set) var isActive = false
    private var isStarting = false
    var isStartingOrActive: Bool { isActive || isStarting }

    var canToggle: Bool {
        if isActive || isStarting { return true }
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let controller, let player,
              isPossible || controller.isPictureInPicturePossible else { return false }
        return Self.canStart(player)
    }

    func attach(player: MediaPlayer, target: VideoPresentationTarget) {
        guard AVPictureInPictureController.isPictureInPictureSupported(), controller == nil else { return }
        self.player = player
        self.target = target
        target.attachPictureInPicture(player)
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: target.sampleBufferDisplayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        // Keep the system layer playing under Metal so automatic PiP works with processing on.
        target.setPictureInPictureStandby(true)
        self.controller = controller
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            let possible = controller.isPictureInPicturePossible
            Task { @MainActor [weak self] in
                Self.logger.info("PiP possible: \(possible, privacy: .public)")
                self?.isPossible = possible
            }
        }
    }

    var expectsAutomaticStart: Bool {
        guard let controller, controller.canStartPictureInPictureAutomaticallyFromInline else { return false }
        // Not gated on isPictureInPicturePossible: it lags the standby layer by a moment after
        // playback starts or a file loads, and a swipe then would pause instead of waiting.
        // If PiP does not start, the background pause follows after its short grace period.
        return player?.isPlaying ?? false
    }

    func toggle() {
        guard canToggle else { return }
        if isActive || isStarting {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard let controller, let player, !isActive, !isStarting,
              controller.isPictureInPicturePossible, !controller.isPictureInPictureActive,
              Self.canStart(player) else { return }
        isStarting = true
        isRestoring = false
        stopAfterStart = false
        systemWillStart = false
        controller.startPictureInPicture()
        // The controller may never call back (e.g. app leaves foreground mid-start); don't leave
        // `isStarting` set forever. A system-accepted start (willStart) is left to finish so a
        // slow start isn't flushed and restarted.
        startTimeoutTask?.cancel()
        startTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.isStarting, !self.isActive, !self.systemWillStart,
                  !(self.controller?.isPictureInPictureActive ?? false) else { return }
            Self.logger.warning("Picture in Picture start timed out")
            self.isStarting = false
            self.stopAfterStart = false
            self.target?.setPictureInPictureActive(false)
        }
    }

    func stop() {
        guard let controller else { return }
        if isStarting && !controller.isPictureInPictureActive { stopAfterStart = true }
        controller.stopPictureInPicture()
    }

    func stopIfActive() {
        guard let controller, !isRestoring, isStartingOrActive || controller.isPictureInPictureActive else { return }
        Self.logger.info("Stopping PiP on return (starting: \(self.isStarting), active: \(controller.isPictureInPictureActive))")
        if isStarting && !controller.isPictureInPictureActive { stopAfterStart = true }
        controller.stopPictureInPicture()
    }

    private func completeRestore() {
        restoreTimeoutTask?.cancel()
        restoreTimeoutTask = nil
        guard let completion = pendingRestoreCompletion else { return }
        pendingRestoreCompletion = nil
        completion(true)
    }

    func invalidatePlaybackState() {
        controller?.invalidatePlaybackState()
    }

    private static func canStart(_ player: MediaPlayer) -> Bool {
        guard let info = player.videoInfo, info.width > 0, info.height > 0,
              player.hasCurrentFrame else { return false }
        switch player.state {
        case .ready, .playing, .paused, .finished:
            return true
        case .seeking, .scrubbing:
            return !player.isSwitchingVideoTrack
        default:
            return false
        }
    }
}

extension PhonePictureInPicture: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            if !isStarting { Self.logger.info("Picture in Picture starting automatically") }
            isStarting = true
            systemWillStart = true
            target?.setPictureInPictureActive(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            startTimeoutTask?.cancel()
            startTimeoutTask = nil
            systemWillStart = false
            isStarting = false
            isActive = true
            target?.setPictureInPictureActive(true)
            controller?.invalidatePlaybackState()
            if stopAfterStart {
                stopAfterStart = false
                controller?.stopPictureInPicture()
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        MainActor.assumeIsolated {
            Self.logger.error("Picture in Picture failed to start: \(error.localizedDescription, privacy: .public)")
            startTimeoutTask?.cancel()
            startTimeoutTask = nil
            systemWillStart = false
            isStarting = false
            isActive = false
            isRestoring = false
            stopAfterStart = false
            completeRestore()
            target?.setPictureInPictureActive(false)
        }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            isRestoring = true
            target?.prepareForPictureInPictureRestore(nil)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            startTimeoutTask?.cancel()
            startTimeoutTask = nil
            systemWillStart = false
            isStarting = false
            isActive = false
            isRestoring = false
            stopAfterStart = false
            completeRestore()
            target?.setPictureInPictureActive(false)
            controller?.invalidatePlaybackState()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            isRestoring = true
            stopAfterStart = false
            onRestoreUserInterface?()
            completeRestore()
            pendingRestoreCompletion = completionHandler
            restoreTimeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                self?.completeRestore()
            }
            if let target {
                target.prepareForPictureInPictureRestore { [weak self] in
                    self?.completeRestore()
                }
            } else {
                completeRestore()
            }
        }
    }
}

extension PhonePictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        MainActor.assumeIsolated {
            if playing {
                player?.play()
            } else {
                player?.pause()
            }
            controller?.invalidatePlaybackState()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        MainActor.assumeIsolated {
            guard let player, player.duration > 0 else {
                return CMTimeRange(start: .zero, duration: .positiveInfinity)
            }
            let range = player.playbackRange
            let start = CMTime(seconds: max(0, range.lowerBound), preferredTimescale: 600)
            let duration = CMTime(seconds: max(0.01, range.upperBound - range.lowerBound), preferredTimescale: 600)
            return CMTimeRange(start: start, duration: duration)
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated {
            !(player?.isPlaying ?? false)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        // Composed PiP samples are sized from the source, not the window; the system scales them.
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime
    ) async {
        guard let player else { return }
        await player.seek(to: player.currentTime + skipInterval.seconds)
        controller?.invalidatePlaybackState()
    }
}
