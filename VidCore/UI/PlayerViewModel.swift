import AppKit
import Foundation
import Observation
import SwiftUI
import VidCoreEngine

@Observable
@MainActor
class PlayerViewModel {
    // MARK: - Player

    let player = MediaPlayer(buffers: .auto)
    private(set) var url: URL
    var albumCover: CGImage?
    let lyrics = PlaybackLyrics()
    var isAudioOnly: Bool { player.decoder.map { $0.selectedVideoStreamIndex < 0 } ?? false }

    // MARK: - UI State

    var isTrimming = false
    var showsDebugInfo = false
    var debugOverlaySections: Set<DebugSection> = DebugSection.launchOverlaySections()
    @ObservationIgnored weak var undoManager: UndoManager?
    /// The trim in effect when the trim bar opened, restored on cancel.
    @ObservationIgnored private(set) var editRangeBeforeTrim: ClosedRange<Double>?

    /// The trimmed span, nil for the whole file. Edits stay in memory; the file is untouched.
    var editRange: ClosedRange<Double>? { player.editRange }

    // MARK: - Edits and Undo

    /// Edits as last saved or loaded; saving never reloads the file or clears undo, so undoing past a save
    /// marks the window edited again.
    var cleanEdits = PlayerEdits()
    /// The edits as loaded, before any change.
    @ObservationIgnored var baselineEdits = PlayerEdits()
    /// The edits the newest undo step returns from.
    @ObservationIgnored var committedEdits = PlayerEdits()
    @ObservationIgnored var editCommitTask: Task<Void, Never>?
    @ObservationIgnored var saveTask: Task<Void, Never>?
    @ObservationIgnored var isRestoringVideoTrack = false

    /// Whether file-changing edits differ from last save; delays undo but don't count.
    var isEdited: Bool { !currentEdits.changesSameOutput(as: cleanEdits) }

    /// Whether to show and ask about unsaved edits; false when edit tracking is off in Settings.
    var warnsAboutEdits: Bool { isEdited && Preferences.warnAboutUnsavedEdits }

    /// The window's edits now. An open trim bar counts as the trim it opened with.
    var currentEdits: PlayerEdits {
        PlayerEdits(
            editRange: isTrimming ? editRangeBeforeTrim : player.editRange,
            geometry: player.geometryOverrides,
            picture: PlayerEdits.editable(player.pictureAdjustments),
            videoTrackID: player.selectedVideoTrackID,
            delays: PlayerEdits.Delays(
                audio: player.audioDelay, subtitle: player.subtitleDelay,
                secondarySubtitle: player.secondarySubtitleDelay))
    }

    var canBeginTrim: Bool {
        guard !isTrimming, !discMenuActive, !isSwitchingDiscTitle, !player.isSwitchingVideoTrack,
              videoInfo != nil, duration.isFinite, duration > 0 else { return false }
        switch playbackState {
        case .ready, .playing, .paused, .finished: return true
        default: return false
        }
    }

    var exportController: ExportController?
    /// Save in progress from the save panel until finished; the window owns it so nothing else keeps it alive.
    var savingController: ExportController?
    var stemExport: StemExport?

    var canExport: Bool {
        url.isFileURL && !discMenuActive && !isSwitchingDiscTitle && videoInfo != nil && duration.isFinite && duration > 0
            && exportController == nil && savingController == nil
    }

    func beginExport() {
        guard canExport else { return }
        pause()
        exportController = ExportController(viewModel: self)
    }

    /// Opens the trim bar on the whole file, starting from the current trim.
    func beginTrim() {
        guard canBeginTrim else { return }
        pause()
        editRangeBeforeTrim = player.editRange
        player.setEditRange(nil)
        isTrimming = true
    }

    /// Closes the trim bar, applying `range` as an undoable edit, or restoring the previous trim when nil.
    func endTrim(applying range: ClosedRange<Double>?, commits: Bool = true) {
        guard isTrimming else { return }
        let previous = editRangeBeforeTrim
        player.setEditRange(range ?? previous)
        editRangeBeforeTrim = nil
        isTrimming = false
        if commits { commitEdits() }
    }

    func revertTrim() {
        guard !isTrimming, player.editRange != nil else { return }
        player.setEditRange(nil)
        commitEdits()
    }

    var isScrubbing: Bool = false
    private(set) var userManuallyPaused: Bool = false
    private(set) var isKeySeeking = false
    private(set) var isKeyFrameStepping = false
    /// Where skips and key seeks add up to until their seek lands.
    private(set) var pendingSeekTarget: Double?
    private var seekGeneration: UInt64 = 0
    private let trackpadScrubber = TrackpadScrubber()
    var isTrackpadScrubbing: Bool { trackpadScrubber.isTracking }
    var trackpadPosition: Double? { trackpadScrubber.position }
    @ObservationIgnored private var videoAdjustmentsPanel: NSPanel?
    @ObservationIgnored lazy var pictureInPicture = PlayerPictureInPicture(viewModel: self)
    @ObservationIgnored lazy var airPlay = AirPlayController(viewModel: self)
    let subtitleSearch = SubtitleSearchModel()

    // MARK: - Passthrough Properties

    var playbackState: PlaybackState { player.state }
    var currentFrame: VideoFrame? { player.currentFrame }
    var currentTime: Double {
        get { airPlay.isActive ? airPlay.currentTime : player.currentTime }
        set { /* Only settable during scrubbing for UI purposes */ }
    }
    /// A skip's target from the click, before the decoder has its picture, so rapid clicks register at once.
    var displayedTime: Double { pendingSeekTarget ?? currentTime }
    var duration: Double { player.duration }
    var videoInfo: VideoInfo? { player.videoInfo }
    var isPlaying: Bool { airPlay.isActive ? airPlay.isPlaying : player.isPlayingOrResuming }

    var playbackRate: Double {
        get { player.playbackRate }
        set {
            player.playbackRate = newValue
            airPlay.setRate(newValue)
            NowPlayingManager.shared.update(from: self)
        }
    }

    var audioDelay: Double {
        get { player.audioDelay }
        set { player.audioDelay = newValue }
    }

    var subtitleDelay: Double {
        get { player.subtitleDelay }
        set { player.subtitleDelay = newValue }
    }

    /// Sync offset of the selected external audio track; nil while the container's audio plays.
    var externalAudioOffset: Double? { player.externalAudioOffset }

    var externalAudioOffsetBinding: Binding<Double> {
        Binding(get: { self.player.externalAudioOffset ?? 0 },
                set: { self.player.setExternalAudioOffset($0) })
    }

    func adjustExternalAudioOffset(by delta: Double) {
        guard let offset = externalAudioOffset else { return }
        player.setExternalAudioOffset(((offset + delta) * 1000).rounded() / 1000)
    }

    func adjustAudioDelay(by delta: Double) {
        audioDelay = ((audioDelay + delta) * 1000).rounded() / 1000
    }

    func adjustSubtitleDelay(by delta: Double, secondary: Bool = false) {
        let delay = secondary ? player.secondarySubtitleDelay : subtitleDelay
        let adjusted = ((delay + delta) * 1000).rounded() / 1000
        if secondary {
            player.secondarySubtitleDelay = adjusted
        } else {
            subtitleDelay = adjusted
        }
    }

    var geometryOverrides: VideoGeometryOverrides {
        get { player.geometryOverrides }
        set { player.geometryOverrides = newValue }
    }

    func rotateClockwise() {
        var next = geometryOverrides
        next.rotationQuarterTurns += 1
        geometryOverrides = next
        commitEdits()
    }

    func rotateCounterclockwise() {
        var next = geometryOverrides
        next.rotationQuarterTurns -= 1
        geometryOverrides = next
        commitEdits()
    }

    func toggleFlipHorizontal() {
        var next = geometryOverrides
        next.flipHorizontal.toggle()
        geometryOverrides = next
        commitEdits()
    }

    func toggleFlipVertical() {
        var next = geometryOverrides
        next.flipVertical.toggle()
        geometryOverrides = next
        commitEdits()
    }

    func resetVideoGeometry() {
        geometryOverrides = VideoGeometryOverrides()
        commitEdits()
    }

    func showVideoAdjustments() {
        let parent = NSApp.keyWindow
        if let videoAdjustmentsPanel {
            if let parent, parent !== videoAdjustmentsPanel, videoAdjustmentsPanel.parent == nil {
                parent.addChildWindow(videoAdjustmentsPanel, ordered: .above)
            }
            videoAdjustmentsPanel.makeKeyAndOrderFront(nil)
            return
        }

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered, defer: false
        )
        panel.title = "Video Adjustments"
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.contentViewController = NSHostingController(
            rootView: VideoAdjustmentsView(player: player, viewModel: self).frame(width: 410, height: 555)
        )
        if let parent, let visible = parent.screen?.visibleFrame {
            let x = max(visible.minX, min(parent.frame.maxX + 8, visible.maxX - panel.frame.width))
            let y = min(visible.maxY, max(visible.minY + panel.frame.height, parent.frame.maxY))
            panel.setFrameTopLeftPoint(NSPoint(x: x, y: y))
            parent.addChildWindow(panel, ordered: .above)
        } else {
            panel.center()
        }
        videoAdjustmentsPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: - Screenshots

    var includeSubtitlesInScreenshots: Bool {
        get { UserDefaults.standard.bool(forKey: Preferences.Key.includeSubtitlesInScreenshots) }
        set { UserDefaults.standard.set(newValue, forKey: Preferences.Key.includeSubtitlesInScreenshots) }
    }

    func saveScreenshot() async {
        guard let screenshot = await player.captureScreenshot(
            includeSubtitles: includeSubtitlesInScreenshots)
        else { return }
        ScreenshotService.saveScreenshot(screenshot, suggestedBaseName: screenshotBaseName)
    }

    func copyScreenshot() async {
        guard let screenshot = await player.captureScreenshot(
            includeSubtitles: includeSubtitlesInScreenshots)
        else { return }
        ScreenshotService.copyScreenshot(screenshot)
    }

    private var screenshotBaseName: String {
        ScreenshotEncoder.baseName(for: url, at: currentTime)
    }

    var volume: Double {
        get { player.volume }
        set {
            player.volume = newValue
            airPlay.setVolume(newValue)
            Preferences.recordVolume(player.volume)
        }
    }

    var volumeSlider: Double {
        get { VolumeCurve.slider(fromGain: player.volume) }
        set { volume = VolumeCurve.gain(fromSlider: newValue) }
    }

    private var preMuteVolumeSlider: Double = 1.0

    func toggleMute() {
        if volume > 0 {
            preMuteVolumeSlider = volumeSlider
            volume = 0
        } else {
            let restore = preMuteVolumeSlider > 0 ? preMuteVolumeSlider : 1.0
            volumeSlider = restore
        }
    }

    // MARK: - Initialization

    struct WindowSizeRequest: Equatable {
        /// Multiple of the video size; `.infinity` fills the screen.
        let scale: Double
        /// Audio windows: grow, animated, to at least this content height; `scale` is ignored.
        var minimumHeight: Double? = nil
        let id = UUID()
    }

    var windowSizeRequest: WindowSizeRequest?

    var isWindowDragTarget = false

    /// The picture's displayed size at one video pixel per point, after aspect ratio, crop and rotation.
    var videoNaturalSize: CGSize? {
        guard let info = player.videoInfo else { return nil }
        let geometry = player.effectiveDisplayGeometry
        let height = geometry.screenshotHeight(width: info.width, height: info.height)
        guard height.isFinite, height > 0, geometry.aspectRatio.isFinite, geometry.aspectRatio > 0 else { return nil }
        return CGSize(width: height * geometry.aspectRatio, height: height)
    }

    func sizeWindowToVideo(scale: Double) {
        windowSizeRequest = WindowSizeRequest(scale: scale)
    }

    func growWindow(toContentHeight height: Double) {
        windowSizeRequest = WindowSizeRequest(scale: 1, minimumHeight: height)
    }

    init(url: URL) {
        self.url = url
        if let volume = Preferences.initialVolume { player.volume = volume }
        player.pictureAdjustments.deinterlace = appliedDefaults.deinterlace
        player.pictureAdjustments.processing = appliedDefaults.processing
        player.subtitleAppearance = appliedDefaults.subtitles
        player.secondarySubtitleAppearance = appliedDefaults.secondarySubtitles
        observeEdits()
        observeDefaults()
    }

    // MARK: - Live Settings

    /// Settings values this window last took on; later Settings changes move an option only where the window
    /// still has this value.
    struct AppliedDefaults {
        var processing: VideoProcessingSettings
        var deinterlace: VideoDeinterlaceSettings
        var subtitles: SubtitleAppearance
        var secondarySubtitles: SubtitleAppearance
    }

    @ObservationIgnored private var appliedDefaults = AppliedDefaults(
        processing: Preferences.processing,
        deinterlace: Preferences.deinterlace,
        subtitles: Preferences.subtitleAppearance(secondary: false),
        secondarySubtitles: Preferences.subtitleAppearance(secondary: true))
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var defaultsChangePending = false
    /// Stem model and compute units last handed to the player, so other settings changes skip the folder scan.
    @ObservationIgnored private var appliedStemSettings: String?

    private func observeDefaults() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Settings writes come in bursts (one per key); apply them once.
                guard let self, !self.defaultsChangePending else { return }
                self.defaultsChangePending = true
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.defaultsChangePending = false
                    self.applyDefaultsChange()
                }
            }
        }
    }

    func applyDefaultsChange() {
        guard !didCleanup else { return }
        let stemSettings = "\(StemPreferences.isEnabled)#\(StemPreferences.modelName ?? "")"
        if stemSettings != appliedStemSettings {
            appliedStemSettings = stemSettings
            Task { await StemPreferences.apply(to: player) }
        }
        resolveBaseProcessing()
        let new = AppliedDefaults(
            processing: effectiveBaseProcessing,
            deinterlace: Preferences.deinterlace,
            subtitles: Preferences.subtitleAppearance(secondary: false),
            secondarySubtitles: Preferences.subtitleAppearance(secondary: true))
        let old = appliedDefaults
        appliedDefaults = new

        var picture = player.pictureAdjustments
        picture.processing = SettingsMerge.merge(picture.processing, from: old.processing, to: new.processing)
        picture.deinterlace = SettingsMerge.merge(picture.deinterlace, from: old.deinterlace, to: new.deinterlace)
        if picture != player.pictureAdjustments {
            // Not an edit: move the undo and saved snapshots along so it isn't recorded as one.
            shiftEditSnapshots(from: old, to: new)
            player.pictureAdjustments = picture
        }
        let subtitles = SettingsMerge.merge(player.subtitleAppearance, from: old.subtitles, to: new.subtitles)
        if subtitles != player.subtitleAppearance { player.subtitleAppearance = subtitles }
        let secondary = SettingsMerge.merge(
            player.secondarySubtitleAppearance, from: old.secondarySubtitles, to: new.secondarySubtitles)
        if secondary != player.secondarySubtitleAppearance { player.secondarySubtitleAppearance = secondary }
    }

    // MARK: - Video Loading

    private(set) var processingProfileName: String?
    private(set) var activeProfileID: UUID?
    private var baseProcessing: VideoProcessingSettings = Preferences.processing
    private var profileChosenInWindow = false
    private var currentDisplayID: String?

    var effectiveBaseProcessing: VideoProcessingSettings {
        if let id = currentDisplayID, let cal = Preferences.calibration(forDisplayID: id) {
            return cal.applied(to: baseProcessing)
        }
        return baseProcessing
    }

    /// Precedence: profile chosen in window, else first matching profile for video, else Settings (deleted
    /// profile falls back).
    private func resolveBaseProcessing() {
        let profiles = Preferences.processingProfiles
        let profile: VideoProcessingProfile?
        if profileChosenInWindow {
            profile = activeProfileID.flatMap { id in profiles.first { $0.id == id } }
        } else if let info = player.videoInfo {
            let context = VideoProcessingProfile.MatchContext(info: info, url: url)
            profile = profiles.first { $0.matches(context) }
        } else {
            profile = nil
        }
        baseProcessing = profile?.settings ?? Preferences.processing
        activeProfileID = profile?.id
        processingProfileName = profile?.name
    }

    private func resetProcessingToBase() {
        resolveBaseProcessing()
        let base = effectiveBaseProcessing
        appliedDefaults.processing = base
        player.pictureAdjustments.processing = base
    }

    private func applyProcessingProfile() {
        profileChosenInWindow = false
        resetProcessingToBase()
    }

    /// Switches the open window to a specific processing profile (or `nil` for Default).
    func selectProcessingProfile(_ profile: VideoProcessingProfile?) {
        profileChosenInWindow = true
        activeProfileID = profile?.id
        resetProcessingToBase()
    }

    func updateDisplayCalibration(for screen: NSScreen?) {
        let displayID = screen.flatMap(DisplayIdentifier.id(for:))
        guard displayID != currentDisplayID else { return }
        currentDisplayID = displayID
        applyDefaultsChange()
    }

    func loadVideo() async {
        do {
            try await player.load(url: url)
            updateLooping()
            applyProcessingProfile()
            rebaselineEdits()
            NowPlayingManager.shared.update(from: self)
        } catch {
            print("PlayerViewModel: Failed to load video: \(error.localizedDescription)")
        }
    }

    // MARK: - Playlist

    /// The window's playlist; set by the window before the file loads.
    @ObservationIgnored weak var playlist: Playlist?
    /// Height the visible controls take from the bottom of the video, for overlays that sit above them.
    var controlsClearance: CGFloat = 0
    /// True while the next item loads: this player keeps its last picture on screen, without controls.
    var isHandingOver = false

    /// Repeat One loops in the engine, as does Repeat All with a single item. Loading a file or title clears it.
    func updateLooping() {
        player.isLooping = playlist?.loopsCurrentItem ?? false
    }

    /// Previous restarts the item once it is a few seconds in, as music players do.
    func previousItem() {
        if currentTime > 3 || playlist?.hasPrevious != true {
            Task { await seek(to: player.playbackRange.lowerBound) }
        } else {
            playlist?.goBack()
        }
    }

    func nextItem() {
        playlist?.advance(.user)
    }

    let discMenu = DiscMenuController()
    var discMenuActive = false
    var discPopupMenuAvailable = false
    var discMenuOverlay: CGImage?
    private(set) var didCleanup = false
    private(set) var isSwitchingDiscTitle = false
    var discTitles: [MediaDecoder.DiscTitle] { player.decoder?.discTitles ?? [] }
    var selectedTitleID: String? { player.decoder?.selectedTitleID }
    var supportsDiscMenu: Bool { player.decoder?.supportsDiscMenu ?? false }
    var selectedDiscTitle: MediaDecoder.DiscTitle? {
        discTitles.first { $0.id == selectedTitleID }
    }

    func selectDiscTitle(_ id: String) async {
        guard !didCleanup, !isSwitchingDiscTitle, player.canSwitchTracks, id != selectedTitleID,
            let destination = discTitles.first(where: { $0.id == id }),
            confirmDiscardingEdits(for: "switching titles")
        else { return }

        let previous = selectedTitleID
        let position = currentTime
        let history = PlaybackHistoryManager.shared
        let wasInDiscMenu = discMenuActive
        if wasInDiscMenu {
            await discMenu.cancel()
            discMenuOverlay = nil
            discMenuActive = false
            discPopupMenuAvailable = false
        } else if let source = selectedDiscTitle {
            history.savePosition(position, duration: duration, for: url, title: source.titleName)
        }
        let resume = !wasInDiscMenu && selectedDiscTitle?.titleName == destination.titleName
            ? position : history.savedPosition(for: url, title: destination.titleName)
        let wasPlaying = isPlaying
        isSwitchingDiscTitle = true
        defer { isSwitchingDiscTitle = false }
        await player.close()
        guard !didCleanup else { return }
        do {
            try await player.load(url: url, titleID: id)
            updateLooping()
            if !didCleanup, let resume, resume < duration {
                await player.seek(to: resume)
            }
        } catch {
            await player.close()
            guard !didCleanup else { return }
            do {
                try await player.load(url: url, titleID: previous)
                updateLooping()
                if !didCleanup { await player.seek(to: position) }
            } catch {
                print("PlayerViewModel: Failed to restore disc title: \(error.localizedDescription)")
            }
        }
        guard !didCleanup else {
            await player.close()
            return
        }
        if wasPlaying { play() }
        NowPlayingManager.shared.update(from: self)
    }

    // MARK: - Playback Control

    func play(manually: Bool = false) {
        if manually {
            userManuallyPaused = false
        }
        if airPlay.isActive {
            airPlay.play()
        } else if isTrackpadScrubbing {
            // Momentum keeps a trackpad scrub open: land it here, then play.
            trackpadScrubber.finish(for: player) { [weak self] in self?.play() }
            return
        } else {
            player.play()
        }
        NowPlayingManager.shared.update(from: self)
    }

    func pause(manually: Bool = false) {
        if manually {
            userManuallyPaused = true
        }
        if airPlay.isActive {
            airPlay.pause()
        } else {
            player.pause()
        }
        NowPlayingManager.shared.update(from: self)
    }

    func togglePlayPause() {
        if isPlaying {
            pause(manually: true)
        } else {
            play(manually: true)
        }
    }

    func stepKeySeek(by delta: Double) {
        guard !isScrubbing, !isTrackpadScrubbing, !isKeyFrameStepping, !player.isSwitchingVideoTrack,
            duration > 0, duration.isFinite,
            player.state != .idle, player.state != .loading
        else { return }

        if !isKeySeeking {
            guard discMenu.allows(.timeSearch) else { return }
            isKeySeeking = true
            seekGeneration &+= 1
            player.startScrub()
        }

        let base = pendingSeekTarget ?? currentTime
        let range = player.playbackRange
        let target = min(max(base + delta, range.lowerBound), range.upperBound)
        pendingSeekTarget = target
        player.scrub(to: target)
    }

    func endKeySeek() {
        guard isKeySeeking else { return }
        isKeySeeking = false
        let generation = seekGeneration
        Task { @MainActor in
            await player.endScrub()
            guard !didCleanup else { return }
            if seekGeneration == generation {
                pendingSeekTarget = nil
            }
            NowPlayingManager.shared.update(from: self)
        }
    }

    /// Target is taken in the click itself; faster clicks add up and each new seek supersedes the one in flight.
    func skip(by delta: Double) {
        guard let generation = beginSkip(by: delta) else { return }
        Task { await finishSkip(generation) }
    }

    func seek(by delta: Double) async {
        guard let generation = beginSkip(by: delta) else { return }
        await finishSkip(generation)
    }

    private func beginSkip(by delta: Double) -> UInt64? {
        guard url.isFileURL || player.canSeek else { return nil }
        guard !isScrubbing, !isTrackpadScrubbing, !isKeySeeking, !isKeyFrameStepping, duration > 0, duration.isFinite else { return nil }
        guard discMenu.allows(.timeSearch) else { return nil }
        seekGeneration &+= 1
        let base = pendingSeekTarget ?? currentTime
        let range = player.playbackRange
        pendingSeekTarget = min(max(base + delta, range.lowerBound), range.upperBound)
        return seekGeneration
    }

    private func finishSkip(_ generation: UInt64) async {
        // A later click has moved the target and started its own seek.
        guard seekGeneration == generation, let target = pendingSeekTarget else { return }
        if airPlay.isActive {
            await airPlay.seek(to: target)
        } else {
            await player.seek(to: target)
        }
        guard !didCleanup else { return }
        if seekGeneration == generation {
            pendingSeekTarget = nil
        }
        NowPlayingManager.shared.update(from: self)
    }

    /// Seeks to an absolute source time, through the AirPlay stream when casting.
    func seek(to time: Double) async {
        if airPlay.isActive {
            await airPlay.seek(to: time)
        } else {
            await player.seek(to: time)
        }
        guard !didCleanup else { return }
        NowPlayingManager.shared.update(from: self)
    }

    var chapters: [MediaChapter] { player.chapters }

    var previousChapter: MediaChapter? {
        guard let index = chapters.lastIndex(where: { $0.startTime <= currentTime + 0.05 }) else {
            return nil
        }
        let chapter = chapters[index]
        if currentTime - chapter.startTime > 2 || (index == 0 && chapter.startTime < currentTime - 0.05) {
            return chapter
        }
        return index > 0 ? chapters[index - 1] : nil
    }

    var nextChapter: MediaChapter? {
        chapters.first { $0.startTime > currentTime + 0.05 }
    }

    func seek(to chapter: MediaChapter) async {
        guard !isScrubbing, !isTrackpadScrubbing, !isKeySeeking, !isKeyFrameStepping else { return }
        if discMenu.isRunning && !airPlay.isActive {
            await discMenu.playChapter(chapter, in: chapters, currentTime: currentTime)
            NowPlayingManager.shared.update(from: self)
            return
        }
        seekGeneration &+= 1
        pendingSeekTarget = nil
        if airPlay.isActive {
            await airPlay.seek(to: chapter.startTime)
        } else {
            await player.seek(to: chapter.startTime)
        }
        NowPlayingManager.shared.update(from: self)
    }

    var canStepFrame: Bool { !isScrubbing && !isTrackpadScrubbing && !isKeySeeking && !isKeyFrameStepping && player.canStepFrame }

    func stepFrame(_ direction: FrameStepDirection) async {
        guard canStepFrame else { return }
        seekGeneration &+= 1
        pendingSeekTarget = nil
        userManuallyPaused = true
        await player.stepFrame(direction)
        NowPlayingManager.shared.update(from: self)
    }

    func stepKeyFrame(_ direction: FrameStepDirection) {
        guard !isScrubbing, !isTrackpadScrubbing, !isKeySeeking, !player.isSwitchingVideoTrack else { return }
        isKeyFrameStepping = true
        userManuallyPaused = true
        seekGeneration &+= 1
        pendingSeekTarget = nil
        player.stepFramePreview(direction)
    }

    func endKeyFrameStep() {
        guard isKeyFrameStepping else { return }
        isKeyFrameStepping = false
        Task { @MainActor in
            await player.endFrameStepPreview()
            guard !didCleanup else { return }
            NowPlayingManager.shared.update(from: self)
        }
    }

    // MARK: - Scrubbing

    func beginScrub() {
        guard !isScrubbing, !player.isSwitchingVideoTrack, discMenu.allows(.timeSearch) else { return }
        // The slider takes over a trackpad scrub that is still waiting to commit.
        trackpadScrubber.clear()
        isKeySeeking = false
        isKeyFrameStepping = false
        seekGeneration &+= 1
        pendingSeekTarget = nil
        isScrubbing = true
        if !airPlay.isActive {
            player.startScrub()
        }
    }

    func scrub(to time: Double) {
        guard isScrubbing else { return }
        if airPlay.isActive {
            pendingSeekTarget = time
        } else {
            player.scrub(to: time)
        }
    }

    func endScrub() {
        guard isScrubbing else { return }
        Task { @MainActor in
            if airPlay.isActive {
                if let target = pendingSeekTarget {
                    pendingSeekTarget = nil
                    await airPlay.seek(to: target)
                }
            } else {
                await player.endScrub()
            }
            guard !didCleanup else { return }
            isScrubbing = false
            NowPlayingManager.shared.update(from: self)
        }
    }

    // MARK: - Trackpad Scrubbing

    /// Scrubs on a horizontal two-finger swipe over the player; returns whether the event was consumed.
    func handleTrackpadScroll(_ event: NSEvent, isOverPlayer: Bool) -> Bool {
        guard discMenuOverlay == nil else { return false }

        return trackpadScrubber.handle(
            event, player: player,
            canBegin: { isOverPlayer && !subtitleSearch.isPointerOverPanel && !isScrubbing && !isKeySeeking && !isKeyFrameStepping },
            willBegin: {
                seekGeneration &+= 1
                pendingSeekTarget = nil
            },
            didCommit: { [weak self] in
                if let self { NowPlayingManager.shared.update(from: self) }
            }
        )
    }

    func cancelTrackpadScrub() {
        trackpadScrubber.finish(for: player) { [weak self] in
            if let self { NowPlayingManager.shared.update(from: self) }
        }
    }

    // MARK: - Subtitle Search

    func openSubtitleSearch() {
        subtitleSearch.open(player: player, currentTime: currentTime)
    }

    func closeSubtitleSearch() {
        subtitleSearch.close()
    }

    func findNextSubtitleMatch() {
        guard let cue = subtitleSearch.stepMatch(1) else { return }
        seekToSubtitleCue(cue)
    }

    func findPreviousSubtitleMatch() {
        guard let cue = subtitleSearch.stepMatch(-1) else { return }
        seekToSubtitleCue(cue)
    }

    func seekToSubtitleCue(_ cue: SubtitleSearchCue) {
        let delay = subtitleSearch.selectedTrackID.map { player.subtitleDelay(forTrackID: $0) } ?? 0
        let target = subtitleSearch.seekTime(for: cue, delay: delay, playbackRange: player.playbackRange)
        Task { await seek(to: target) }
    }

    // MARK: - Cleanup

    func cleanup() {
        didCleanup = true
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
        // The window's undo manager outlives this file; its steps would edit a closed player.
        editCommitTask?.cancel()
        saveTask?.cancel()
        saveTask = nil
        savingController?.cancel()
        savingController = nil
        exportController?.cancel()
        exportController = nil
        endStemExport()
        undoManager?.removeAllActions(withTarget: self)
        trackpadScrubber.clear()
        discMenu.stop()
        airPlay.close()
        pictureInPicture.close()
        subtitleSearch.reset()
        if let videoAdjustmentsPanel {
            videoAdjustmentsPanel.parent?.removeChildWindow(videoAdjustmentsPanel)
            videoAdjustmentsPanel.close()
            self.videoAdjustmentsPanel = nil
        }
        NowPlayingManager.shared.deactivate(self)
        DisplayRefreshRateMatcher.shared.update(for: ObjectIdentifier(self), frameRate: nil, on: nil)
        cleanupSync()
    }

    nonisolated func cleanupSync() {
        player.cancelAllTasks()
        player.closeSync()
    }

    nonisolated deinit {
        cleanupSync()
    }
}
