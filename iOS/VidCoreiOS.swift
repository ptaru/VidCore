import VidCoreEngine
import AVKit
import Photos
import SwiftUI
import UniformTypeIdentifiers

enum PhonePanel: String, Identifiable {
    case export = "Export", settings = "Settings"
    var id: String { rawValue }
}

enum PhoneImport {
    case subtitles, secondarySubtitles, subtitleFolder, secondarySubtitleFolder, audio, shader, lut, model

    var isSubtitles: Bool { [.subtitles, .secondarySubtitles, .subtitleFolder, .secondarySubtitleFolder].contains(self) }
    var isFolder: Bool { self == .subtitleFolder || self == .secondarySubtitleFolder }
    var isSecondary: Bool { self == .secondarySubtitles || self == .secondarySubtitleFolder }
}

@MainActor @Observable
final class PhoneSession {
    let player = MediaPlayer()
    let volumeControl = PhoneVolume()
    let lyrics = PlaybackLyrics()
    let profiles = ProcessingProfiles()
    let surface = VideoSurface()
    let pictureInPicture = PhonePictureInPicture()
    let airPlay = PhoneAirPlayController()
    let discMenu = DiscMenuController()
    let subtitleSearch = SubtitleSearchModel()
    /// Where skips add up to until their seek lands; see `seek(by:)`.
    var pendingSkipTarget: Double?
    @ObservationIgnored var skipGeneration: UInt64 = 0
    var discMenuActive = false
    var discMenuOverlay: CGImage?
    /// The top edge, in window coordinates, of an open player sheet; the picture fits above it.
    var sheetTop: CGFloat?
    var discPopupMenuAvailable = false
    var file: URL?
    var albumCover: CGImage?
    /// An instrumental or vocals export, while its sheet is open.
    var stemExport: StemExport?
    var isAudioOnly: Bool { file != nil && (player.decoder?.selectedVideoStreamIndex ?? 0) < 0 }
    /// Picture shape/view size the zoom framing was set for; kept on the session so an iPhone Duo fold
    /// rebuilding the view still adapts.
    @ObservationIgnored var zoomLayout: PhoneZoom?
    var error: String?
    var share: ShareFile?
    var busy = false
    private(set) var openingNetwork = false
    var debugSections: Set<DebugSection> = [] {
        didSet {
            updateDebugVisibility()
            Task { await player.refreshDebugStats() }
        }
    }
    /// Play queue; items play through `openDroppedDocument` so each keeps its own document and security scope.
    let playlist = Playlist()
    var showsPlaylist = false
    var showsDebugPanel = false {
        didSet { updateDebugVisibility() }
    }
    var debug: Bool {
        get { !debugSections.isEmpty || showsDebugPanel }
        set {
            debugSections = newValue ? [.pipeline] : []
            if !newValue { showsDebugPanel = false }
        }
    }
    func updateDebugVisibility() {
        player.isDebugOverlayVisible = !debugSections.isEmpty || showsDebugPanel
    }
    private enum PendingDocumentAction {
        case open(URL)
        case close
    }

    private var access = [URL]()
    private var ready = false
    @ObservationIgnored private var startTask: Task<Void, Never>?
    /// Whether the player view is on screen; a file opened while offscreen is readied without starting, then
    /// plays on appear.
    @ObservationIgnored private var playerOnScreen = false
    @ObservationIgnored private var playsWhenOnScreen = false
    @ObservationIgnored private var pendingAction: PendingDocumentAction?
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundPauseTask: Task<Void, Never>?
    /// Set on background and cleared on becoming active, so only a real return closes PiP.
    @ObservationIgnored private var returningFromBackground = false
    @ObservationIgnored var closeDocument: (() -> Void)?
    @ObservationIgnored var openDroppedDocument: ((URL) -> Void)?
    var streaming: Bool { airPlay.isActive }
    /// The processing profile whose rule matched this file, or that was picked for it.
    var activeProfileID: UUID?
    /// Skips saving the current title's position when switching away from a disc menu.
    @ObservationIgnored var suppressNextPositionSave = false
    @ObservationIgnored var requestImport: ((PhoneImport) -> Void)?
    private(set) var recents = UserDefaults.standard.urlList
    /// Whether the shared trim bar replaces the transport. See `MacViewModel.swift`.
    var isTrimming = false
    /// The trim in effect when the trim bar opened, restored on cancel.
    @ObservationIgnored var editRangeBeforeTrim: ClosedRange<Double>?
    var isScrubbing = false

    // MARK: Edits, Undo and unsaved-change prompts (see PhoneEdits.swift)

    struct AppliedDefaults {
        var processing: VideoProcessingSettings
        var deinterlace: VideoDeinterlaceSettings
        var subtitles: SubtitleAppearance
        var secondarySubtitles: SubtitleAppearance
    }

    struct EditPrompt: Identifiable, Equatable, Sendable {
        let id = UUID()
        let title: String
        let message: String
        let allowsSave: Bool
    }

    enum EditPromptChoice: Sendable {
        case save, discard, cancel
    }

    /// Owned so the document controller can supply it to UIKit and the More menu can show Undo/Redo.
    @ObservationIgnored let undoManager = UndoManager()
    /// Edits as last saved/loaded; saving never reloads or clears undo, so undoing past a save marks edited again.
    var cleanEdits = PlayerEdits()
    @ObservationIgnored var baselineEdits = PlayerEdits()
    /// The edits the newest undo step returns from.
    @ObservationIgnored var committedEdits = PlayerEdits()
    @ObservationIgnored var editCommitTask: Task<Void, Never>?
    @ObservationIgnored var isRestoringVideoTrack = false
    @ObservationIgnored var editsObservationStarted = false
    /// Incremented when Settings defaults change, so views reading `warnsAboutEdits` update.
    var defaultsRevision = 0
    @ObservationIgnored var appliedDefaults = AppliedDefaults(
        processing: Preferences.processing,
        deinterlace: Preferences.deinterlacing,
        subtitles: Preferences.subtitleAppearance(secondary: false),
        secondarySubtitles: Preferences.subtitleAppearance(secondary: true))
    @ObservationIgnored var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored var defaultsChangePending = false
    /// Stem settings last handed to the player, so only a change reloads the model.
    @ObservationIgnored var appliedStemSettings: String?
    var editPrompt: EditPrompt?
    var editPromptPresented = false
    @ObservationIgnored var editPromptContinuation: CheckedContinuation<EditPromptChoice, Never>?
    @ObservationIgnored var requestSavePanel: (() -> Void)?
    let trackpadScrubber = TrackpadScrubber()
    var isTrackpadScrubbing: Bool { trackpadScrubber.isTracking }
    var trackpadPosition: Double? { trackpadScrubber.position }
    var isSceneActive = true

    func beginVideoScrub(timestamp: TimeInterval, canBegin: () -> Bool) -> Bool {
        guard discMenuOverlay == nil, !isTrimming, !isScrubbing, !busy,
              !airPlay.isActive, !player.isSelectingWatermarkRegion,
              discMenu.allows(.timeSearch) else { return false }
        if trackpadScrubber.isCoasting {
            return canBegin() && trackpadScrubber.catchFling(at: timestamp)
        }
        return trackpadScrubber.begin(for: player, timestamp: timestamp, canBegin: canBegin)
    }

    func scrubVideo(by delta: Double, timestamp: TimeInterval) {
        trackpadScrubber.scrub(by: delta, timestamp: timestamp, for: player)
    }

    /// Trackpad and mouse scroll deltas are already accelerated by system scrolling.
    func scrubVideoScroll(by delta: Double, timestamp: TimeInterval) {
        trackpadScrubber.scrubScroll(by: delta, timestamp: timestamp, for: player)
    }

    /// Stops a glide and plays once landed; returns false when no picture scrub is open.
    func playAfterScrub() -> Bool {
        guard trackpadScrubber.isTracking else { return false }
        trackpadScrubber.finish(for: player) { [weak self] in
            self?.player.play()
            self?.publishPlayback()
        }
        return true
    }

    func endVideoScrub(velocity: Double? = nil) {
        if let velocity {
            trackpadScrubber.release(velocity: velocity, for: player) { [weak self] in
                self?.publishPlayback()
            }
            return
        }
        trackpadScrubber.finish(for: player) { [weak self] in
            self?.publishPlayback()
        }
    }

    /// Pauses on background unless automatic PiP is expected; PiP can report willStart after
    /// didEnterBackground, so wait briefly.
    func enterBackground() {
        returningFromBackground = true
        endVideoScrub()
        savePlaybackPosition()
        backgroundPauseTask?.cancel()
        backgroundPauseTask = nil
        guard (player.videoInfo?.width ?? 0) > 0, !pictureInPicture.isStartingOrActive else { return }
        guard pictureInPicture.expectsAutomaticStart else {
            player.pause()
            return
        }
        backgroundPauseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self,
                  UIApplication.shared.applicationState == .background,
                  !self.pictureInPicture.isStartingOrActive else { return }
            self.player.pause()
        }
    }

    /// Returns video inline on willEnterForeground and didBecomeActive; AVKit can ignore a stop while transitioning.
    func enterForeground(becameActive: Bool = false) {
        backgroundPauseTask?.cancel()
        backgroundPauseTask = nil
        guard returningFromBackground else { return }
        if becameActive {
            returningFromBackground = false
            pictureInPicture.stopIfActive()
        }
    }

    /// Sets up audio/rendering once; concurrent callers wait for the first.
    func start() async {
        if let startTask { return await startTask.value }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performStart()
        }
        startTask = task
        await task.value
    }

    private func performStart() async {
        do { try await Self.activateAudioSession() } catch { self.error = error.localizedDescription }
        player.setDisplayLinkSource(surface)
        await player.setRenderer(surface.output)
        resetDefaultsForLoadedMedia()
        rebaselineEdits()
        observeDefaultsIfNeeded()
        startObservingEditsIfNeeded()
        pictureInPicture.attach(player: player, target: surface.output)
        airPlay.attach(to: self)
        playlist.undoManager = undoManager
        playlist.onSelect = { [weak self] item in self?.playListed(item) }
        playlist.onRepeatChange = { [weak self] _ in
            self?.updateLooping()
            self?.saveRecentModes()
        }
        playlist.onShuffleChange = { [weak self] _ in self?.saveRecentModes() }
        playlist.mayLeaveCurrent = { [weak self] reason in
            // An edited item that ends by itself waits at its end; the document asks on a user skip.
            reason == .user || self?.warnsAboutEdits != true
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--decode-check") { await checkDecoding() }
        #endif
        ready = true
        await drainPending()
    }

    private func playListed(_ item: Playlist.Item) {
        guard FileManager.default.isReadableFile(atPath: item.url.path) else {
            _ = skipFailed(item.id)
            return
        }
        // The document is already open when a list repeats a file, so play it again from the start.
        if !busy, file?.standardizedFileURL == item.url {
            Task {
                await seek(to: player.playbackRange.lowerBound)
                play()
            }
            return
        }
        openDroppedDocument?(item.url)
    }

    /// Marks an unopenable item missing and advances; returns false when nothing else can play.
    private func skipFailed(_ id: Playlist.Item.ID) -> Bool {
        guard playlist.count > 1, let item = playlist.itemByID(id) else { return false }
        playlist.update(id, isMissing: true)
        playlist.show("exclamationmark.triangle.fill", "Skipped “\(item.title)”",
                      detail: FileManager.default.fileExists(atPath: item.url.path)
                          ? "The file couldn’t be opened." : "File not found.")
        return playlist.advance(.user)
    }

    /// Marks `url` current; a file outside the list starts a new playlist (like a new Mac window).
    private func followInPlaylist(_ url: URL) {
        if !playlist.contains(url) { playlist.restoreModes(repeat: .off, shuffled: false) }
        playlist.noteOpened(url)
    }

    /// Whether the playlist has other items; a network stream keeps the playlist but Previous/Next must not move.
    var hasQueue: Bool { file?.isFileURL == true && playlist.count > 1 }

    func nextItem() { playlist.advance(.user) }

    /// Like the Mac: restarts the item unless it has only just begun.
    func previousItem() {
        if currentTime > 3 || !hasQueue || !playlist.hasPrevious {
            Task { await seek(to: player.playbackRange.lowerBound) }
        } else {
            playlist.goBack()
        }
    }

    /// Whether opening `url` moves a playlist on, which AirPlay carries on through.
    private func continuesCast(with url: URL) -> Bool {
        streaming && url.isFileURL && playlist.current?.url == url.standardizedFileURL
    }

    /// Activation can block while the system reconfigures audio, so keep it off the main actor.
    @concurrent static func activateAudioSession() async throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .moviePlayback)
        if #available(iOS 27.0, *) {
            _ = try await audio.activate(options: [])
        } else {
            try audio.setActive(true)
        }
    }

    func receive(_ url: URL) async {
        guard url.isFileURL || ["http", "https", "rtsp"].contains(url.scheme?.lowercased() ?? "") else { return }
        pendingAction = .open(url)
        await drainPending()
    }

    /// Prepares the file before its player shows (queued behind AirPlay); playback starts on setPlayerOnScreen(true).
    func prepare(_ url: URL) async {
        await start()
        await receive(url)
    }

    func setPlayerOnScreen(_ onScreen: Bool) {
        playerOnScreen = onScreen
        guard onScreen, playsWhenOnScreen else { return }
        playsWhenOnScreen = false
        player.play()
    }

    func drainPending() async {
        if let drainTask {
            await drainTask.value
            return
        }
        guard ready, !busy, let action = pendingAction else { return }
        // A close tears AirPlay down itself, not waiting for streaming: the player view that would retry on
        // isActive is hidden.
        if case .open(let url) = action, streaming, !continuesCast(with: url) { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.drainTask = nil }
            while let action = self.pendingAction {
                if case .open(let url) = action, self.streaming, !self.continuesCast(with: url) { break }
                self.pendingAction = nil
                switch action {
                case .open(let url):
                    await self.open(url)
                case .close:
                    guard !self.busy else { continue }
                    self.busy = true
                    await self.tearDown()
                    self.busy = false
                }
            }
        }
        drainTask = task
        await task.value
    }

    func clearRecentFiles() {
        for url in recents {
            UserDefaults.standard.removeObject(forKey: url.path)
        }
        recents.removeAll()
        UserDefaults.standard.removeObject(forKey: "recentURLs")
        if let folder = UserDefaults.standard.string(forKey: Self.recentFolderKey) {
            UserDefaults.standard.removeObject(forKey: folder)
            UserDefaults.standard.removeObject(forKey: Self.recentFolderKey)
        }
        for key in [Self.recentRepeatKey, Self.recentShuffleKey] { UserDefaults.standard.removeObject(forKey: key) }
    }

    func open(_ url: URL, titleID: String? = nil) async {
        guard !busy else {
            // Queue rather than drop: the busy operation's `defer` drains pending actions.
            if titleID == nil { pendingAction = .open(url) }
            return
        }
        let sample = url.isFileURL && url.path.hasPrefix(Bundle.main.bundlePath)
        let localMedia = url.isFileURL && !sample
        openingNetwork = !url.isFileURL
        defer { openingNetwork = false }
        busy = true
        defer {
            busy = false
            if pendingAction != nil {
                Task { await drainPending() }
            }
        }
        await tearDown(keepingCast: titleID == nil && localMedia && continuesCast(with: url))
        if url.isFileURL && url.startAccessingSecurityScopedResource() { access.append(url) }
        if titleID == nil && localMedia {
            // Like Mac, a disc with an HDMV/DVD menu opens to it; the menu reads file, so set it first and
            // clear if none.
            file = url
            if await discMenu.startIfSupported(for: self) {
                // A disc's menu plays here, not on the receiver.
                if airPlay.awaitsNextItem { await airPlay.close() }
                activeProfileID = nil
                resetDefaultsForLoadedMedia()
                rebaselineEdits()
                startObservingEditsIfNeeded()
                followInPlaylist(url)
                noteRecent(url)
                pictureInPicture.invalidatePlaybackState()
                NowPlayingManager.shared.activate(self)
                offerContinueLastDiscTitle(for: url)
                return
            }
            file = nil
        }
        do {
            try await player.load(url: url, titleID: titleID, discoverSidecarSubtitles: true)
            file = url
            if localMedia {
                followInPlaylist(url)
                if let id = playlist.currentID { playlist.update(id, duration: player.duration, isMissing: false) }
                updateLooping()
            }
            if let info = player.videoInfo {
                let context = VideoProcessingProfile.MatchContext(info: info, url: url)
                activeProfileID = Preferences.processingProfiles.first {
                    $0.isEnabled && $0.matches(context)
                }?.id
            } else {
                activeProfileID = nil
            }
            resetDefaultsForLoadedMedia()
            rebaselineEdits()
            startObservingEditsIfNeeded()
            if localMedia {
                noteRecent(url)
                await playlist.carriedTracks.apply(to: player)
                if let time = resumePlaybackPositionIfAny(
                    for: url, title: selectedDiscTitle?.titleName) {
                    await player.seek(to: time)
                }
            } else if sample && !player.subtitleTracks.isEmpty {
                await player.selectSubtitleTrack(at: 0)
            }
            if airPlay.awaitsNextItem { await airPlay.castNextItem() }
            if playerOnScreen {
                play()
            } else {
                // Not shown yet: read Now Playing content so it appears complete, and start on reveal rather
                // than behind launch screen.
                if isAudioOnly, let decoder = player.decoder { await prepareNowPlaying(for: decoder) }
                if playerOnScreen { player.play() } else { playsWhenOnScreen = true }
            }
            pictureInPicture.invalidatePlaybackState()
            NowPlayingManager.shared.activate(self)
            #if DEBUG
            if !url.isFileURL && ProcessInfo.processInfo.arguments.contains("--network-check") {
                Task { [weak self] in await self?.checkNetworkPlayback(url) }
            }
            if url.lastPathComponent == "hevc-srt.mkv" && sample && ProcessInfo.processInfo.arguments.contains("--phone-check") {
                await checkPlayback()
            }
            #endif
        } catch {
            await player.close()
            activeProfileID = nil
            clearEditHistoryAfterClose()
            for url in access { url.stopAccessingSecurityScopedResource() }
            access.removeAll()
            #if DEBUG
            if !url.isFileURL { print("NetworkCheck failed", error.localizedDescription) }
            #endif
            guard !Task.isCancelled else { return }
            if localMedia, titleID == nil, let item = playlist.current, item.url == url.standardizedFileURL,
               pendingAction == nil, skipFailed(item.id) { return }
            if airPlay.awaitsNextItem { await airPlay.close() }
            self.error = error.localizedDescription
        }
    }

    /// Reads cover and local lyrics before Now Playing appears, waiting at most a moment; online lookup is
    /// never awaited.
    private func prepareNowPlaying(for decoder: MediaDecoder) async {
        let id = ObjectIdentifier(decoder)
        lyrics.reset(for: id)
        let url = self.url
        let tags = decoder.audioTags
        let work = Task { @MainActor [weak self] in
            async let cover = NowPlayingManager.cover(from: decoder)
            async let local = SongLyrics.sources(for: url, tags: tags)
            let (image, sources) = await (cover, local)
            guard let self, !self.didCleanup, self.player.decoder === decoder else { return }
            if self.lyrics.decoderID == id && self.lyrics.loading { self.lyrics.discovered(sources) }
            if self.albumCover == nil, let image {
                self.albumCover = image
                self.publishPlayback()
            }
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await work.value }
            group.addTask { try? await Task.sleep(for: .milliseconds(400)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Path of the folder whose playlist the newest recent file played in; absent if it played alone.
    private static let recentFolderKey = "recentPlaylistFolder"

    private static let recentRepeatKey = "recentPlaylistRepeat"
    private static let recentShuffleKey = "recentPlaylistShuffled"

    /// Repeat and shuffle as last used with `recentFolder`.
    var recentModes: (repeat: Playlist.RepeatMode, shuffled: Bool) {
        let mode = UserDefaults.standard.string(forKey: Self.recentRepeatKey).flatMap(Playlist.RepeatMode.init)
        return (mode ?? .off, UserDefaults.standard.bool(forKey: Self.recentShuffleKey))
    }

    private func saveRecentModes() {
        UserDefaults.standard.set(playlist.repeatMode.rawValue, forKey: Self.recentRepeatKey)
        UserDefaults.standard.set(playlist.isShuffled, forKey: Self.recentShuffleKey)
    }

    /// The engine clears looping when it closes a file, so this also runs after each load.
    func updateLooping() { player.isLooping = playlist.loopsCurrentItem }

    func toggleLoop() { playlist.repeatMode = player.isLooping ? .off : .one }

    var recentFolder: URL? {
        guard let path = UserDefaults.standard.string(forKey: Self.recentFolderKey) else { return nil }
        return BookmarkManager.shared.resolveBookmark(
            for: URL(fileURLWithPath: path, isDirectory: true), logMissing: false)
    }

    private func noteRecent(_ url: URL) {
        UserDefaults.standard.set(playlist.sourceFolder?.path, forKey: Self.recentFolderKey)
        saveRecentModes()
        BookmarkManager.shared.saveBookmark(for: url)
        var updated = [url] + recents.filter { $0 != url }
        if updated.count > 12 {
            let oldest = updated.removeLast()
            UserDefaults.standard.removeObject(forKey: oldest.path)
        }
        recents = updated
        UserDefaults.standard.set(recents.map(\.absoluteString), forKey: "recentURLs")
    }

    /// Stops playback and releases the file. The document view controller hides the player first.
    func closePlayback() async {
        if openingNetwork { drainTask?.cancel() }
        pendingAction = .close
        await drainPending()
    }

    private func tearDown(keepingCast: Bool = false) async {
        endStemExport()
        pictureInPicture.stop()
        trackpadScrubber.clear()
        endTrim(applying: nil, commits: false)
        savePlaybackPosition()
        await discMenu.cancel()
        discMenuActive = false
        discMenuOverlay = nil
        subtitleSearch.reset()
        NowPlayingManager.shared.deactivate(self)
        albumCover = nil
        playsWhenOnScreen = false
        if keepingCast { airPlay.holdForNextItem() } else { await airPlay.close() }
        await player.close()
        for old in access { old.stopAccessingSecurityScopedResource() }
        access.removeAll()
        file = nil
        activeProfileID = nil
        clearEditHistoryAfterClose()
    }

    func load(_ urls: [URL], as kind: PhoneImport) async {
        guard let first = urls.first, !busy else { return }
        busy = true
        defer {
            busy = false
            if pendingAction != nil {
                Task { await drainPending() }
            }
        }
        if kind == .audio || kind.isSubtitles {
            guard let decoder = player.decoder else { return }
            for url in urls where url.startAccessingSecurityScopedResource() {
                // Access is reference counted; hold one grant per URL until teardown.
                if access.contains(url) { url.stopAccessingSecurityScopedResource() } else { access.append(url) }
            }
            let failures = if kind == .audio {
                await player.loadExternalAudio(urls)
            } else if kind.isFolder {
                await player.loadExternalSubtitles(from: first, for: decoder, activate: false, secondary: kind.isSecondary)
            } else {
                await player.loadExternalSubtitles(urls, for: decoder, activate: true, secondary: kind.isSecondary)
            }
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
            return
        }
        do {
            let ext = first.pathExtension.lowercased()
            guard (kind == .model && ["mlpackage", "mlmodel", "mlmodelc"].contains(ext))
                || (kind == .shader && ext == "metal") || (kind == .lut && ext == "cube")
            else { error = "Choose a matching .metal, .cube or Core ML file."; return }
            let folder: URL
            switch kind {
            case .shader: folder = UserShaderLibrary.directory
            case .lut: folder = CalibrationLUTLibrary.directory
            case .model: folder = NeuralModelLibrary.directory
            default: return
            }
            try await Self.install(first, in: folder)
            NotificationCenter.default.post(name: .modelPacksDidChange, object: nil)
        } catch { self.error = error.localizedDescription }
    }

    @concurrent private static func install(_ source: URL, in folder: URL) async throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent(source.lastPathComponent))
    }

    enum FrameDestination { case share, copy, photos }

    /// Captures the shown frame in its range's preferred format, named like the Mac's "Film - mm-ss".
    func capture(to destination: FrameDestination) async {
        let time = player.currentTime
        guard let frame = await player.captureScreenshot(includeSubtitles: Preferences.includeSubtitlesInScreenshots)
        else { error = "Unable to capture this frame."; return }
        switch destination {
        case .copy:
            Self.copy(frame)
        case .share, .photos:
            let format = ScreenshotFormat.preferred(forHDR: frame.isHDR)
            guard let data = await Self.encode(frame, as: format)
            else { error = "Unable to capture this frame."; return }
            if destination == .photos {
                do { try await Self.addToPhotos(data) } catch { self.error = error.localizedDescription }
                return
            }
            do {
                let name = file.map { ScreenshotEncoder.baseName(for: $0, at: time) } ?? "Frame"
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let path = folder.appendingPathComponent(name).appendingPathExtension(format.fileExtension)
                try data.write(to: path)
                share = ShareFile(url: path)
            } catch { self.error = error.localizedDescription }
        }
    }

    @concurrent private static func encode(_ frame: CapturedScreenshot, as format: ScreenshotFormat) async -> Data? {
        ScreenshotEncoder.encode(frame, as: format)
    }

    /// Puts a PNG (16-bit PQ for HDR) and a plain SDR image on the pasteboard.
    private static func copy(_ frame: CapturedScreenshot) {
        var item: [String: Any] = [:]
        if let png = ScreenshotEncoder.encode(frame, as: frame.isHDR ? .pngHDR : .png) {
            item[UTType.png.identifier] = png
        }
        if frame.isHDR, let sdr = ScreenshotEncoder.encode(frame, as: .jpeg) {
            item[UTType.jpeg.identifier] = sdr
        }
        UIPasteboard.general.items = [item]
    }

    private static func addToPhotos(_ data: Data) async throws {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [
                NSLocalizedDescriptionKey: "VidCore isn’t allowed to add to your photo library. You can allow it in Settings."
            ])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }

}

extension UserDefaults {
    var urlList: [URL] { (stringArray(forKey: "recentURLs") ?? []).compactMap(URL.init(string:)) }
}

/// Tracks playing windows so the shared idle timer stays disabled while any scene is playing.
@MainActor
private enum PhoneIdleTimer {
    private static var playing: Set<ObjectIdentifier> = []

    static func setPlaying(_ isPlaying: Bool, for session: PhoneSession) {
        let id = ObjectIdentifier(session)
        if isPlaying { playing.insert(id) } else { playing.remove(id) }
        UIApplication.shared.isIdleTimerDisabled = !playing.isEmpty
    }
}

/// Formats like the Mac timeline: hours appear when span is an hour or more, keeping one width.
func timeLabel(_ value: Double, span: Double) -> String {
    timeLabel(value, hours: span.isFinite && span >= 3600)
}

func timeLabel(_ value: Double, hours: Bool = false) -> String {
    let seconds = Int(max(0, value.isFinite ? value : 0))
    let tail = String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60)
    return seconds >= 3600 || hours ? "\(seconds / 3600):" + tail : tail
}

struct SeekJump: Equatable {
    let id = UUID()
    let seconds: Double
}

private struct SeekJumpBadge: View {
    let jump: SeekJump
    var body: some View {
        Image(systemName: (jump.seconds < 0 ? "gobackward." : "goforward.") + Int(abs(jump.seconds)).formatted())
            .font(.title)
            .frame(width: 72, height: 72)
            .playbackControlBackground(in: Circle())
            .symbolEffect(.bounce, value: jump.id)
            .accessibilityHidden(true)
    }
}

struct PhonePlayer: View {
    let session: PhoneSession
    @State private var panel: PhonePanel?
    @State private var stageFrame = CGRect.zero
    /// The fold in global coordinates while a half-open iPhone Duo is held like a laptop: picture above,
    /// transport below.
    @State private var tabletopFold: CGRect?
    @State private var menu: PhoneMenu?
    @State private var moreMenuOpen = false
    @State private var picking = false
    @State private var kind = PhoneImport.subtitles
    /// An import asked for from a popover; the importer opens once the popover has gone.
    @State private var pendingImport: PhoneImport?
    @State private var controls = true
    @State private var activity = UUID()
    @State private var hoveringStage = false
    @State private var hoveringChrome = false
    @State private var pointerRevealActive = false
    @State private var pointerRevealTask: Task<Void, Never>?
    /// Mouse/trackpad button down; hover can end while held, which isn't the pointer leaving.
    @State private var pointerPressed = false
    @State private var lastTouchWasClick = false
    @State private var screenPress = ScreenPress()
    @State private var scrub: Double?
    @State private var zoomStart: (framing: VideoViewFraming, centroid: CGPoint)?
    /// The last double-tap jump, shown briefly on the side that was tapped.
    @State private var jump: SeekJump?
    @State private var isDropTargeted = false
    @Environment(\.displayScale) private var scale
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var horizontalSpace: Bool {
        verticalSizeClass == .compact || horizontalSizeClass == .regular
    }
    private var usesFloatingSubtitleSearch: Bool {
        horizontalSpace && tabletopFold == nil
    }
    private var usesFloatingTrackSidebar: Bool {
        !session.isAudioOnly && horizontalSpace && tabletopFold == nil
    }
    private var isFloatingTracksOpen: Bool {
        usesFloatingTrackSidebar && menu == .tracks
    }
    private var floatingTrackSidebarWidth: CGFloat {
        horizontalSizeClass == .regular
            ? min(420, max(360, stageFrame.width * 0.40))
            : min(380, max(320, stageFrame.width * 0.46))
    }
    private var controlBarMaxWidth: CGFloat { horizontalSpace ? PlayerControlsMetrics.defaultWidth : .infinity }
    private var headerMaxWidth: CGFloat { horizontalSpace ? PlayerControlsMetrics.defaultWidth : .infinity }
    private var trimBarMaxWidth: CGFloat { horizontalSizeClass == .regular ? 860 : .infinity }
    private var player: MediaPlayer { session.player }

    /// Pointer reveal is separate from tap-toggled `controls` so hover timeout never cancels a deliberate choice.
    private var showsControls: Bool {
        !player.isSelectingWatermarkRegion
            && (controls || pointerRevealActive || (hoveringStage && !session.isPlaying) || hoveringChrome
                || scrub != nil || session.trackpadPosition != nil || session.isTrimming
                || (menu != nil && !isFloatingTracksOpen) || moreMenuOpen
                || session.airPlay.isActive || session.airPlay.isPresentingRoutePicker)
    }

    /// In tabletop the transport sits below the fold, off the picture, so it stays up.
    private var chromeVisible: Bool { showsControls || tabletopFold != nil }

    private var pointerTrackingAllowed: Bool {
        session.isSceneActive && panel == nil && menu == nil && !session.showsDebugPanel
            && !session.subtitleSearch.isPresented
            && !session.editPromptPresented && !player.isSelectingWatermarkRegion
    }

    var body: some View {
        observedStage
            .environment(\.importAddOn, ImportAddOnAction { requestImport($0) })
            .environment(\.prefersSheets, tabletopFold != nil || isShortForPopovers)
            .onChange(of: menu) { _, open in
                activity = UUID()
                guard open == nil, let next = pendingImport else { return }
                pendingImport = nil
                Task {
                    // Let the popover or sheet finish dismissing before presenting the importer.
                    try? await Task.sleep(for: .milliseconds(400))
                    kind = next
                    picking = true
                }
            }
            // Selecting a watermark happens on the picture, so the Processing panel steps aside.
            .onChange(of: player.isSelectingWatermarkRegion) { _, selecting in
                if selecting { menu = nil; clearPointerHover() }
            }
            .phonePlayerKeyboardShortcuts(
                session: session,
                isEnabled: panel == nil && menu == nil
                    && !player.isSelectingWatermarkRegion && !session.editPromptPresented
                    && !session.showsDebugPanel && !session.subtitleSearch.isPresented,
                onSubtitleSearch: { session.openSubtitleSearch() },
                onSave: { if session.canSave && !session.isTrimming { session.presentSavePanel() } },
                onExport: { if session.canExport && !session.isTrimming { panel = .export } },
                onTrim: { if session.canBeginTrim { withAnimation { session.beginTrim() } } },
                onDebugInfo: { session.showsDebugPanel = true },
                onSettings: { panel = .settings },
                onActivity: { activity = UUID() }
            )
    }

    private var baseStage: some View {
        stage
            .dropDestination(for: URL.self) { items, _ in
                guard let url = items.first(where: \.isFileURL) else { return false }
                session.openDroppedDocument?(url)
                return true
            } isTargeted: { targeted in
                withAnimation(.easeOut(duration: 0.15)) { isDropTargeted = targeted }
            }
    }

    private var presentedStage: some View {
        @Bindable var session = session
        return baseStage
            .confirmationDialog(
                session.editPrompt?.title ?? "",
                isPresented: Binding(
                    get: { session.editPromptPresented },
                    set: { presented in if !presented { session.dismissEditPromptPresentation() } }
                ),
                titleVisibility: .visible,
                presenting: session.editPrompt
            ) { prompt in
                if prompt.allowsSave {
                    Button("Save…") { session.resolveEditPrompt(.save) }
                }
                Button("Discard Changes", role: .destructive) { session.resolveEditPrompt(.discard) }
                Button("Cancel", role: .cancel) { session.resolveEditPrompt(.cancel) }
            } message: { prompt in
                Text(prompt.message)
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: kind.isFolder ? [.folder] : [.item],
                          allowsMultipleSelection: kind == .audio || (kind.isSubtitles && !kind.isFolder)) { result in
                do {
                    let urls = try result.get()
                    Task { await session.load(urls, as: kind) }
                } catch { session.error = error.localizedDescription }
            }
            // Sheets inherit the player chrome's white tint; give them the default accent.
            .sheet(item: $session.share) { ShareSheet(file: $0).tint(.accentColor) }
            .sheet(item: $panel, onDismiss: { activity = UUID() }) { page in
                PlayerPanel(session: session, panel: page)
                    .tint(.accentColor)
            }
            .alert("VidCore", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
                Button("OK") { if session.file == nil { session.closeDocument?() } }
            } message: { Text(session.error ?? "") }
            .sheet(isPresented: Binding(
                get: { menu == .tracks && !usesFloatingTrackSidebar },
                set: { if !$0 && menu == .tracks && !usesFloatingTrackSidebar { menu = nil } }
            )) {
                PhoneTrackPanel(session: session, isSidebar: false) { menu = nil }
                    .playerSheet(session: session)
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: Binding(
                get: { session.showsPlaylist },
                set: { session.showsPlaylist = $0 }
            )) {
                PhonePlaylistSheet(playlist: session.playlist, isPlaying: session.isPlaying)
                    .playerSheet(session: session)
            }
            .sheet(isPresented: Binding(
                get: { session.showsDebugPanel },
                set: { session.showsDebugPanel = $0 }
            )) {
                PhoneDebugPanel(session: session) { session.updateDebugVisibility() }
                    // A partial sheet like the others, so the picture stays in view above it.
                    .playerSheet(session: session)
            }
            .sheet(isPresented: Binding(
                get: { session.subtitleSearch.isPresented && !usesFloatingSubtitleSearch },
                set: { if !$0 && !usesFloatingSubtitleSearch { session.closeSubtitleSearch() } }
            )) {
                SubtitleSearchView(viewModel: session, presentation: .sheet)
                    .playerSheet(session: session)
            }
    }

    private func itemFinished() {
        guard session.file?.isFileURL == true, !session.isTrimming, !session.discMenuActive,
              !session.warnsAboutEdits else { return }
        _ = session.playlist.advance(.finished)
    }

    private var observedStage: some View {
        presentedStage
            .animation(.easeOut(duration: 0.2), value: session.trackpadPosition != nil)
            .persistentSystemOverlays(session.isAudioOnly || showsControls ? .automatic : .hidden)
            .modifier(PhoneVolumeSettings(session: session, controlsVisible: session.isAudioOnly || showsControls))
            .task { await session.start() }
            .onChange(of: player.state == .finished) { _, finished in
                if finished { itemFinished() }
            }
            .onChange(of: session.airPlay.isFinished) { _, finished in
                guard finished else { return }
                // The engine loops local playback itself; a cast is restarted here.
                if player.isLooping {
                    Task {
                        await session.airPlay.seek(to: player.playbackRange.lowerBound)
                        session.airPlay.play()
                    }
                } else {
                    itemFinished()
                }
            }
            .onChange(of: session.playlist.count) { _, _ in session.updateLooping() }
            .onChange(of: [session.playlist.nextItem?.id, session.playlist.previousItem?.id]) { _, _ in
                session.publishPlayback()
            }
            .onChange(of: session.airPlay.isActive) { _, streaming in
                if !streaming {
                    Task { await session.drainPending() }
                }
            }
            .task(id: activity) {
                // The controls never hide under a press; the delay starts again on release.
                var hideTime = ContinuousClock.now + .seconds(4)
                while true {
                    do { try await Task.sleep(until: hideTime, clock: .continuous) } catch { return }
                    let earliest = (screenPress.isDown ? .now : screenPress.released) + .seconds(4)
                    guard earliest > .now else { break }
                    hideTime = earliest
                }
                if session.isPlaying && scrub == nil && !session.isTrackpadScrubbing && panel == nil && menu == nil
                    && !moreMenuOpen && !session.airPlay.isActive && !session.airPlay.isPresentingRoutePicker {
                    withAnimation(.easeOut(duration: 0.3)) { controls = false }
                }
            }
            .onChange(of: moreMenuOpen) { _, open in
                if !open { activity = UUID() }
            }
            .onChange(of: session.isTrackpadScrubbing) { _, _ in
                activity = UUID()
            }
            .onChange(of: session.isSceneActive) { _, active in
                if !active { clearPointerHover() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
                if !session.volumeControl.appOnly { session.volumeControl.beforeMute = nil }
                guard event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                // Losing AirPlay hands playback back to the phone; PhoneAirPlayController decides resume, so
                // only pause for other devices.
                let previous = event.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
                if previous?.outputs.contains(where: { $0.portType == .airPlay }) != true {
                    session.pause()
                }
            }
            .onChange(of: player.state) { _, _ in
                session.publishPlayback()
                session.pictureInPicture.invalidatePlaybackState()
            }
            .onChange(of: session.selectedTitleID) { _, _ in
                session.discardEditHistory()
                session.subtitleSearch.reset()
            }
            .onChange(of: player.subtitleTracks.count) { _, _ in
                if session.subtitleSearch.isPresented {
                    session.subtitleSearch.refreshTracksIfNeeded(
                        player: player,
                        currentTime: session.currentTime
                    )
                }
            }
            .onChange(of: player.playbackRate) { _, _ in
                session.publishPlayback()
                session.pictureInPicture.invalidatePlaybackState()
            }
            .onChange(of: session.isPlaying) { _, playing in
                PhoneIdleTimer.setPlaying(playing, for: session)
                session.pictureInPicture.invalidatePlaybackState()
                if playing {
                    activity = UUID()
                    if hoveringStage { revealControlsTemporarily() }
                } else if !controls {
                    // With a pointer, paused controls show while it hovers, as on the Mac.
                    if hoveringStage { revealControlsTemporarily(); return }
                    withAnimation(.easeOut(duration: 0.2)) { controls = true }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { event in
                if event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                    session.endVideoScrub()
                    session.pause()
                }
            }
            .onDisappear {
                PhoneIdleTimer.setPlaying(false, for: session)
                session.endVideoScrub()
                session.cancelEditPrompt()
                pointerRevealTask?.cancel()
                pointerRevealTask = nil
            }
            .onAppear {
                session.requestImport = { requestImport($0) }
                session.requestSavePanel = { openSavePanel() }
            }
    }

    /// A sheet is open and not closing; the header returns once it covers less than 30% of the stage.
    private var sheetHidesHeader: Bool {
        guard let top = session.sheetTop, menu != nil || panel != nil || session.showsDebugPanel, stageFrame.height > 0 else { return false }
        return top < stageFrame.maxY - stageFrame.height * 0.3
    }

    @ViewBuilder private var bottomBar: some View {
        if session.isTrimming {
            // The Mac trim bar, shared with the Mac target.
            PlayerTrimView(viewModel: session, duration: session.duration)
                .tint(.accentColor)
                .frame(maxWidth: trimBarMaxWidth)
                .transition(.opacity)
                .onHover { chromeHoverChanged($0) }
        } else {
            // In tabletop the portrait controls fill the half below the fold.
            PhoneTransport(session: session, landscape: horizontalSpace && tabletopFold == nil,
                           fillsHeight: tabletopFold != nil,
                           scrub: $scrub, activity: $activity,
                           menu: $menu)
                .frame(maxWidth: tabletopFold == nil ? controlBarMaxWidth : .infinity)
                .onHover { chromeHoverChanged($0) }
        }
    }

    /// Below this the 520-point track popover and its arrow don't fit above the controls.
    private static let popoverMinimumStageHeight: CGFloat = 720

    private var isShortForPopovers: Bool {
        stageFrame.height > 0 && stageFrame.height < Self.popoverMinimumStageHeight
    }

    private var canZoom: Bool {
        session.file != nil && player.videoInfo.map { $0.width > 0 } == true && !session.airPlay.isActive
            && session.discMenuOverlay == nil && !player.isSelectingWatermarkRegion
    }

    private var showsPausedLiveText: Bool {
        guard (player.state == .paused || player.state == .ready),
              player.hasCurrentFrame,
              player.viewFraming.isFit,
              scrub == nil, panel == nil, menu == nil,
              !session.isScrubbing, !session.isTrimming, !session.busy,
              !session.airPlay.isActive, !session.pictureInPicture.isActive,
              session.discMenuOverlay == nil, !player.isSelectingWatermarkRegion,
              !session.showsDebugPanel, !session.subtitleSearch.isPresented
        else { return false }
        if case .split = player.pictureAdjustments.comparison { return false }
        return true
    }

    private func phoneZoom(in proxy: GeometryProxy) -> PhoneZoom {
        PhoneZoom(
            aspect: player.effectiveDisplayAspectRatio,
            viewSize: CGSize(width: proxy.size.width, height: pictureHeight(in: proxy)))
    }

    /// The stage's height, or the space above an open sheet when that leaves a usable picture.
    private func pictureHeight(in proxy: GeometryProxy) -> CGFloat {
        let frame = proxy.frame(in: .global)
        var height = frame.height
        if let top = session.sheetTop {
            let above = top - frame.minY
            if above >= 120 && above < frame.height { height = above }
        }
        if let fold = horizontalFold(in: proxy) { height = min(height, max(0, fold.minY)) }
        return height
    }

    /// A fold running across the stage (half-open iPhone Duo); a book-style fold down the middle is ignored.
    private func horizontalFold(in proxy: GeometryProxy) -> CGRect? {
        guard #available(iOS 27.1, *) else { return nil }
        return proxy.reservedRegions(kind: .division).map(\.frame)
            .first { $0.width > $0.height && $0.minY > 0 && $0.maxY < proxy.size.height }
    }

    private var stage: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { proxy in
                ZStack {
                    PhoneVideo(
                        screen: session.surface,
                        canBeginScrub: {
                            !hoveringChrome && scrub == nil && panel == nil && menu == nil
                                && session.discMenuOverlay == nil && !session.isTrimming && !session.isScrubbing
                                && !session.busy && !session.airPlay.isActive && !player.isSelectingWatermarkRegion
                                && player.duration.isFinite && player.duration > 0
                        },
                        isCoasting: { session.trackpadScrubber.isCoasting },
                        onScrubBegan: { timestamp in
                            session.beginVideoScrub(timestamp: timestamp) {
                                scrub == nil && panel == nil && menu == nil
                            }
                        },
                        onScrubChanged: { delta, timestamp in
                            session.scrubVideo(by: delta, timestamp: timestamp)
                        },
                        onScrubEnded: { velocity in
                            session.endVideoScrub(velocity: velocity)
                        },
                        onScrollBegan: { timestamp in
                            session.beginVideoScrub(timestamp: timestamp) {
                                scrub == nil && panel == nil && menu == nil
                                    && !session.discMenuActive
                            }
                        },
                        onScrollChanged: { delta, timestamp in
                            session.scrubVideoScroll(by: delta, timestamp: timestamp)
                        },
                        onScrollEnded: { velocity in
                            session.endVideoScrub(velocity: velocity)
                        },
                        onZoomBegan: { centroid in
                            guard canZoom else { return false }
                            zoomStart = (player.viewFraming, centroid)
                            return true
                        },
                        onZoomChanged: { centroid, magnification in
                            guard let start = zoomStart else { return }
                            let zoom = phoneZoom(in: proxy)
                            let next = zoom.framing(
                                from: start.framing, startCentroid: start.centroid,
                                centroid: centroid, magnification: magnification)
                            let fill = zoom.fillScale
                            let previous = player.viewFraming
                            let centres = next.panY == 0 && previous.panY != 0 && !next.isFit
                            if (next.scale == fill && previous.scale != fill) || centres {
                                UISelectionFeedbackGenerator().selectionChanged()
                            }
                            player.viewFraming = next
                            session.zoomLayout = zoom
                        },
                        onZoomEnded: {
                            zoomStart = nil
                            player.viewFraming = phoneZoom(in: proxy).settled(player.viewFraming)
                        }
                    )
                    if session.airPlay.isActive {
                        PhoneAirPlayOverlay(airPlay: session.airPlay)
                    }
                    if let overlay = session.discMenuOverlay {
                        DiscOverlay(overlay: overlay, menu: session.discMenu)
                            .aspectRatio(max(0.1, player.effectiveDisplayAspectRatio), contentMode: .fit)
                    }
                    if showsPausedLiveText {
                        PhoneLiveTextOverlay(player: player)
                    }
                    if !session.pictureInPicture.isActive {
                        Group {
                            SubtitleView(
                                subtitle: player.currentSubtitle,
                                appearance: player.subtitleAppearance,
                                allowsTextSelection: showsPausedLiveText
                            )
                            SubtitleView(
                                subtitle: player.currentSecondarySubtitle,
                                appearance: player.secondarySubtitleAppearance,
                                allowsTextSelection: showsPausedLiveText
                            )
                        }
                        .aspectRatio(max(0.1, player.effectiveDisplayAspectRatio), contentMode: .fit)
                        .allowsHitTesting(showsPausedLiveText)
                    }
                    if session.discMenuOverlay == nil {
                        PhoneCompareOverlay(player: player)
                    }
                }
                .frame(height: pictureHeight(in: proxy))
                .frame(maxHeight: .infinity, alignment: .top)
                .onChange(of: horizontalFold(in: proxy).map { $0.offsetBy(dx: proxy.frame(in: .global).minX, dy: proxy.frame(in: .global).minY) },
                          initial: true) { _, fold in
                    withAnimation(.easeOut(duration: 0.25)) { tabletopFold = fold }
                }
                .animation(.easeOut(duration: 0.25), value: session.sheetTop)
                .onChange(of: proxy.size, initial: true) { _, size in
                    player.viewSize = size
                    player.contentScale = scale
                }
                // Rotation, an open sheet or a new aspect keeps fit as fit and fill as fill.
                .onChange(of: phoneZoom(in: proxy).signature, initial: true) { _, _ in
                    let zoom = phoneZoom(in: proxy)
                    if let previous = session.zoomLayout, zoomStart == nil {
                        player.viewFraming = zoom.adapted(player.viewFraming, from: previous)
                    }
                    session.zoomLayout = zoom
                }
                .onChange(of: session.file) { _, _ in player.viewFraming = .fit }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { point in
                    guard session.discMenu.allows(.timeSearch) else { return }
                    let length = Double(SkipInterval.doubleTap.seconds(for: .video))
                    let seconds = point.x < proxy.size.width / 2 ? -length : length
                    withAnimation(jumpAnimation) { jump = SeekJump(seconds: seconds) }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    session.skip(by: seconds)
                }
                .onTapGesture {
                    // A tap beside an open sheet closes it, as tapping outside a menu does.
                    if menu != nil || panel != nil || session.showsDebugPanel || session.subtitleSearch.isPresented {
                        menu = nil
                        panel = nil
                        session.showsDebugPanel = false
                        session.closeSubtitleSearch()
                        activity = UUID()
                        return
                    }
                    // Show/hide on tap is for fingers; with a pointer controls follow hover, as on the Mac.
                    if lastTouchWasClick {
                        revealControlsTemporarily()
                        return
                    }
                    let showing = !controls
                    withAnimation(.easeOut(duration: 0.2)) { controls = showing }
                    if !showing { clearPointerHover() }
                    activity = UUID()
                }
            }.ignoresSafeArea()
            .allowsHitTesting(!session.isAudioOnly)
            if session.isAudioOnly {
                PhoneAudioPlayer(session: session, openTracks: { tab in
                    if let tab { UserDefaults.standard.set(tab.rawValue, forKey: PhoneTrackTab.audioFileKey) }
                    menu = .tracks
                }, openSettings: { panel = .settings })
                    .id(player.decoder.map(ObjectIdentifier.init))
            }
            // The container stays up so the badge's glass can materialise in and out of it.
            GlassEffectContainer {
                ZStack {
                    if let jump {
                        SeekJumpBadge(jump: jump)
                            .glassEffectTransition(.materialize)
                            // Changing sides is a new bubble.
                            .id(jump.seconds < 0)
                            .frame(maxWidth: .infinity, alignment: jump.seconds < 0 ? .leading : .trailing)
                            .task(id: jump.id) {
                                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                                withAnimation(jumpAnimation) { self.jump = nil }
                            }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 72)
                .padding(.horizontal, 48)
            }
            .allowsHitTesting(false)
            if player.isSelectingWatermarkRegion {
                WatermarkSelection(player: player).ignoresSafeArea()
                VStack {
                    Text("Drag around the watermark")
                        .padding()
                        .playbackControlBackground(in: Capsule())
                    Spacer()
                    Button("Cancel") { player.isSelectingWatermarkRegion = false }.buttonStyle(.bordered)
                }
            }
            DiscNoticeCapsule(session: session)
                .animation(.default, value: session.discMenu.notice)
            PhoneNoticeStack(session: session)
            if !session.debugSections.isEmpty {
                PhoneDebugOverlay(session: session, sections: session.debugSections)
                    .allowsHitTesting(false)
            }
            if let errorMessage = session.airPlay.errorMessage {
                PlayerNoticePill {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        PlayerNoticeText(title: "AirPlay", detail: errorMessage)
                        PlayerNoticeDismissButton(label: "Dismiss") {
                            session.airPlay.dismissError()
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, PlayerControlsMetrics.topOverlayInset)
            } else if session.airPlay.isPreparing && !session.airPlay.isActive {
                PlayerNoticePill {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(session.airPlay.receiverName.map { "Connecting to \($0)…" } ?? "Preparing AirPlay…")
                            .font(.caption.weight(.medium))
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, PlayerControlsMetrics.topOverlayInset)
                .allowsHitTesting(false)
            }
            if !session.isAudioOnly {
                // Containers stay up so the glass can materialise; no spacing so neighbouring glass doesn't blend.
                GlassEffectContainer(spacing: 0) {
                    ZStack {
                        if showsControls {
                            // An open sheet moves the picture to the top; the header slides off above it.
                            header
                                .glassEffectTransition(.materialize)
                                .offset(y: sheetHidesHeader ? -240 : 0)
                                .animation(.easeOut(duration: 0.25), value: sheetHidesHeader)
                                .onHover { chromeHoverChanged($0) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
                // A width-capped header centres on the screen, clear of a camera in the side inset in portrait.
                .ignoresSafeArea(.container, edges: horizontalSpace ? .horizontal : [])
                .animation(.easeOut(duration: 0.2), value: showsControls)
                GlassEffectContainer(spacing: 0) {
                    GeometryReader { bar in
                        // Below the fold the transport centres in the lower half.
                        let belowFold = tabletopFold.map { $0.maxY - bar.frame(in: .global).minY } ?? 0
                        ZStack {
                            if chromeVisible {
                                bottomBar
                                    .glassEffectTransition(.materialize)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: tabletopFold == nil ? .bottom : .center)
                        .timelinePreviewOverlay(viewModel: session, hidden: false)
                        .padding(.top, max(0, belowFold))
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
                // Side insets only matter at the top: transport centres on screen and spans full width in portrait.
                .ignoresSafeArea(.container, edges: .horizontal)
                .animation(.easeOut(duration: 0.2), value: chromeVisible)
            }
            if isFloatingTracksOpen {
                PhoneTrackPanel(session: session, isSidebar: true) { menu = nil }
                    .frame(width: floatingTrackSidebarWidth)
                    .padding(.vertical, 10)
                    .padding(.trailing, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .scale(scale: 0.95, anchor: .trailing).combined(with: .opacity)
                    )
            }
            if usesFloatingSubtitleSearch && session.subtitleSearch.isPresented {
                let trailingInset: CGFloat = isFloatingTracksOpen ? floatingTrackSidebarWidth + 10 : 0
                let cardWidth = min(360, max(240, min(stageFrame.width * 0.44, stageFrame.width - trailingInset - 24)))
                let cardMaxHeight = min(420, max(200, stageFrame.height - 80))
                SubtitleSearchView(viewModel: session, maxCardHeight: cardMaxHeight, presentation: .floatingCard)
                    .frame(width: cardWidth)
                    .padding(.top, 12)
                    .padding(.trailing, 12 + trailingInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .tint(.accentColor)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .scale(scale: 0.95, anchor: .topTrailing).combined(with: .opacity)
                    )
            }
            if session.busy && panel == nil { ProgressView().controlSize(.large) }
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 3)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                    )
                    .padding(10)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stageFrame = $0 }
        .animation(
            reduceMotion
                ? .easeInOut(duration: 0.15)
                : .spring(response: 0.24, dampingFraction: 0.86),
            value: session.subtitleSearch.isPresented && usesFloatingSubtitleSearch
        )
        .animation(
            reduceMotion
                ? .easeInOut(duration: 0.15)
                : .spring(response: 0.24, dampingFraction: 0.86),
            value: isFloatingTracksOpen
        )
        .background(PointerPressObserver { pressed, isPointer in
            pointerPressed = pressed && isPointer
            screenPress.isDown = pressed
            if !pressed { screenPress.released = .now }
            if pressed { lastTouchWasClick = isPointer }
        })
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active:
                pointerMoved()
            case .ended:
                pointerLeft()
            }
        }
        .tint(.white)
        .environment(\.colorScheme, .dark)
    }

    private var jumpAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.24, dampingFraction: 0.86)
    }

    /// Hover state feeds `showsControls`, so changing it unanimated would cut the controls off.
    private func setHover(stage: Bool? = nil, chrome: Bool? = nil) {
        withAnimation(.easeOut(duration: 0.2)) {
            if let stage { hoveringStage = stage }
            if let chrome { hoveringChrome = chrome }
        }
    }

    private func pointerMoved() {
        guard pointerTrackingAllowed else { return }
        if !hoveringStage { setHover(stage: true) }
        revealControlsTemporarily()
    }

    private func pointerLeft() {
        // The press that ends hover reaches the observer in the same event; let it land first.
        Task { @MainActor in
            await Task.yield()
            guard !pointerPressed else { return }
            setHover(stage: false)
            if !hoveringChrome { pointerExited() }
        }
    }

    private func chromeHoverChanged(_ inside: Bool) {
        setHover(chrome: inside)
        if inside {
            revealControlsTemporarily()
        } else if hoveringStage || pointerPressed, pointerTrackingAllowed {
            revealControlsTemporarily()
        } else if !hoveringStage {
            pointerExited()
        }
    }

    private func revealControlsTemporarily() {
        guard pointerTrackingAllowed else { return }
        pointerRevealTask?.cancel()
        if !pointerRevealActive {
            withAnimation(.easeOut(duration: 0.2)) { pointerRevealActive = true }
        }
        pointerRevealTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { pointerRevealActive = false }
            pointerRevealTask = nil
        }
    }

    /// Pointer leaving hides controls at once, including ones shown by tap or pause.
    private func pointerExited() {
        hidePointerReveal()
        guard controls else { return }
        withAnimation(.easeOut(duration: 0.2)) { controls = false }
    }

    private func hidePointerReveal() {
        pointerRevealTask?.cancel()
        pointerRevealTask = nil
        guard pointerRevealActive else { return }
        withAnimation(.easeOut(duration: 0.2)) { pointerRevealActive = false }
    }

    private func clearPointerHover() {
        setHover(stage: false, chrome: false)
        hidePointerReveal()
    }

    private func requestImport(_ kind: PhoneImport) {
        if menu == nil || isFloatingTracksOpen {
            self.kind = kind
            picking = true
        } else {
            pendingImport = kind
            menu = nil
        }
    }

    private func openSavePanel() {
        session.commitEdits()
        session.pause()
        Task { @MainActor in
            // Let a confirmation dialog or the More menu finish dismissing before the sheet.
            try? await Task.sleep(for: .milliseconds(400))
            panel = .export
            activity = UUID()
        }
    }

    private var header: some View {
        Group {
            if horizontalSpace {
                ZStack {
                    headerTitle
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 120)
                    HStack {
                        backButton
                        Spacer()
                        headerTools
                    }
                }
            } else {
                HStack {
                    backButton
                    Spacer()
                    headerTitle
                    Spacer()
                    headerTools
                }
            }
        }
        .font(.title2)
        .frame(maxWidth: headerMaxWidth)
    }

    private var backButton: some View {
        Button { session.requestClose() } label: {
            Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .playbackControlBackground(in: Circle(), interactive: true)
        .headerButtonHoverEffect()
        .accessibilityLabel("Back")
        .disabled(session.busy && !session.openingNetwork)
    }

    private var headerTitle: some View {
        PlayerFileTitle(session: session)
            .playbackControlBackground(in: Capsule(), interactive: true)
    }

    private var headerTools: some View {
        HStack(spacing: 8) {
            PhoneMoreMenuButton(session: session, panel: $panel, isOpen: $moreMenuOpen)
                .frame(width: 44, height: 44)
                .playbackControlBackground(in: Circle(), interactive: true)
                .headerButtonHoverEffect()
                .accessibilityLabel("More")
        }
    }
}

/// Overflow menu backed by UIButton so PhonePlayer can pause controls' auto-fade while it is open.
private struct PhoneMoreMenuButton: UIViewRepresentable {
    let session: PhoneSession
    @Binding var panel: PhonePanel?
    @Binding var isOpen: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        button.setImage(UIImage(systemName: "ellipsis", withConfiguration: config), for: .normal)
        button.tintColor = .white
        button.showsMenuAsPrimaryAction = true
        button.onMenuStateChange = { [weak coordinator = context.coordinator] open in
            coordinator?.setOpen(open)
        }
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak coordinator = context.coordinator] completion in
                MainActor.assumeIsolated {
                    completion(coordinator?.buildMenuElements() ?? [])
                }
            }
        ])
        return button
    }

    func updateUIView(_ uiView: MenuButton, context: Context) {
        context.coordinator.parent = self
    }

    final class MenuButton: UIButton {
        var onMenuStateChange: ((Bool) -> Void)?

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willDisplayMenuFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            onMenuStateChange?(true)
        }

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willEndFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            onMenuStateChange?(false)
        }
    }

    @MainActor
    final class Coordinator {
        var parent: PhoneMoreMenuButton

        init(parent: PhoneMoreMenuButton) {
            self.parent = parent
        }

        func setOpen(_ open: Bool) {
            parent.isOpen = open
        }

        func buildMenuElements() -> [UIMenuElement] {
            let session = parent.session
            let player = session.player
            session.commitEdits()

            let speeds = PlaybackSpeed.all
            let currentRate = session.playbackRate
            let slower = speeds.last { $0 < currentRate }
            let faster = speeds.first { $0 > currentRate }
            let speedMenu = UIMenu(
                title: "Speed",
                image: UIImage(systemName: "gauge.with.dots.needle.50percent"),
                children: [
                    UIAction(title: "Slower", attributes: slower == nil ? .disabled : []) { _ in
                        if let slower { session.playbackRate = slower }
                    },
                    UIAction(title: "Faster", attributes: faster == nil ? .disabled : []) { _ in
                        if let faster { session.playbackRate = faster }
                    },
                    UIMenu(options: .displayInline, children: speeds.map { rate in
                        UIAction(
                            title: rate.formatted() + "×",
                            state: abs(session.playbackRate - rate) < 0.001 ? .on : .off
                        ) { _ in
                            session.playbackRate = rate
                        }
                    }),
                ]
            )
            let loopAction = UIAction(
                title: "Loop",
                image: UIImage(systemName: "repeat"),
                state: player.isLooping ? .on : .off
            ) { _ in
                session.toggleLoop()
            }
            let reverseAction = UIAction(
                title: "Play Backwards",
                image: UIImage(systemName: "backward"),
                attributes: player.canReversePlayback ? [] : .hidden,
                state: player.playbackDirection == .backward ? .on : .off
            ) { _ in
                let reverse = player.playbackDirection != .backward
                Task { await player.setPlaybackDirection(reverse ? .backward : .forward) }
            }
            let frameStepMenu = UIMenu(options: .displayInline, children: [
                UIAction(
                    title: "Previous Frame",
                    image: UIImage(systemName: "backward.frame"),
                    attributes: player.canStepFrame ? [] : .hidden
                ) { _ in
                    Task { await player.stepFrame(.backward) }
                },
                UIAction(
                    title: "Next Frame",
                    image: UIImage(systemName: "forward.frame"),
                    attributes: player.canStepFrame ? [] : .hidden
                ) { _ in
                    Task { await player.stepFrame(.forward) }
                },
            ])
            var playbackChildren: [UIMenuElement] = [speedMenu, loopAction, reverseAction, frameStepMenu]
            if !player.chapters.isEmpty {
                let chaptersMenu = UIMenu(
                    title: "Chapters",
                    image: UIImage(systemName: "list.bullet"),
                    children: player.chapters.map { chapter in
                        UIAction(title: timeLabel(chapter.startTime) + "  " + (chapter.title ?? "Chapter")) { _ in
                            if session.airPlay.isActive {
                                Task { await session.airPlay.seek(to: chapter.startTime) }
                            } else {
                                Task { await session.seek(to: chapter) }
                            }
                        }
                    }
                )
                playbackChildren.append(chaptersMenu)
            }
            let playbackMenu = UIMenu(
                title: "Playback",
                image: UIImage(systemName: "play.circle"),
                children: playbackChildren
            )
            // Unavailable items are hidden rather than greyed out; only the speed pair stays.
            let undoManager = session.undoManager
            let undoName = undoManager.undoActionName
            let redoName = undoManager.redoActionName
            let undoAction = UIAction(
                title: undoName.isEmpty ? "Undo" : "Undo \(undoName)",
                image: UIImage(systemName: "arrow.uturn.backward"),
                attributes: undoManager.canUndo ? [] : .hidden
            ) { _ in
                session.undoManager.undo()
            }
            let redoAction = UIAction(
                title: redoName.isEmpty ? "Redo" : "Redo \(redoName)",
                image: UIImage(systemName: "arrow.uturn.forward"),
                attributes: undoManager.canRedo ? [] : .hidden
            ) { _ in
                session.undoManager.redo()
            }

            let bypassed = player.pictureAdjustments.comparison == .bypass
            // Only offered when something would change; the `\` key still works regardless.
            let showOriginal: [UIMenuElement] = bypassed || player.pictureAdjustments.hasProcessingToBypass ? [
                UIAction(title: "Show Original", image: UIImage(systemName: "eye"), state: bypassed ? .on : .off) { _ in
                    player.pictureAdjustments.comparison = bypassed ? .off : .bypass
                },
            ] : []
            let geometryMenu = UIMenu(
                title: "Geometry",
                image: UIImage(systemName: "rotate.right"),
                children: [
                    UIAction(title: "Rotate Left", image: UIImage(systemName: "rotate.left")) { _ in
                        session.rotateCounterclockwise()
                    },
                    UIAction(title: "Rotate Right", image: UIImage(systemName: "rotate.right")) { _ in
                        session.rotateClockwise()
                    },
                    UIAction(title: "Flip Horizontal", image: UIImage(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")) { _ in
                        session.toggleFlipHorizontal()
                    },
                    UIAction(title: "Flip Vertical", image: UIImage(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down")) { _ in
                        session.toggleFlipVertical()
                    },
                    UIAction(
                        title: "Reset Geometry",
                        image: UIImage(systemName: "arrow.counterclockwise"),
                        attributes: player.geometryOverrides.isIdentity ? .hidden : []
                    ) { _ in
                        session.resetVideoGeometry()
                    },
                ]
            )
            let debugToggles = DebugSection.allCases.map { section in
                UIAction(
                    title: section.title,
                    state: session.debugSections.contains(section) ? .on : .off
                ) { _ in
                    var next = session.debugSections
                    if next.contains(section) { next.remove(section) } else { next.insert(section) }
                    session.debugSections = next
                }
            }
            // The sheet with every statistic, then which of them float over the video.
            let hideOverlays: [UIMenuElement] = session.debugSections.isEmpty ? [] : [
                UIAction(title: "Hide Overlays", image: UIImage(systemName: "eye.slash")) { _ in
                    session.debugSections = []
                },
            ]
            let informationMenu = UIMenu(
                title: "Information",
                image: UIImage(systemName: "info.circle"),
                children: [
                    UIAction(title: "Statistics…", image: UIImage(systemName: "list.bullet.rectangle")) { _ in
                        session.showsDebugPanel = true
                    },
                    UIMenu(title: "Show on Video", options: .displayInline, children: debugToggles),
                    UIMenu(options: .displayInline, children: hideOverlays),
                ]
            )

            let captureHDR = player.videoInfo.map { $0.isHDR || $0.isDolbyVision } ?? false
            let captureFormats = ScreenshotFormat.formats(forHDR: captureHDR)
            // Mirrors Settings › Screenshots: picking a format saves it as this kind's preference.
            let preferredFormat = ScreenshotFormat.preferred(forHDR: captureHDR)
            let formatItems = captureFormats.map { format in
                UIAction(
                    title: format.displayLabel(forHDR: captureHDR),
                    state: format == preferredFormat ? .on : .off
                ) { _ in
                    format.saveAsPreferred(forHDR: captureHDR)
                }
            }
            let searchSubtitlesAction = UIAction(
                title: "Search Subtitles…",
                image: UIImage(systemName: "magnifyingglass")
            ) { _ in
                session.openSubtitleSearch()
            }
            return [
                playbackMenu,
                searchSubtitlesAction,
                undoAction,
                redoAction,
            ] + showOriginal + [
                geometryMenu,
                UIMenu(title: "Capture Frame", image: UIImage(systemName: "camera"), children: [
                    UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { _ in
                        Task { await session.capture(to: .share) }
                    },
                    // A menu item titled exactly "Copy" makes the system add an Ask Siri item.
                    UIAction(title: "Copy to Clipboard", image: UIImage(systemName: "doc.on.doc")) { _ in
                        Task { await session.capture(to: .copy) }
                    },
                    UIAction(title: "Save to Photos", image: UIImage(systemName: "photo.badge.plus")) { _ in
                        Task { await session.capture(to: .photos) }
                    },
                    UIMenu(title: "Format", image: UIImage(systemName: "photo.on.rectangle"), children: formatItems),
                ]),
                UIAction(
                    title: "Trim…",
                    image: UIImage(systemName: "timeline.selection"),
                    attributes: session.canBeginTrim ? [] : .hidden
                ) { _ in
                    withAnimation { session.beginTrim() }
                },
                UIAction(
                    title: "Remove Trim",
                    image: UIImage(systemName: "arrow.uturn.backward"),
                    attributes: (player.editRange == nil || session.isTrimming) ? .hidden : []
                ) { _ in
                    session.revertTrim()
                },
                UIAction(
                    title: "Export…",
                    image: UIImage(systemName: "square.and.arrow.up"),
                    attributes: (session.isTrimming || !session.canExport) ? .hidden : []
                ) { _ in
                    self.parent.panel = .export
                },
                informationMenu,
                UIAction(title: "Playlist…", image: UIImage(systemName: "list.bullet")) { _ in
                    session.showsPlaylist = true
                },
                UIAction(title: "Settings", image: UIImage(systemName: "gear")) { _ in
                    self.parent.panel = .settings
                },
            ]
        }
    }
}

/// Reads `currentTime` so it re-renders every frame; kept apart from PhonePlayer so header menus stay stable.
struct PhoneTransport: View {
    let session: PhoneSession
    /// Landscape/regular iPad use the Mac bar's two rows; compact portrait stacks tools, transport and timeline.
    let landscape: Bool
    /// Spreads the portrait rows over the height offered: the half below a tabletop fold.
    var fillsHeight = false
    @Binding var scrub: Double?
    @Binding var activity: UUID
    @Binding var menu: PhoneMenu?
    @State private var touch = ScrubTouch()
    @AppStorage("showRemainingTime") private var showRemaining = true
    @AppStorage("showTimelinePreviews") private var showTimelinePreviews = true
    @State private var speedName: String?
    @State private var hover: TimelineHover?
    @State private var barActive = false

    /// One timeline touch, from its first move through the commit after release.
    private struct ScrubTouch {
        enum Phase { case idle, tracking, releasing }
        var phase = Phase.idle
        /// The last position the engine was asked to show.
        var sent: Double?
        var release = 0
    }


    private var player: MediaPlayer { session.player }

    var body: some View {
        Group {
            if landscape {
                // Mac bar: tools either side of transport, then timeline; 36/16-pt rows with touch areas in padding.
                VStack(spacing: PlayerControlsMetrics.rowSpacing) {
                    // Centred unless the sides need the room; the transport never overlaps the tools.
                    CentredControlsLayout {
                        VolumeControlView(viewModel: session)
                        transport(large: false)
                        tools
                    }
                    .frame(height: PlayerControlsMetrics.transportRowHeight)
                    HStack(spacing: PlayerControlsMetrics.timelineSpacing) {
                        if streamingOnly {
                            streamLabel
                        } else {
                            elapsed
                            timeline
                            trailingTime
                        }
                    }
                    .frame(height: PlayerControlsMetrics.timelineRowHeight)
                    .overlay(alignment: .bottom) { speedLabel.offset(y: 12) }
                }
                .padding(.horizontal, PlayerControlsMetrics.horizontalPadding)
                .padding(.top, PlayerControlsMetrics.topPadding)
                .padding(.bottom, PlayerControlsMetrics.bottomPadding)
                .playbackControlBackground(in: RoundedRectangle(cornerRadius: PlayerControlsMetrics.cornerRadius), interactive: true)
            } else {
                // Compact rows: 36-pt top row with touch areas in padding, 44-pt transport, times under the track.
                VStack(spacing: PlayerControlsMetrics.portraitRowSpacing) {
                    HStack {
                        VolumeControlView(viewModel: session)
                        Spacer()
                        tools
                    }
                    .frame(height: PlayerControlsMetrics.transportRowHeight)
                    if fillsHeight { Spacer(minLength: 0) }
                    // Scaled rather than re-laid-out so tabletop needs no metrics; spacers leave room and
                    // touch areas scale.
                    transport(large: true).scaleEffect(fillsHeight ? 1.6 : 1)
                    if fillsHeight { Spacer(minLength: 0) }
                    VStack(spacing: 0) {
                        if streamingOnly {
                            streamLabel
                        } else {
                            timeline
                            RelativeSliderAlignedRow(active: touching || barActive) {
                                HStack { elapsed; Spacer(); trailingTime }
                                    .padding(.top, -8)
                                    .overlay { speedLabel }
                            }
                        }
                    }
                    // Slide track into gap below transport, keeping timestamps in place so extra space sits above.
                    .padding(.top, -4)
                }
                .frame(maxHeight: fillsHeight ? .infinity : nil)
                .padding(.horizontal, PlayerControlsMetrics.portraitHorizontalPadding)
                .padding(.top, PlayerControlsMetrics.portraitTopPadding)
                .padding(.bottom, PlayerControlsMetrics.portraitBottomPadding)
                .playbackControlBackground(in: RoundedRectangle(cornerRadius: PlayerControlsMetrics.portraitCornerRadius), interactive: true)
            }
        }
        .buttonStyle(.playerControl)
    }

    private var range: ClosedRange<Double> {
        let range = player.playbackRange
        return range.lowerBound...max(range.upperBound, range.lowerBound + 0.01)
    }

    /// Like the Mac timeline, times are relative to the trimmed span.
    private var span: Double { range.upperBound - range.lowerBound }
    private var position: Double {
        let current = session.airPlay.isActive
            ? (scrub ?? session.pendingSkipTarget ?? session.airPlay.currentTime)
            : (session.trackpadPosition ?? scrub ?? session.pendingSkipTarget ?? player.currentTime)
        return min(range.upperBound, max(range.lowerBound, current)) - range.lowerBound
    }
    private var disabled: Bool { player.state == .idle || player.state == .loading }

    private var streamingOnly: Bool { session.file?.isFileURL == false && !player.canSeek }

    private var streamLabel: some View {
        Label("Streaming", systemImage: "antenna.radiowaves.left.and.right")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
    }

    private var timeline: some View {
        RelativeSlider(
            value: position + range.lowerBound, range: range, chapters: player.chapters.map(\.startTime),
            label: "Playback position",
            valueText: { timeLabel($0 - range.lowerBound, span: span) + " of " + timeLabel(span, span: span) },
            step: 5, begin: beginTouch, change: move, end: endTouch,
            adjust: { seconds in
                activity = UUID()
                session.skip(by: seconds)
            },
            speedChanged: { name in withAnimation(.easeOut(duration: 0.15)) { speedName = name } },
            hoverChanged: { value in hover = showTimelinePreviews ? value : nil },
            activeChanged: { barActive = $0 },
            advancing: session.isPlaying && scrub == nil && session.pendingSkipTarget == nil ? player.playbackRate : 0
        )
        .anchorPreference(key: TimelineAnchor.self, value: .bounds) { bounds in
            // Mac preview overlay drawn outside the bar's glass; without a pointer hover stays nil.
            guard showTimelinePreviews else { return nil }
            let shown = !disabled && !inDiscMenu && !session.isTrimming && player.decoder != nil ? hover : nil
            return TimelineAnchor(bounds: bounds, hoverX: shown?.x, scrubTime: nil,
                                  chapterTime: shown?.chapterTime, previewID: 0, trackInset: 0)
        }
        .onChange(of: showTimelinePreviews) { _, enabled in
            if !enabled { hover = nil }
        }
        // A disc menu loops a clip with no meaningful timeline, and seeking it is refused anyway.
        .disabled(!player.canSeek || player.duration <= 0 || inDiscMenu)
        .opacity(inDiscMenu ? 0.4 : 1)
    }

    private var inDiscMenu: Bool { session.discMenuOverlay != nil }

    @ViewBuilder private var speedLabel: some View {
        if let speedName {
            Text(speedName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize()
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    private var touching: Bool { touch.phase == .tracking }

    private var elapsed: some View {
        Text(timeLabel(position, span: span))
            .font(.caption.monospacedDigit().weight(touching ? .semibold : .regular))
            .foregroundStyle(touching ? .primary : .secondary)
            .opacity(inDiscMenu ? 0 : 1)
            .animation(.snappy(duration: 0.18), value: touching)
    }

    private var trailingTime: some View {
        Button {
            showRemaining.toggle()
            activity = UUID()
        } label: {
            Text(showRemaining ? "−" + timeLabel(span - position, span: span) : timeLabel(span, span: span))
                .font(.caption.monospacedDigit().weight(touching ? .semibold : .regular))
            .foregroundStyle(touching ? .primary : .secondary)
        }
        .opacity(inDiscMenu ? 0 : 1)
        .animation(.snappy(duration: 0.18), value: touching)
        .disabled(inDiscMenu)
        .accessibilityLabel(showRemaining ? "Time remaining" : "Duration")
        .accessibilityHint("Switches between time remaining and duration")
    }

    private func transport(large: Bool) -> some View {
        let playing = session.airPlay.isActive ? session.airPlay.isPlaying : player.isPlayingOrResuming
        let finished = session.airPlay.isActive ? session.airPlay.isFinished : player.state == .finished
        return PlaybackTransportControls(
            isPlaying: playing,
            isFinished: finished,
            isDisabled: disabled,
            style: large ? .portrait : .touchBar,
            onTogglePlayPause: {
                activity = UUID()
                if session.airPlay.isActive {
                    session.airPlay.togglePlayPause()
                } else {
                    session.togglePlayPause()
                }
            },
            onSkip: { seconds in
                activity = UUID()
                session.skip(by: seconds)
            },
            onPreviousItem: {
                activity = UUID()
                session.previousItem()
            },
            onNextItem: {
                activity = UUID()
                session.nextItem()
            },
            previousItemTitle: session.hasQueue ? session.playlist.previousItem?.title : nil,
            nextItemTitle: session.hasQueue ? session.playlist.nextItem?.title : nil,
            canSeek: player.canSeek
        )
    }

    private var tools: some View {
        PhoneTrackButtons(session: session, compact: !landscape,
                          menu: $menu) { activity = UUID() }
            .disabled(disabled)
    }

    private func beginTouch() {
        guard touch.phase != .tracking else { return }
        session.trackpadScrubber.clear()
        touch.phase = .tracking
        touch.sent = nil
        // Supersedes a release still committing; its cleanup must not clear this touch.
        touch.release &+= 1
    }

    private func move(to value: Double) {
        // UIKit can deliver a final value after the touch has ended.
        if touch.phase == .releasing { return }
        if touch.phase == .idle {
            guard session.discMenu.allows(.timeSearch) else { return }
            beginTouch()
        }
        scrub = value
        if session.airPlay.isActive {
            touch.sent = value
            return
        }
        send(value)
    }

    private func send(_ value: Double) {
        if touch.sent == nil { player.startScrub() }
        touch.sent = value
        player.scrub(to: value)
    }

    private func endTouch() {
        guard touch.phase == .tracking else { return }
        activity = UUID()
        guard let target = touch.sent else {
            touch.phase = .idle
            scrub = nil
            return
        }
        touch.phase = .releasing
        // Keep released position until playback resumes there, not following playhead through commit.
        scrub = target
        let release = touch.release
        if session.airPlay.isActive {
            Task {
                await session.airPlay.seek(to: target)
                guard touch.release == release else { return }
                touch.phase = .idle
                scrub = nil
            }
            return
        }
        Task {
            await player.endScrub()
            guard touch.release == release else { return }
            touch.phase = .idle
            scrub = nil
        }
    }

}

/// Whether the screen is pressed, and when it was last released. Not observable: redrawing the player on
/// release rebuilds open panels before their controls handle the touch, which cancels segmented picker taps.
@MainActor private final class ScreenPress {
    var isDown = false
    var released = ContinuousClock.now
}

/// Reports window presses (first finger down to last up) and whether the first is a mouse/trackpad click,
/// without participating in gesture recognition.
private struct PointerPressObserver: UIViewRepresentable {
    /// Called with `(pressed, isPointer)` when a press begins and when it ends.
    let changed: (Bool, Bool) -> Void

    func makeUIView(context: Context) -> WindowHook { WindowHook(changed: changed) }
    func updateUIView(_ view: WindowHook, context: Context) { view.recognizer.changed = changed }

    final class WindowHook: UIView {
        let recognizer: PressRecognizer

        init(changed: @escaping (Bool, Bool) -> Void) {
            recognizer = PressRecognizer(changed: changed)
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            recognizer.view?.removeGestureRecognizer(recognizer)
            window?.addGestureRecognizer(recognizer)
        }
    }

    /// Stays possible for the whole press and never recognises, so it blocks nothing.
    final class PressRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        var changed: (Bool, Bool) -> Void
        private var pressed = false
        private var isPointer = false

        init(changed: @escaping (Bool, Bool) -> Void) {
            self.changed = changed
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard !pressed, let touch = touches.first else { return }
            pressed = true
            isPointer = touch.type == .indirectPointer
            changed(true, isPointer)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }

        private func finish(_ event: UIEvent) {
            // Another finger may still be down.
            let down = event.touches(for: self)?.contains { $0.phase != .ended && $0.phase != .cancelled }
            guard down != true else { return }
            if pressed { pressed = false; changed(false, isPointer) }
            state = .failed
        }

        override func reset() {
            if pressed { pressed = false; changed(false, isPointer) }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

private extension View {
    /// The iPadOS pointer lifts a free-standing glass button and blends into it; fingers never see it.
    func headerButtonHoverEffect() -> some View {
        contentShape(.hoverEffect, Circle()).hoverEffect(.lift)
    }
}

/// File name capsule contents in player headers; each player supplies its own interactive glass.
struct PlayerFileTitle: View {
    let session: PhoneSession

    var body: some View {
        HStack(spacing: 6) {
            Text(session.file?.lastPathComponent ?? "VidCore")
                .font(.headline).lineLimit(1).truncationMode(.middle)
            if session.warnsAboutEdits {
                Text("Edited")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.white.opacity(0.16), in: Capsule())
                    .fixedSize()
            }
        }
        .padding(.horizontal, 16).frame(height: 44)
    }
}
