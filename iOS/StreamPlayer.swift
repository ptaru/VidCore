import AVFoundation
import AVKit
import AVRouting
import CoreMedia
import Foundation
import Observation
import OSLog
import SwiftUI
import UIKit
import VidCoreEngine

/// Drives AirPlay without AVPlayerViewController: route picker routes audio, headless AVPlayer plays the
/// AirPlaySession HLS stream, VidCore keeps its UI.
@Observable
@MainActor
final class PhoneAirPlayController {
    private static let logger = Logger(subsystem: "uk.tarun.vidcore", category: "AirPlay")

    let avPlayer: AVPlayer
    @ObservationIgnored private(set) weak var session: PhoneSession?

    private(set) var isActive = false
    private(set) var isExternalPlaybackActive = false
    private(set) var isPreparing = false
    private(set) var isPlaying = false
    /// The cast reached the end of the item; cleared by seeking or by another stream.
    private(set) var isFinished = false
    /// A playlist is moving on: the receiver keeps the ended stream, paused, while the next item loads.
    private(set) var awaitsNextItem = false
    private(set) var isPresentingRoutePicker = false
    fileprivate(set) var isRoutePickerPressed = false
    private(set) var currentTime: Double = 0
    private(set) var receiverName: String?
    var isRouteActive: Bool { isActive || receiverName != nil }
    private(set) var debugMetrics: AirPlayDebugMetrics?
    private(set) var errorMessage: String?

    @ObservationIgnored private var active: ActiveStream?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var standbyTeardownTask: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var diagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var lastLiveSettingsKey: LiveSettingsKey?
    @ObservationIgnored private var lastReloadSeconds: Double = 0
    @ObservationIgnored private var lastSubtitleTrackIndex: Int?

    @ObservationIgnored private var externalPlaybackObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObserver: NSKeyValueObservation?
    @ObservationIgnored private var itemStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var timeJumpedObserver: NSObjectProtocol?
    @ObservationIgnored private var failedToPlayObserver: NSObjectProtocol?
    @ObservationIgnored private var playedToEndObserver: NSObjectProtocol?
    @ObservationIgnored private var mediaSelectionObserver: NSObjectProtocol?
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?
    @ObservationIgnored private var lastAirPlayPortUID: String?
    @ObservationIgnored private var audioOnlyFallbackTask: Task<Void, Never>?
    /// Tail of the serial chain for route transitions (enter, exit, teardown); route notifications, observer
    /// and picker can all fire for one change.
    @ObservationIgnored private var transitionTail: Task<Void, Never>?
    /// Identifies the current standby preparation so a superseded task never clears its successor.
    @ObservationIgnored private var prepareGeneration = 0
    /// Bumped on every enter and teardown so stale live-settings observation chains stop.
    @ObservationIgnored private var liveSettingsGeneration = 0

    /// Kept for the controller's lifetime so hiding controls doesn't deallocate the picker or disrupt the route.
    @ObservationIgnored let routePickerView: AVRoutePickerView
    @ObservationIgnored private var routePickerDelegate: RoutePickerDelegate?

    private struct ActiveStream {
        let server: AirPlaySession
        let url: URL
        let info: AirPlayHLSStreamInfo?
        let editRange: ClosedRange<Double>?
        var origin: Double { editRange?.lowerBound ?? 0 }
    }

    private struct LiveSettingsKey: Equatable {
        let picture: VideoPictureAdjustments
        let geometry: VideoGeometryOverrides
        let videoTrackIndex: Int
        let audioTrackIndex: Int
        let editRange: ClosedRange<Double>?
        let subtitleTrackIDs: [Int]
        let subtitleDelay: Double

        @MainActor
        init(from session: PhoneSession) {
            let player = session.player
            var normalised = player.pictureAdjustments
            normalised.comparison = .off
            normalised.processing.hdrTargetPeakNits = 0
            picture = normalised
            geometry = player.geometryOverrides
            videoTrackIndex = player.selectedVideoTrackIndex
            audioTrackIndex = player.selectedAudioTrackIndex
            editRange = player.editRange
            subtitleTrackIDs = player.airPlaySubtitleTracks.map(\.info.id)
            subtitleDelay = player.subtitleDelay
        }
    }

    init() {
        let player = AVPlayer()
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        player.automaticallyWaitsToMinimizeStalling = true
        avPlayer = player
        if #available(iOS 26.0, *) {
            AVRoutingPlaybackArbiter.shared().preferredParticipantForExternalPlayback = player
        }

        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        // PhoneTrackButtons draws the SF Symbol; the picker stays invisible on top to receive taps.
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        routePickerView = picker

        let delegate = RoutePickerDelegate(controller: self)
        routePickerDelegate = delegate
        picker.delegate = delegate

        installObservers()
        let airPlayOutput = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
        receiverName = airPlayOutput?.portName
        lastAirPlayPortUID = airPlayOutput?.uid
    }

    func attach(to session: PhoneSession) {
        self.session = session
    }

    func dismissError() {
        errorMessage = nil
    }

    var playbackRate: Double { session?.player.playbackRate ?? 1.0 }

    func play() {
        guard isActive, !awaitsNextItem else { return }
        if isFinished || isAtEnd(avPlayer.currentTime().seconds),
           let start = session?.player.playbackRange.lowerBound {
            // AVPlayer stays at the end when told to play there; start again, as local playback does.
            Task {
                await seek(to: start)
                guard isActive, !awaitsNextItem else { return }
                startPlaying()
            }
            return
        }
        startPlaying()
    }

    private func isAtEnd(_ streamSeconds: Double) -> Bool {
        guard let duration = avPlayer.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return false }
        return streamSeconds >= duration - 0.1
    }

    private func startPlaying() {
        avPlayer.play()
        if let rate = session?.player.playbackRate, rate != 1.0 {
            avPlayer.rate = Float(rate)
        }
        isPlaying = true
        session?.publishPlayback()
    }

    func pause() {
        guard isActive else { return }
        avPlayer.pause()
        isPlaying = false
        session?.publishPlayback()
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to absoluteSeconds: Double) async {
        guard isActive, !awaitsNextItem else { return }
        let relative = max(0, absoluteSeconds - (active?.origin ?? 0))
        // Seeking a finished cast to its end again plays nothing, so no new end would be reported.
        isFinished = isFinished && isAtEnd(relative)
        let target = CMTime(seconds: relative, preferredTimescale: 600)
        await avPlayer.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = absoluteSeconds
        session?.publishPlayback()
    }

    func setRate(_ rate: Double) {
        guard isActive, isPlaying else { return }
        avPlayer.rate = Float(rate)
        session?.publishPlayback()
    }

    func setVolume(_ volume: Double) {
        avPlayer.volume = Float(max(0, min(volume, 1)))
    }

    func disconnect() {
        guard isActive || active != nil || prepareTask != nil else { return }
        requestExit()
    }

    func close() async {
        await enqueueTransition { await $0.teardownSession() }.value
    }

    // MARK: - Transition Serialisation

    @discardableResult
    private func enqueueTransition(
        _ operation: @escaping @MainActor (PhoneAirPlayController) async -> Void
    ) -> Task<Void, Never> {
        let previous = transitionTail
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await operation(self)
        }
        transitionTail = task
        return task
    }

    private func requestEnter() {
        // Audio-only playback follows the system route without a video HLS session.
        guard session?.isAudioOnly != true else { return }
        enqueueTransition { await $0.enterAirPlay() }
    }

    /// Cancels in-flight preparation immediately, then queues exit so a queued enter doesn't wait on a dead route.
    private func requestExit(resumeLocal: Bool = true) {
        prepareTask?.cancel()
        enqueueTransition { await $0.exitAirPlay(resumeLocal: resumeLocal) }
    }

    // MARK: - Route Picker

    fileprivate func pickerWillBeginPresentingRoutes() {
        isPresentingRoutePicker = true
        isRoutePickerPressed = false
        standbyTeardownTask?.cancel()
        standbyTeardownTask = nil
        guard !isActive, active == nil, prepareTask == nil else { return }
        prepareStandbySession()
    }

    fileprivate func pickerDidEndPresentingRoutes() {
        isPresentingRoutePicker = false
        let airPlayOutput = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
        receiverName = airPlayOutput?.portName
        lastAirPlayPortUID = airPlayOutput?.uid
        guard !isActive else { return }
        if airPlayOutput != nil {
            requestEnter()
            return
        }
        scheduleStandbyTeardown(after: .seconds(2))
    }

    private func scheduleStandbyTeardown(after delay: Duration) {
        standbyTeardownTask?.cancel()
        standbyTeardownTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self,
                  !self.isActive, !self.avPlayer.isExternalPlaybackActive else { return }
            self.enqueueTransition { controller in
                guard !controller.isActive, !controller.avPlayer.isExternalPlaybackActive else { return }
                await controller.teardownSession()
            }
        }
    }

    /// iOS shows AirPlay speakers and receivers both as `.airPlay` outputs; fall back to local video if
    /// `avPlayer` plays locally without external video.
    private func scheduleAudioOnlyFallbackCheck() {
        audioOnlyFallbackTask?.cancel()
        audioOnlyFallbackTask = Task { [weak self] in
            var localPlayingSeconds = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.isActive else { return }
                if self.avPlayer.isExternalPlaybackActive { return }
                if self.avPlayer.timeControlStatus == .playing {
                    localPlayingSeconds += 0.5
                    if localPlayingSeconds >= 4.0 {
                        Self.logger.info("AirPlay route played locally without external video; returning to local playback with AirPlay audio")
                        self.requestExit()
                        return
                    }
                } else {
                    localPlayingSeconds = 0
                }
            }
        }
    }

    private func refreshReceiverName() {
        receiverName = AVAudioSession.sharedInstance().currentRoute.outputs
            .first(where: { $0.portType == .airPlay })?.portName
    }

    // MARK: - Observers

    private func installObservers() {
        externalPlaybackObserver = avPlayer.observe(\.isExternalPlaybackActive, options: [.old, .new]) { [weak self] player, change in
            let active = player.isExternalPlaybackActive
            let wasActive = change.oldValue ?? false
            guard active != wasActive else { return }
            Task { @MainActor [weak self] in
                self?.handleExternalPlaybackChange(active: active)
            }
        }
        timeControlObserver = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying != playing else { return }
                self.isPlaying = playing
                self.session?.publishPlayback()
            }
        }
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isActive, !self.awaitsNextItem else { return }
                let origin = self.active?.origin ?? 0
                let seconds = time.seconds
                if seconds.isFinite {
                    self.currentTime = origin + max(0, seconds)
                }
            }
        }
        itemStatusObserver = avPlayer.observe(\.currentItem?.status, options: [.new]) { [weak self] player, _ in
            guard let item = player.currentItem, item.status == .failed else { return }
            let error = item.error
            Task { @MainActor [weak self] in
                self?.handleFailure(error, item: item)
            }
        }
        // The receiver's own subtitle menu changes the item's selection too.
        mediaSelectionObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.mediaSelectionDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            Task { @MainActor [weak self] in
                await self?.followReceiverSubtitleSelection(of: item)
            }
        }
        failedToPlayObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let item else { return }
                self?.handleFailure(error, item: item)
            }
        }
        playedToEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, self.isActive, !self.awaitsNextItem, let item,
                      item === self.avPlayer.currentItem else { return }
                self.isPlaying = false
                self.isFinished = true
                self.session?.publishPlayback()
            }
        }
        timeJumpedObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, self.isActive, !self.awaitsNextItem, let item,
                      item === self.avPlayer.currentItem else { return }
                let origin = self.active?.origin ?? 0
                let seconds = item.currentTime().seconds
                if seconds.isFinite {
                    self.currentTime = origin + max(0, seconds)
                }
            }
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleRouteChange()
            }
        }
    }

    private func handleRouteChange() {
        let airPlayOutput = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
        let newUID = airPlayOutput?.uid
        receiverName = airPlayOutput?.portName
        let routeAppeared = newUID != nil && newUID != lastAirPlayPortUID
        lastAirPlayPortUID = newUID

        if routeAppeared, !isActive, session?.file != nil {
            standbyTeardownTask?.cancel()
            standbyTeardownTask = nil
            requestEnter()
        } else if airPlayOutput == nil, !avPlayer.isExternalPlaybackActive,
                  isActive || (prepareTask != nil && !isPresentingRoutePicker) {
            // Includes an enter still waiting on preparation: it would otherwise go active on a dead route.
            requestExit()
        }
    }

    private func handleExternalPlaybackChange(active: Bool) {
        isExternalPlaybackActive = active
        refreshReceiverName()
        if active {
            standbyTeardownTask?.cancel()
            standbyTeardownTask = nil
            audioOnlyFallbackTask?.cancel()
            audioOnlyFallbackTask = nil
            requestEnter()
        } else if isActive {
            requestExit()
        }
    }

    // MARK: - Stream Lifecycle

    private func makeConfiguration(from session: PhoneSession, sourceURL: URL) async -> AirPlayStreamConfiguration? {
        let player = session.player
        guard let decoder = player.decoder else { return nil }
        return AirPlayStreamConfiguration(
            sourceURL: sourceURL,
            duration: player.duration,
            editRange: player.editRange,
            videoStreamIndex: decoder.selectedVideoStreamIndex,
            audioStreamIndex: await decoder.selectedAudioStreamIndex(),
            picture: player.pictureAdjustments,
            geometry: player.geometryOverrides,
            hardware: .preferences(forExport: false),
            subtitleTracks: player.airPlaySubtitleTracks,
            warmsEncodedFallback: Preferences.airPlayWarmFallback,
            ladder: Preferences.airPlayLadder
        )
    }

    private func startStream(at time: Double, reusing previous: AirPlaySession? = nil) async throws -> ActiveStream? {
        guard let session, let sourceURL = session.file, sourceURL.isFileURL,
              let config = await makeConfiguration(from: session, sourceURL: sourceURL) else { return nil }
        let server = AirPlaySession(configuration: config, reusing: previous)
        do {
            let url = try await server.start(initialTime: time, loopbackOnly: false, fallsBackToLoopback: false)
            try Task.checkCancellation()
            return ActiveStream(
                server: server, url: url, info: await server.streamInfo, editRange: config.editRange)
        } catch {
            await server.stop()
            throw error
        }
    }

    private func adopt(_ stream: ActiveStream, at time: Double, volume: Double?) async {
        let previous = active
        active = stream
        isFinished = false
        startDiagnosticsLoop()
        if let volume { avPlayer.volume = Float(max(0, min(volume, 1))) }
        avPlayer.replaceCurrentItem(with: AVPlayerItem(url: stream.url))
        await avPlayer.seek(
            to: CMTime(seconds: max(0, time - stream.origin), preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        )
        if isActive { await applySubtitleSelection() }
        if let previous, previous.server !== stream.server {
            await previous.server.stop()
        }
    }

    private func prepareStandbySession() {
        guard let session, session.file != nil else { return }
        isPreparing = true
        errorMessage = nil
        let time = session.player.currentTime
        prepareGeneration += 1
        let generation = prepareGeneration
        prepareTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.prepareGeneration == generation {
                    self.isPreparing = false
                    self.prepareTask = nil
                }
            }
            do {
                guard let stream = try await self.startStream(at: time) else { return }
                // A teardown may have cancelled this task after the stream started; adopting it would
                // resurrect an unowned stream.
                guard !Task.isCancelled, self.prepareGeneration == generation else {
                    await stream.server.stop()
                    return
                }
                await self.adopt(stream, at: time, volume: self.session?.player.volume)
                Self.logger.info("AirPlay standby session ready at \(stream.url.absoluteString, privacy: .public)")
            } catch is CancellationError {
            } catch {
                guard self.prepareGeneration == generation else { return }
                let failure = self.failureInfo(error)
                self.errorMessage = failure.message
                Self.logger.error(
                    "AirPlay preparation failed: \(error.localizedDescription, privacy: .public) status=\(failure.status ?? 0)")
            }
        }
    }

    private func enterAirPlay() async {
        guard !isActive, let session, session.file != nil else { return }
        if active == nil {
            if let prepareTask {
                await prepareTask.value
            } else {
                prepareStandbySession()
                await prepareTask?.value
            }
        }
        guard let stream = active else { return }

        let wasPlaying = session.player.isPlaying
        let startTime = session.player.currentTime
        session.player.pause()
        isExternalPlaybackActive = avPlayer.isExternalPlaybackActive
        isActive = true
        currentTime = startTime
        refreshReceiverName()

        let relative = max(0, startTime - stream.origin)
        await avPlayer.seek(
            to: CMTime(seconds: relative, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        )
        if wasPlaying { play() } else { pause() }
        if !avPlayer.isExternalPlaybackActive {
            scheduleAudioOnlyFallbackCheck()
        }
        lastLiveSettingsKey = LiveSettingsKey(from: session)
        await applySubtitleSelection()
        liveSettingsGeneration += 1
        observeLiveSettings(generation: liveSettingsGeneration)
        session.publishPlayback()
    }

    /// Runs only on the transition chain. Idempotent: duplicate disconnects don't resume or seek twice.
    private func exitAirPlay(resumeLocal: Bool) async {
        let wasActive = isActive
        // Between playlist items the stream's position belongs to the previous file.
        let wasBetweenItems = awaitsNextItem
        guard wasActive || active != nil || prepareTask != nil else { return }
        // Read playback intent from AVPlayer directly; `isPlaying` is updated via an async hop.
        let wasPlaying = avPlayer.rate != 0
        let origin = active?.origin ?? 0
        let avSeconds = avPlayer.currentTime().seconds
        let resumeTime = avSeconds.isFinite ? origin + max(0, avSeconds) : currentTime

        await teardownSession()

        if resumeLocal, wasActive, !wasBetweenItems, let session, session.file != nil {
            if resumeTime.isFinite && resumeTime > 0 {
                await session.player.seek(to: resumeTime)
            }
            if wasPlaying { session.player.play() }
            session.publishPlayback()
        }
    }

    private func teardownSession() async {
        standbyTeardownTask?.cancel()
        standbyTeardownTask = nil
        audioOnlyFallbackTask?.cancel()
        audioOnlyFallbackTask = nil
        prepareTask?.cancel()
        prepareTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        prepareGeneration += 1
        liveSettingsGeneration += 1
        debugMetrics = nil
        isPreparing = false
        isActive = false
        isExternalPlaybackActive = false
        isPlaying = false
        isFinished = false
        awaitsNextItem = false
        lastLiveSettingsKey = nil
        lastSubtitleTrackIndex = nil
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        let previous = active
        active = nil
        if let previous {
            await previous.server.stop()
        }
    }

    /// Keeps the receiver connected while the playlist's next item replaces the open file.
    func holdForNextItem() {
        guard isActive else { return }
        reloadTask?.cancel()
        reloadTask = nil
        liveSettingsGeneration += 1
        lastLiveSettingsKey = nil
        lastSubtitleTrackIndex = nil
        avPlayer.pause()
        isPlaying = false
        isFinished = false
        currentTime = 0
        awaitsNextItem = true
    }

    /// Sends the newly opened file from its player position; music follows the audio route, uncastable files
    /// end the cast.
    func castNextItem() async {
        await enqueueTransition { await $0.performCastOfNextItem() }.value
    }

    private func performCastOfNextItem() async {
        guard isActive, awaitsNextItem, let session else { return }
        guard !session.isAudioOnly else {
            await teardownSession()
            return
        }
        let time = session.player.currentTime
        do {
            guard let stream = try await startStream(at: time) else {
                await teardownSession()
                return
            }
            await adopt(stream, at: time, volume: session.player.volume)
            currentTime = time
            awaitsNextItem = false
            lastLiveSettingsKey = LiveSettingsKey(from: session)
            liveSettingsGeneration += 1
            observeLiveSettings(generation: liveSettingsGeneration)
        } catch {
            let failure = failureInfo(error)
            await teardownSession()
            errorMessage = failure.message
            Self.logger.error("AirPlay next item failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Live Settings & Subtitles

    private func observeLiveSettings(generation: Int) {
        guard isActive, generation == liveSettingsGeneration, let session else { return }
        withObservationTracking {
            _ = LiveSettingsKey(from: session)
            _ = session.player.selectedSubtitleTrackIndex
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, generation == self.liveSettingsGeneration,
                      let session = self.session else { return }
                let newKey = LiveSettingsKey(from: session)
                if newKey != self.lastLiveSettingsKey {
                    self.lastLiveSettingsKey = newKey
                    self.scheduleLiveReload()
                } else if session.player.selectedSubtitleTrackIndex != self.lastSubtitleTrackIndex {
                    await self.applySubtitleSelection()
                }
                self.observeLiveSettings(generation: generation)
            }
        }
    }

    private func scheduleLiveReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.isActive else { return }
            await self.reloadActiveSession()
        }
    }

    private func reloadActiveSession() async {
        guard isActive, let current = active else { return }
        let started = ContinuousClock.now
        let predictedTime = currentTime + (avPlayer.rate != 0 ? lastReloadSeconds : 0)
        do {
            guard let stream = try await startStream(at: predictedTime, reusing: current.server) else { return }
            guard !Task.isCancelled, isActive, active?.server === current.server else {
                await stream.server.stop()
                return
            }
            lastReloadSeconds = (ContinuousClock.now - started) / .seconds(1)
            let wasPlaying = avPlayer.rate != 0
            await adopt(stream, at: currentTime, volume: session?.player.volume)
            if wasPlaying { play() } else { pause() }
        } catch is CancellationError {
        } catch {
            let failure = failureInfo(error)
            errorMessage = failure.message
            Self.logger.error(
                "AirPlay live reload failed: \(error.localizedDescription, privacy: .public) status=\(failure.status ?? 0)")
        }
    }

    /// Mirrors the receiver's subtitle choice into the player, mapping the forced "off" track back to off.
    private func followReceiverSubtitleSelection(of item: AVPlayerItem) async {
        guard isActive, item === avPlayer.currentItem, let player = session?.player,
              let info = active?.info, !info.subtitleRenditions.isEmpty,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              isActive, item === avPlayer.currentItem
        else { return }
        let name = await item.currentMediaSelection.selectedMediaOption(in: group)?.loadPlaylistName()
        guard isActive, item === avPlayer.currentItem else { return }
        let rendition = name.flatMap { name in info.subtitleRenditions.first { $0.name == name } }
        let index = AirPlaySubtitleMapping.subtitleIndex(
            forPlaylistName: name, tracks: player.subtitleTracks,
            currentIndex: player.selectedSubtitleTrackIndex, info: info)
        guard index != player.selectedSubtitleTrackIndex else { return }
        Self.logger.info("AirPlay receiver chose subtitles \(rendition?.id ?? "off", privacy: .public)")
        // Recorded first, so the player's change isn't sent back to the receiver.
        lastSubtitleTrackIndex = index
        await player.selectSubtitleTrack(at: index)
    }

    /// Shows the player's subtitle on the receiver by switching renditions; with subtitles off, a forced
    /// track still shows.
    private func applySubtitleSelection() async {
        guard let session else { return }
        let player = session.player
        let index = player.selectedSubtitleTrackIndex
        lastSubtitleTrackIndex = index
        guard let item = avPlayer.currentItem, let info = active?.info,
              !info.subtitleRenditions.isEmpty,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              item === avPlayer.currentItem
        else { return }
        let rendition = AirPlaySubtitleMapping.rendition(
            forPlayerIndex: index, tracks: player.subtitleTracks, info: info)
        // displayName is the language; the playlist's NAME, unique in the group, comes as metadata.
        let option = await AirPlaySubtitleMapping.option(for: rendition, in: group)
        guard item === avPlayer.currentItem, index == player.selectedSubtitleTrackIndex else { return }
        item.select(option, in: group)
        Self.logger.info("AirPlay subtitles: \(rendition?.id ?? "off", privacy: .public)")
    }

    private func failureInfo(_ error: Error?) -> (status: OSStatus?, message: String) {
        let itemError = avPlayer.currentItem?.error
        let status = AirPlayReceiverError.receiverStatus(of: error)
            ?? AirPlayReceiverError.receiverStatus(of: itemError)
        let message = AirPlayReceiverError.message(
            forReceiverStatus: status, error: error ?? itemError)
        return (status, message)
    }

    private func handleFailure(_ error: Error?, item: AVPlayerItem) {
        guard isActive, item === avPlayer.currentItem else { return }
        let failure = failureInfo(error ?? item.error)
        Self.logger.error(
            "AirPlay receiver failed: \(String(describing: error ?? item.error), privacy: .public) status=\(failure.status ?? 0)")
        errorMessage = failure.message
        isPlaying = false
        session?.publishPlayback()
    }

    private func startDiagnosticsLoop() {
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let stream = self.active else { break }
                let wantsMetrics = self.session?.debugSections.contains(.airPlay) == true
                    || self.session?.showsDebugPanel == true
                if wantsMetrics,
                   let server = await stream.server.diagnostics(), !Task.isCancelled {
                    self.debugMetrics = AirPlayDebugMetrics.capture(
                        server: server, streamURL: stream.url, avPlayer: self.avPlayer, currentTime: self.currentTime
                    )
                } else {
                    self.debugMetrics = nil
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// UIKit calls the picker delegate on the main thread; main-actor isolated with no task hop.
@MainActor
private final class RoutePickerDelegate: NSObject, AVRoutePickerViewDelegate {
    private weak var controller: PhoneAirPlayController?

    init(controller: PhoneAirPlayController) {
        self.controller = controller
    }

    func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        controller?.pickerWillBeginPresentingRoutes()
    }

    func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        controller?.pickerDidEndPresentingRoutes()
    }
}

struct PhoneRoutePickerButton: UIViewRepresentable {
    let controller: PhoneAirPlayController

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        let press = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pressed(_:)))
        press.minimumPressDuration = 0
        press.cancelsTouchesInView = false
        press.delaysTouchesBegan = false
        press.delaysTouchesEnded = false
        press.delegate = context.coordinator
        container.addGestureRecognizer(press)
        attachPicker(to: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.controller = controller
        attachPicker(to: uiView)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var controller: PhoneAirPlayController?

        init(controller: PhoneAirPlayController) {
            self.controller = controller
        }

        @MainActor @objc func pressed(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                controller?.isRoutePickerPressed = true
            case .changed:
                let point = recognizer.location(in: recognizer.view)
                controller?.isRoutePickerPressed = recognizer.view?.bounds.contains(point) ?? false
            case .ended, .cancelled, .failed:
                controller?.isRoutePickerPressed = false
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    private func attachPicker(to container: UIView) {
        let picker = controller.routePickerView
        if picker.superview !== container {
            picker.removeFromSuperview()
            picker.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(picker)
            NSLayoutConstraint.activate([
                picker.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                picker.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                picker.topAnchor.constraint(equalTo: container.topAnchor),
                picker.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
    }
}

struct PhoneAirPlayOverlay: View {
    let airPlay: PhoneAirPlayController

    var body: some View {
        VStack(spacing: 12) {
            // The receiver shows nothing until playback starts, so a paused cast isn't still connecting.
            let waitsForPlay = !airPlay.isExternalPlaybackActive && !airPlay.isPlaying
            if airPlay.isExternalPlaybackActive || waitsForPlay {
                Image(systemName: "airplay.video")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text("\(waitsForPlay ? "Ready to play on" : "Playing on") \(airPlay.receiverName ?? "AirPlay")")
                    .font(.headline)
            } else {
                ProgressView()
                    .controlSize(.large)
                Text(airPlay.receiverName.map { "Connecting to \($0)…" } ?? "Connecting to AirPlay…")
                    .font(.headline)
            }
            Button(airPlay.isExternalPlaybackActive || waitsForPlay ? "Disconnect" : "Cancel") { airPlay.disconnect() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
    }
}
