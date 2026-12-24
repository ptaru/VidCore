import AppKit
import AVFoundation
import AVKit
import CoreMedia
import Foundation
import Observation
import OSLog
import SwiftUI
import VidCoreEngine

@Observable
@MainActor
final class AirPlayController {
    static let logger = Logger(subsystem: "com.player", category: "AirPlay")

    let avPlayer: AVPlayer
    /// The player being cast; a playlist hands the controller on to its next item's.
    private(set) weak var viewModel: PlayerViewModel?

    private(set) var isActive = false
    private(set) var isPreparing = false
    private(set) var isPlaying = false
    /// The cast reached the end of the item; cleared by seeking or by another stream.
    private(set) var isFinished = false
    /// A playlist is moving on: the receiver keeps the ended stream, paused, while the next item loads.
    private(set) var awaitsNextItem = false
    private(set) var isLocalPreviewOpen = false
    private(set) var isPresentingRoutePicker = false
    var showsDebugOverlay: Bool {
        viewModel?.debugOverlaySections.contains(.airPlay) == true
    }
    /// Whether diagnostics are shown: overlay, Debug Info panel, or preview window (always shows card).
    private var wantsDiagnostics: Bool {
        showsDebugOverlay || isLocalPreviewOpen || viewModel?.showsDebugInfo == true
    }
    /// Re-encodes even when the video could be copied; set by `--airplay-reencode` for performance checks.
    var forcesReencode = false
    /// The stream's diagnostics, refreshed while `wantsDiagnostics`; nil otherwise.
    private(set) var debugMetrics: AirPlayDebugMetrics?
    private(set) var currentTime: Double = 0
    private(set) var errorMessage: String?

    /// The stream AVPlayer plays, standby or live.
    @ObservationIgnored private(set) var active: ActiveStream?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var standbyTeardownTask: Task<Void, Never>?
    @ObservationIgnored private var diagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var externalPlaybackObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var timeJumpedObserver: NSObjectProtocol?
    @ObservationIgnored private var itemStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var failedToPlayObserver: NSObjectProtocol?
    @ObservationIgnored private var playedToEndObserver: NSObjectProtocol?
    @ObservationIgnored private var mediaSelectionObserver: NSObjectProtocol?
    @ObservationIgnored private var previewWindow: NSWindow?
    @ObservationIgnored private var previewCloseObserver: NSObjectProtocol?
    @ObservationIgnored private var lastLiveSettingsKey: LiveSettingsKey?
    /// How long the last live reload took to prepare, to predict where the next resumes.
    @ObservationIgnored private var lastReloadSeconds: Double = 0
    /// The player's subtitle choice last shown on, or taken from, the receiver.
    @ObservationIgnored var lastSubtitleTrackIndex: Int?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var observationGeneration: UInt64 = 0

    func reloadFinished() async {
        await reloadTask?.value
    }
    /// The one route picker for `avPlayer`; deallocating it ends an active route, so the controller owns it
    /// for life and `RoutePickerButton` only hosts it while shown.
    @ObservationIgnored private(set) var routePickerView: AVRoutePickerView!
    private(set) var isRoutePickerPressed = false
    @ObservationIgnored private var pickerMouseMonitor: Any?
    @ObservationIgnored private var routePickerDelegate: RoutePickerDelegate?

    struct ActiveStream {
        let session: AirPlaySession
        let url: URL
        let info: AirPlayHLSStreamInfo?
        let editRange: ClosedRange<Double>?
        let sourceFileName: String

        /// Source time of the stream's start.
        var origin: Double { editRange?.lowerBound ?? 0 }
        var isLoopback: Bool { url.host == "127.0.0.1" }
        func previewTitle(playing diagnostics: AirPlayDiagnostics? = nil) -> String {
            "AirPlay Preview — \(sourceFileName) (\(encodingSummary(playing: diagnostics)))"
        }

        /// Labels tracks from variants the client last requested, else from whether any variant copies.
        private func encodingSummary(playing diagnostics: AirPlayDiagnostics?) -> String {
            guard let info else { return "Re-encoded" }
            let playingVideo = diagnostics?.renditions.contains { $0.id == diagnostics?.activeVideoID && $0.requests > 0 } == true
                ? info.videoVariants.first { $0.id == diagnostics?.activeVideoID } : nil
            let playingAudio = diagnostics?.activeAudioID.flatMap { id in info.audioRenditions.first { $0.id == id } }
            let video: String = if let playingVideo {
                playingVideo.isStreamCopy
                    ? "Video: Stream Copy"
                    : "Video: Re-encoded \(Self.codecName(playingVideo.codec)) \(playingVideo.height)p"
            } else if info.videoVariants.contains(where: \.isStreamCopy) {
                "Video: Stream Copy"
            } else {
                "Video: Re-encoded \(Self.codecName(info.primary.codec))"
            }
            guard !info.audioRenditions.isEmpty else { return video }
            let audio: String = if let playingAudio {
                playingAudio.isCopy ? "Audio: Stream Copy" : "Audio: Re-encoded AAC \(playingAudio.channels)ch"
            } else if info.audioRenditions.contains(where: \.isCopy) {
                "Audio: Stream Copy"
            } else {
                "Audio: Re-encoded AAC"
            }
            return "\(video), \(audio)"
        }

        private static func codecName(_ tag: String) -> String {
            tag.hasPrefix("avc") ? "H.264" : "HEVC"
        }
    }

    private struct LiveSettingsKey: Equatable {
        let picture: VideoPictureAdjustments
        let geometry: VideoGeometryOverrides
        let videoTrackIndex: Int
        let audioTrackIndex: Int
        let editRange: ClosedRange<Double>?
        /// The text tracks offered: loading a sidecar adds one.
        let subtitleTrackIDs: [Int]
        /// The delay baked into every track's cues; choosing a track only switches renditions.
        let subtitleDelay: Double

        @MainActor
        init(from viewModel: PlayerViewModel) {
            var normalizedPicture = viewModel.player.pictureAdjustments
            normalizedPicture.comparison = .off
            normalizedPicture.processing.hdrTargetPeakNits = 0
            self.picture = normalizedPicture
            self.geometry = viewModel.player.geometryOverrides
            self.videoTrackIndex = viewModel.player.selectedVideoTrackIndex
            self.audioTrackIndex = viewModel.player.selectedAudioTrackIndex
            self.editRange = viewModel.editRange
            let player = viewModel.player
            let tracks = player.airPlaySubtitleTracks
            self.subtitleTrackIDs = tracks.map(\.info.id)
            self.subtitleDelay = player.subtitleDelay
        }
    }

    var isStreamCopy: Bool {
        get async { active?.info?.isStreamCopy ?? false }
    }

    func ownsWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return previewWindow === window
    }

    init(viewModel: PlayerViewModel) {
        self.viewModel = viewModel
        let player = AVPlayer()
        player.allowsExternalPlayback = true
        player.automaticallyWaitsToMinimizeStalling = true
        self.avPlayer = player
        installObservers()

        let picker = AVRoutePickerView()
        picker.player = player
        picker.isRoutePickerButtonBordered = false
        // RoutePickerButton draws an SF Symbol matching the other controls; the picker only takes clicks.
        for state in [AVRoutePickerView.ButtonState.normal, .normalHighlighted, .active, .activeHighlighted] {
            picker.setRoutePickerButtonColor(.clear, for: state)
        }
        let delegate = RoutePickerDelegate(controller: self)
        picker.delegate = delegate
        self.routePickerDelegate = delegate
        self.routePickerView = picker
        installPickerMouseMonitor()
    }

    /// Watches picker clicks without consuming them to mirror the other buttons' pressed state.
    private func installPickerMouseMonitor() {
        pickerMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let picker = self.routePickerView else { return }
                if event.type == .leftMouseUp {
                    self.isRoutePickerPressed = false
                } else if let window = picker.window, event.window === window {
                    let point = picker.convert(event.locationInWindow, from: nil)
                    self.isRoutePickerPressed = picker.bounds.contains(point)
                }
            }
            return event
        }
    }

    func pickerWillBeginPresentingRoutes() {
        isPresentingRoutePicker = true
        isRoutePickerPressed = false
        standbyTeardownTask?.cancel()
        standbyTeardownTask = nil
        guard !isActive, active == nil, prepareTask == nil else { return }
        prepareStandbySession()
    }

    func pickerDidEndPresentingRoutes() {
        isPresentingRoutePicker = false
        guard !isActive else { return }
        standbyTeardownTask?.cancel()
        standbyTeardownTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, !self.avPlayer.isExternalPlaybackActive else { return }
            await self.teardownSession()
        }
    }

    func play() {
        guard isActive, !awaitsNextItem else { return }
        if isFinished || isAtEnd(avPlayer.currentTime().seconds),
           let start = viewModel?.player.playbackRange.lowerBound {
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
        if let rate = viewModel?.playbackRate, rate != 1.0 {
            avPlayer.rate = Float(rate)
        }
        isPlaying = true
    }

    func pause() {
        guard isActive else { return }
        avPlayer.pause()
        isPlaying = false
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func seek(to absoluteSeconds: Double) async {
        guard isActive, !awaitsNextItem else { return }
        let rel = max(0, absoluteSeconds - (active?.origin ?? 0))
        // Seeking a finished cast to its end again plays nothing, so no new end would be reported.
        isFinished = isFinished && isAtEnd(rel)
        let target = CMTime(seconds: rel, preferredTimescale: 600)
        await avPlayer.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = absoluteSeconds
    }

    func setRate(_ rate: Double) {
        guard isActive, isPlaying else { return }
        avPlayer.rate = Float(rate)
    }

    func setVolume(_ volume: Double) {
        avPlayer.volume = Float(max(0, min(volume, 1)))
    }

    func disconnect() {
        guard isActive || isLocalPreviewOpen || active != nil || prepareTask != nil else { return }
        Task { await disconnectAsync() }
    }

    func disconnectAsync() async {
        guard isActive || isLocalPreviewOpen || active != nil || prepareTask != nil else { return }
        await exitAirPlay(resumeLocal: isActive)
    }

    func toggleLocalPreview() {
        if isLocalPreviewOpen || isActive {
            disconnect()
            return
        }
        guard !isPreparing else { return }
        prepareTask = Task { [weak self] in
            do {
                try await self?.startLocalSession(showWindow: true, loopbackOnly: false)
            } catch is CancellationError {
                // Handled inside startLocalSession.
            } catch {
                self?.errorMessage = error.localizedDescription
                Self.logger.error("AirPlay local preview failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func startLocalSession(showWindow: Bool = true, loopbackOnly: Bool = false) async throws {
        guard !isActive, !isPreparing, let viewModel else { return }
        isPreparing = true
        errorMessage = nil
        let time = viewModel.player.currentTime
        let stream: ActiveStream?
        do {
            stream = try await startStream(at: time, loopbackOnly: loopbackOnly, fallsBackToLoopback: true)
        } catch {
            isPreparing = false
            prepareTask = nil
            throw error
        }
        isPreparing = false
        prepareTask = nil
        guard let stream else { return }
        await adopt(stream, at: time, volume: viewModel.volume)
        guard !Task.isCancelled, active?.session === stream.session, !(self.viewModel?.didCleanup ?? true) else { return }
        if showWindow {
            presentPreviewWindow(title: stream.previewTitle())
        }
        await enterAirPlay()
    }

    func close() {
        if let pickerMouseMonitor {
            NSEvent.removeMonitor(pickerMouseMonitor)
            self.pickerMouseMonitor = nil
        }
        removeObservers()
        let session = resetSession()
        if let session {
            Task { await session.stop() }
        }
    }

    // MARK: - Private

    private func installObservers() {
        externalPlaybackObserver = avPlayer.observe(\.isExternalPlaybackActive, options: [.old, .new]) { [weak self] player, change in
            let active = player.isExternalPlaybackActive
            let wasActive = change.oldValue ?? false
            guard active != wasActive else { return }
            Task { @MainActor [weak self] in
                await self?.handleExternalPlaybackChange(active: active)
            }
        }
        timeControlObserver = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor [weak self] in
                self?.isPlaying = playing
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
                self?.handleReceiverFailure(error, item: item)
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
            guard let item = notification.object as? AVPlayerItem else { return }
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                self?.handleReceiverFailure(error, item: item)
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
            }
        }
        timeJumpedObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Only the item crosses into the main actor's isolation, not the notification.
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, self.isActive, !self.awaitsNextItem, let item,
                      item === self.avPlayer.currentItem
                else { return }
                let origin = self.active?.origin ?? 0
                let seconds = item.currentTime().seconds
                if seconds.isFinite {
                    self.currentTime = origin + max(0, seconds)
                }
            }
        }
    }

    private func removeObservers() {
        externalPlaybackObserver?.invalidate()
        externalPlaybackObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        if let mediaSelectionObserver {
            NotificationCenter.default.removeObserver(mediaSelectionObserver)
            self.mediaSelectionObserver = nil
        }
        if let failedToPlayObserver {
            NotificationCenter.default.removeObserver(failedToPlayObserver)
            self.failedToPlayObserver = nil
        }
        if let playedToEndObserver {
            NotificationCenter.default.removeObserver(playedToEndObserver)
            self.playedToEndObserver = nil
        }
        if let timeJumpedObserver {
            NotificationCenter.default.removeObserver(timeJumpedObserver)
            self.timeJumpedObserver = nil
        }
        if let timeObserver {
            avPlayer.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
    }

    private func makeConfiguration(from viewModel: PlayerViewModel, sourceURL: URL) -> AirPlayStreamConfiguration {
        let player = viewModel.player
        let videoIndex = player.videoTracks.indices.contains(player.selectedVideoTrackIndex)
            ? player.videoTracks[player.selectedVideoTrackIndex].streamIndex : -1
        let audioIndex = player.audioTracks.indices.contains(player.selectedAudioTrackIndex)
            ? player.audioTracks[player.selectedAudioTrackIndex].streamIndex : -1
        return AirPlayStreamConfiguration(
            sourceURL: sourceURL,
            duration: viewModel.duration,
            editRange: viewModel.editRange,
            videoStreamIndex: videoIndex,
            audioStreamIndex: audioIndex,
            picture: player.pictureAdjustments,
            geometry: player.geometryOverrides,
            // Paced like playback: export's software VP9 is faster than real time but costs far more CPU and memory.
            hardware: .preferences(forExport: false),
            forceReencode: forcesReencode,
            subtitleTracks: player.airPlaySubtitleTracks,
            warmsEncodedFallback: Preferences.airPlayWarmsEncodedFallback,
            ladder: Preferences.airPlayLadder
        )
    }

    /// Builds and serves a stream from source time `time`, reusing what it can of `previous`; stops on
    /// failure or cancellation.
    private func startStream(
        at time: Double, loopbackOnly: Bool, fallsBackToLoopback: Bool, reusing previous: AirPlaySession? = nil
    ) async throws -> ActiveStream? {
        guard let viewModel, let sourceURL = viewModel.player.sourceURL else { return nil }
        let configuration = makeConfiguration(from: viewModel, sourceURL: sourceURL)
        let session = AirPlaySession(configuration: configuration, reusing: previous)
        do {
            let url = try await session.start(
                initialTime: time, loopbackOnly: loopbackOnly, fallsBackToLoopback: fallsBackToLoopback)
            try Task.checkCancellation()
            return ActiveStream(
                session: session, url: url, info: await session.streamInfo,
                editRange: configuration.editRange, sourceFileName: sourceURL.lastPathComponent)
        } catch {
            await session.stop()
            throw error
        }
    }

    /// Makes AVPlayer play `stream` from source time `time`, and stops the stream it replaces.
    private func adopt(_ stream: ActiveStream, at time: Double, volume: Double?) async {
        let previous = active
        active = stream
        isFinished = false
        // A loop for the previous stream may have ended with it.
        startDiagnosticsLoop()
        if let volume {
            avPlayer.volume = Float(max(0, min(volume, 1)))
        }
        avPlayer.replaceCurrentItem(with: AVPlayerItem(url: stream.url))
        previewWindow?.title = stream.previewTitle()
        await avPlayer.seek(
            to: CMTime(seconds: max(0, time - stream.origin), preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero)
        guard !Task.isCancelled, active?.session === stream.session else {
            if let previous, previous.session !== stream.session {
                await previous.session.stop()
            }
            return
        }
        if isActive {
            await applySubtitleSelection()
            guard !Task.isCancelled, active?.session === stream.session else {
                if let previous, previous.session !== stream.session {
                    await previous.session.stop()
                }
                return
            }
        }
        if let previous, previous.session !== stream.session {
            await previous.session.stop()
        }
    }

    private func presentPreviewWindow(title: String) {
        closePreviewWindow()
        let playerView = AVPlayerView()
        playerView.player = avPlayer
        // Inline, not floating: on macOS 27 a floating panel cancels its fade timer while hovered and never re-arms it.
        playerView.controlsStyle = .inline

        if let contentOverlay = playerView.contentOverlayView {
            let hosting = NSHostingView(rootView: AirPlayPreviewDebugOverlay(controller: self))
            hosting.frame = contentOverlay.bounds
            hosting.autoresizingMask = [.width, .height]
            contentOverlay.addSubview(hosting)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = playerView
        window.center()

        previewCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.previewWindow = nil
                self.isLocalPreviewOpen = false
                if let observer = self.previewCloseObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self.previewCloseObserver = nil
                }
                self.disconnect()
            }
        }

        previewWindow = window
        isLocalPreviewOpen = true
        window.makeKeyAndOrderFront(nil)
    }

    private func closePreviewWindow() {
        if let observer = previewCloseObserver {
            NotificationCenter.default.removeObserver(observer)
            previewCloseObserver = nil
        }
        previewWindow?.close()
        previewWindow = nil
        isLocalPreviewOpen = false
    }

    private func startDiagnosticsLoop() {
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let stream = self.active else { break }
                guard self.wantsDiagnostics else {
                    self.debugMetrics = nil
                    if self.previewWindow != nil, let server = await stream.session.diagnostics(), !Task.isCancelled {
                        self.updatePreviewTitle(stream, playing: server)
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                guard let metrics = await self.captureDebugMetrics(of: stream) else { break }
                guard !Task.isCancelled else { break }
                self.debugMetrics = metrics
                self.updatePreviewTitle(stream, playing: metrics.server)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func updatePreviewTitle(_ stream: ActiveStream, playing server: AirPlayDiagnostics) {
        guard let window = previewWindow, active?.session === stream.session else { return }
        let title = stream.previewTitle(playing: server)
        if window.title != title { window.title = title }
    }

    func captureDebugMetrics() async -> AirPlayDebugMetrics? {
        guard let active else { return nil }
        return await captureDebugMetrics(of: active)
    }

    private func captureDebugMetrics(of stream: ActiveStream) async -> AirPlayDebugMetrics? {
        guard let server = await stream.session.diagnostics() else { return nil }
        return AirPlayDebugMetrics.capture(
            server: server, streamURL: stream.url, avPlayer: avPlayer, currentTime: currentTime)
    }

    /// Prepares a session while the route picker is open, so AVPlayer has a stream for the chosen receiver.
    private func prepareStandbySession() {
        guard let viewModel else { return }
        isPreparing = true
        errorMessage = nil
        let time = viewModel.player.currentTime
        let volume = viewModel.volume
        prepareTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let stream = try await self.startStream(at: time, loopbackOnly: false, fallsBackToLoopback: false) {
                    await self.adopt(stream, at: time, volume: volume)
                    Self.logger.info("AirPlay standby session ready at \(stream.url.absoluteString, privacy: .public)")
                }
            } catch is CancellationError {
                // Whoever cancelled owns the state now.
                return
            } catch {
                self.errorMessage = error.localizedDescription
                Self.logger.error("AirPlay preparation failed: \(error.localizedDescription, privacy: .public)")
            }
            self.isPreparing = false
            self.prepareTask = nil
        }
    }

    private func handleExternalPlaybackChange(active: Bool) async {
        if active {
            standbyTeardownTask?.cancel()
            standbyTeardownTask = nil
            await enterAirPlay()
        } else if isActive {
            await exitAirPlay(resumeLocal: true)
        }
    }

    private func enterAirPlay() async {
        guard !isActive, let viewModel, !viewModel.didCleanup else { return }
        if active == nil {
            if let prepareTask {
                await prepareTask.value
            } else {
                prepareStandbySession()
                await prepareTask?.value
            }
        }
        guard !Task.isCancelled, !viewModel.didCleanup, let stream = active else { return }

        let wasPlaying = viewModel.player.isPlaying
        let startTime = viewModel.player.currentTime
        viewModel.player.pause()
        isActive = true
        currentTime = startTime

        let rel = max(0, startTime - stream.origin)
        await avPlayer.seek(to: CMTime(seconds: rel, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        guard !Task.isCancelled, !viewModel.didCleanup, active?.session === stream.session else { return }
        if wasPlaying {
            play()
        } else {
            pause()
        }
        lastLiveSettingsKey = LiveSettingsKey(from: viewModel)
        await applySubtitleSelection()
        guard !Task.isCancelled, !viewModel.didCleanup, active?.session === stream.session else { return }
        observationGeneration &+= 1
        observeLiveSettings(generation: observationGeneration)
        NowPlayingManager.shared.update(from: viewModel)
    }

    /// Moves the cast to the next playlist item's player, before that item loads.
    func handOver(to next: PlayerViewModel) {
        viewModel = next
        reloadTask?.cancel()
        reloadTask = nil
        observationGeneration &+= 1
        lastLiveSettingsKey = nil
        lastSubtitleTrackIndex = nil
        avPlayer.pause()
        isPlaying = false
        isFinished = false
        currentTime = 0
        awaitsNextItem = true
    }

    /// Sends the item `handOver` moved to; if it cannot be cast, AirPlay ends and the item plays locally.
    func castNextItem() async {
        guard isActive, awaitsNextItem, let viewModel, let current = active else { return }
        let time = viewModel.player.currentTime
        do {
            guard let stream = try await startStream(
                at: time, loopbackOnly: current.isLoopback, fallsBackToLoopback: false) else {
                await teardownSession()
                return
            }
            guard !Task.isCancelled, isActive, awaitsNextItem, self.viewModel === viewModel else {
                await stream.session.stop()
                return
            }
            await adopt(stream, at: time, volume: viewModel.volume)
            guard !Task.isCancelled, isActive, active?.session === stream.session,
                  self.viewModel === viewModel else { return }
            currentTime = time
            awaitsNextItem = false
            lastLiveSettingsKey = LiveSettingsKey(from: viewModel)
            observationGeneration &+= 1
            observeLiveSettings(generation: observationGeneration)
        } catch {
            // Cancelled by a further skip, whose item takes the cast over.
            guard !Task.isCancelled, self.viewModel === viewModel else { return }
            Self.logger.error("AirPlay next item failed: \(error.localizedDescription, privacy: .public)")
            await teardownSession()
            errorMessage = error.localizedDescription
        }
    }

    private func observeLiveSettings(generation: UInt64) {
        guard isActive, observationGeneration == generation, let viewModel else { return }
        withObservationTracking {
            _ = LiveSettingsKey(from: viewModel)
            _ = viewModel.player.selectedSubtitleTrackIndex
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.observationGeneration == generation,
                      let viewModel = self.viewModel else { return }
                let newKey = LiveSettingsKey(from: viewModel)
                if newKey != self.lastLiveSettingsKey {
                    self.lastLiveSettingsKey = newKey
                    self.scheduleLiveReload()
                } else if viewModel.player.selectedSubtitleTrackIndex != self.lastSubtitleTrackIndex {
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

    /// Replaces the live stream while the old plays on; predicts start from last reload's duration and reuses
    /// unchanged parts.
    private func reloadActiveSession() async {
        guard isActive, let current = active else { return }
        let started = ContinuousClock.now
        let predictedTime = currentTime + (isPlaying ? lastReloadSeconds : 0)
        do {
            guard let stream = try await startStream(
                at: predictedTime, loopbackOnly: current.isLoopback, fallsBackToLoopback: false,
                reusing: current.session) else { return }
            guard !Task.isCancelled, isActive else {
                await stream.session.stop()
                return
            }
            lastReloadSeconds = (ContinuousClock.now - started) / .seconds(1)
            let wasPlaying = isPlaying
            await adopt(stream, at: currentTime, volume: viewModel?.volume)
            if wasPlaying {
                play()
            } else {
                pause()
            }
            Self.logger.info("AirPlay session reloaded (streamCopy=\(stream.info?.isStreamCopy ?? false))")
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
            Self.logger.error("AirPlay live reload failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func handleReceiverFailure(_ error: Error?, item: AVPlayerItem) {
        guard isActive, item === avPlayer.currentItem else { return }
        let status = AirPlayReceiverError.receiverStatus(of: error)
        Self.logger.error("AirPlay receiver failed: \(String(describing: error), privacy: .public) status=\(status ?? 0)")
        errorMessage = AirPlayReceiverError.message(forReceiverStatus: status, error: error)
    }

    func dismissNotices() {
        errorMessage = nil
    }

    private func exitAirPlay(resumeLocal: Bool) async {
        let wasPlaying = isPlaying
        // Between playlist items the stream's position belongs to the previous file.
        let resumeLocal = resumeLocal && !awaitsNextItem
        let origin = active?.origin ?? 0
        let avSeconds = avPlayer.currentTime().seconds
        let resumeTime = avSeconds.isFinite ? origin + max(0, avSeconds) : currentTime

        await teardownSession()

        if resumeLocal, let viewModel, !viewModel.didCleanup, !Task.isCancelled {
            await viewModel.player.seek(to: resumeTime)
            guard !viewModel.didCleanup, !Task.isCancelled else { return }
            if wasPlaying {
                viewModel.player.play()
            }
            NowPlayingManager.shared.update(from: viewModel)
        }
    }

    private func teardownSession() async {
        await resetSession()?.stop()
    }

    /// Cancels pending work, clears stream state, and returns the session for the caller to stop.
    private func resetSession() -> AirPlaySession? {
        prepareTask?.cancel()
        prepareTask = nil
        reloadTask?.cancel()
        reloadTask = nil
        observationGeneration &+= 1
        standbyTeardownTask?.cancel()
        standbyTeardownTask = nil
        lastLiveSettingsKey = nil
        lastSubtitleTrackIndex = nil
        closePreviewWindow()
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        debugMetrics = nil
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        let session = active?.session
        active = nil
        isActive = false
        isPreparing = false
        isPlaying = false
        isFinished = false
        awaitsNextItem = false
        return session
    }

}

/// AVKit calls the delegate on the main thread.
@MainActor
private final class RoutePickerDelegate: NSObject, AVRoutePickerViewDelegate {
    private weak var controller: AirPlayController?

    init(controller: AirPlayController) {
        self.controller = controller
    }

    nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        Task { @MainActor [weak self] in
            self?.controller?.pickerWillBeginPresentingRoutes()
        }
    }

    nonisolated func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        Task { @MainActor [weak self] in
            self?.controller?.pickerDidEndPresentingRoutes()
        }
    }
}
