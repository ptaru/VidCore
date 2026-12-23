import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

struct PlayerWindowView: View {
    private static let minimumSize = NSSize(width: 480, height: 320)

    let context: PlayerWindowContext
    @State private var viewModel: PlayerViewModel?
    /// The previous item, kept on screen with its last picture until the next one has its first.
    @State private var outgoing: PlayerViewModel?
    @State private var accessedURL: URL?
    @State private var outgoingAccessedURL: URL?
    @State private var windowMinimumSize = Self.minimumSize
    @State private var suppressHistory = false
    /// Set once an item reached start; until then saving its time would erase the resume position.
    @State private var hasReachedStart = false
    @State private var dropZone: PlaylistDropZone?
    @State private var isPinnedSidebarMounted = false
    @State private var isFullScreen = false
    @State private var titlebarHeight: CGFloat = 0
    @State private var fullScreenReveal: CGFloat = 0
    @State private var fullScreenAnimationToken = 0
    private enum PinTransitionPhase {
        case idle
        case hidingFloatingToPin
        case preparingPinnedOpen
        case closingPinnedToUnpin
    }

    @State private var sidebarTransition = PinnedSidebarTransition()
    @State private var displayedSidebar: PlayerSidebarPanel = .playlist
    @State private var isPinnedClosing = false
    @State private var mountFloatingTracks = false
    @State private var mountFloatingPlaylist = false
    @State private var effectivePinned = false
    @State private var pinTransitionPhase: PinTransitionPhase = .idle
    @AppStorage(Preferences.Key.playlistSidebarPinned) private var isSidebarPinned = false
    @AppStorage(Preferences.Key.playlistSidebarWidth) private var sidebarWidth = PlayerSidebarMetrics.defaultWidth
    @State private var contentWidth: CGFloat = 0
    @State private var contentHeight: CGFloat = 0

    private var audioWindow: Bool { (outgoing ?? viewModel)?.isAudioOnly == true }

    private var playlist: Playlist { context.playlist }

    private var currentURL: URL? { context.url }

    private var isSidebarOpen: Bool { context.activeSidebar != nil }

    /// Room a floating sidebar takes over the video, which centred content and controls keep clear of.
    private var sidebarInset: CGFloat {
        isSidebarOpen && !effectivePinned && pinTransitionPhase == .idle && !floatingCoversContent ? sidebarWidth + 10 : 0
    }

    /// In a narrow window the floating sidebar covers the content rather than squeezing it beside itself.
    private var floatingCoversContent: Bool { contentWidth - sidebarWidth < 360 }

    private var floatingWidth: CGFloat {
        floatingCoversContent ? max(0, contentWidth - 20) : sidebarWidth
    }

    private var pushesVideo: Bool {
        isSidebarOpen && effectivePinned && isPinnedSidebarMounted
            && pinTransitionPhase != .closingPinnedToUnpin
            && pinTransitionPhase != .preparingPinnedOpen
    }

    /// Both players while handing over, the outgoing one on top.
    private var players: [PlayerViewModel] {
        [viewModel, outgoing].compactMap { $0 }
    }

    var body: some View {
        PinnedSidebarLayout(
            transition: sidebarTransition,
            preparing: pinTransitionPhase == .preparingPinnedOpen,
            sidebarWidth: sidebarWidth,
            reveal: isFullScreen ? fullScreenReveal : (pushesVideo ? 1 : 0)
        ) {
            ZStack {
                if players.isEmpty {
                    Group {
                        if currentURL == nil {
                            ContentUnavailableView {
                                Label("Empty Playlist", systemImage: "list.bullet.rectangle")
                            } description: {
                                Text("Drag videos, folders or playlists here, or choose File ▸ Add to Playlist….")
                            }
                            .padding(.trailing, sidebarInset)
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black)
                }
                ForEach(players, id: \.identity) { model in
                    PlayerView(viewModel: model, context: context)
                        .allowsHitTesting(model !== outgoing)
                        .environment(\.playerOverlayTrailingInset,
                                     sidebarInset)
                }
                if let viewModel, outgoing == nil {
                    UpNextCard(viewModel: viewModel, playlist: playlist)
                        .padding(.trailing, sidebarInset)
                }
                if let dropZone {
                    PlaylistDropOverlay(zone: dropZone, hasPlaylist: playlist.count > 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGSize.self, of: \.size) { contentWidth = $0.width; contentHeight = $0.height }
            .overlay(alignment: .trailing) {
                let isFloatingTracksVisible = context.activeSidebar == .tracks && !effectivePinned && pinTransitionPhase == .idle
                let isFloatingPlaylistVisible = context.activeSidebar == .playlist && !effectivePinned && pinTransitionPhase == .idle
                let floatingTopPadding = isFullScreen ? 10 : max(titlebarHeight + 10, 10)
                let handleFloatingHideComplete: () -> Void = {
                    if pinTransitionPhase == .hidingFloatingToPin {
                        preparePinnedSidebar()
                    }
                }
                ZStack(alignment: .trailing) {
                    if mountFloatingTracks || isFloatingTracksVisible, let activeModel = viewModel ?? outgoing {
                        FloatingSidebarHost(
                            isVisible: isFloatingTracksVisible,
                            onHideComplete: {
                                mountFloatingTracks = false
                                if context.activeSidebar == .tracks { handleFloatingHideComplete() }
                            }
                        ) {
                            TrackSidebar(
                                viewModel: activeModel,
                                isFloating: true,
                                width: $sidebarWidth,
                                onClose: { context.closeSidebar() }
                            )
                            .onHover { context.isPointerInSidebar = $0 && context.activeSidebar == .tracks }
                        }
                        .id(activeModel.identity)
                        .frame(width: floatingWidth)
                        .padding(.top, floatingTopPadding)
                        .padding(.bottom, 10)
                        .padding(.trailing, 10)
                        .onChange(of: isFloatingTracksVisible, initial: true) {
                            if isFloatingTracksVisible { mountFloatingTracks = true }
                        }
                        .accessibilityHidden(!isFloatingTracksVisible)
                    }
                    if mountFloatingPlaylist || isFloatingPlaylistVisible {
                        FloatingSidebarHost(
                            isVisible: isFloatingPlaylistVisible,
                            onHideComplete: {
                                mountFloatingPlaylist = false
                                if context.activeSidebar == .playlist { handleFloatingHideComplete() }
                            }
                        ) {
                            PlaylistSidebar(
                                playlist: playlist,
                                isFloating: true,
                                width: $sidebarWidth,
                                onClose: { context.closeSidebar() }
                            )
                            .onHover { context.isPointerInSidebar = $0 && context.activeSidebar == .playlist }
                        }
                        .frame(width: floatingWidth)
                        .padding(.top, floatingTopPadding)
                        .padding(.bottom, 10)
                        .padding(.trailing, 10)
                        .onChange(of: isFloatingPlaylistVisible, initial: true) {
                            if isFloatingPlaylistVisible { mountFloatingPlaylist = true }
                        }
                        .accessibilityHidden(!isFloatingPlaylistVisible)
                    }
                }
            }
            if isPinnedSidebarMounted {
                let isPinnedVisible = pushesVideo || isPinnedClosing
                sidebar(isFloating: false)
                    .onHover { context.isPointerInSidebar = $0 && pushesVideo }
                    // AppKit defers drawing off-window forms. Warm them behind the opaque video.
                    .zIndex(-1)
                    .background {
                        if pinTransitionPhase == .preparingPinnedOpen {
                            GeometryReader { geometry in
                                if geometry.size.width > 0 && geometry.size.height > 0 {
                                    Color.clear.task(id: displayedSidebar) {
                                        // Let the list and vibrancy view finish initial layout before
                                        // resizing the window.
                                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                                        guard !Task.isCancelled, pinTransitionPhase == .preparingPinnedOpen,
                                              context.activeSidebar == displayedSidebar, isSidebarPinned else { return }
                                        pinTransitionPhase = .idle
                                    }
                                }
                            }
                        }
                    }
                    .allowsHitTesting(isPinnedVisible)
                    .accessibilityHidden(!isPinnedVisible)
            }
        }
        .ignoresSafeArea()
        .onChange(of: pushesVideo) { wasPushing, pushes in
            if isFullScreen {
                if wasPushing && !pushes { isPinnedClosing = true }
                if pushes { isPinnedClosing = false }
                animateFullScreenSidebar(open: pushes)
            } else if pushes {
                isPinnedClosing = false
            } else if wasPushing {
                isPinnedClosing = true
            }
        }
        .onChange(of: isFullScreen) { _, fullScreen in
            fullScreenAnimationToken += 1
            if fullScreen {
                fullScreenReveal = pushesVideo ? 1 : 0
            } else if !pushesVideo && !isSidebarOpen {
                isPinnedSidebarMounted = false
            }
        }
        .onChange(of: viewModel.map(ObjectIdentifier.init)) { context.viewModel = viewModel }
        .task(id: context.loadRequest) {
            if let currentURL { await loadAndPlay(target: currentURL) }
        }
        .onAppear {
            effectivePinned = isSidebarPinned
            if let active = context.activeSidebar {
                displayedSidebar = active
            }
            isPinnedSidebarMounted = isSidebarOpen && isSidebarPinned
            configurePlaylist()
        }
        .onChange(of: context.activeSidebar) { _, newValue in
            if let newValue {
                displayedSidebar = newValue
                if (effectivePinned && !isPinnedSidebarMounted) || pinTransitionPhase == .hidingFloatingToPin {
                    preparePinnedSidebar()
                }
            } else {
                let wasPreMounting = pinTransitionPhase == .hidingFloatingToPin
                    || pinTransitionPhase == .preparingPinnedOpen
                pinTransitionPhase = .idle
                effectivePinned = isSidebarPinned
                context.isPointerInSidebar = false
                if wasPreMounting && !isPinnedClosing {
                    isPinnedSidebarMounted = false
                }
            }
        }
        .onChange(of: isSidebarPinned) { _, pinned in
            guard isSidebarOpen else {
                effectivePinned = pinned
                pinTransitionPhase = .idle
                return
            }
            if pinned {
                if pinTransitionPhase == .closingPinnedToUnpin {
                    pinTransitionPhase = .idle
                    effectivePinned = true
                } else if !effectivePinned {
                    // Finish the floating animation before constructing the pinned list.
                    pinTransitionPhase = .hidingFloatingToPin
                }
            } else {
                if pinTransitionPhase == .hidingFloatingToPin || pinTransitionPhase == .preparingPinnedOpen {
                    pinTransitionPhase = .idle
                    effectivePinned = false
                    if !pushesVideo && !isPinnedClosing {
                        isPinnedSidebarMounted = false
                    }
                } else if effectivePinned {
                    pinTransitionPhase = .closingPinnedToUnpin
                }
            }
        }
        .onDisappear {
            finishHandOver()
            cleanupCurrent()
            playlist.onSelect = nil
            playlist.mayLeaveCurrent = nil
            playlist.onRepeatChange = nil
            context.viewModel = nil
        }
        .onChange(of: viewModel?.isPlaying ?? false) { wasPlaying, isPlaying in
            playlist.isCurrentPlaying = isPlaying
            if wasPlaying && !isPlaying {
                saveResumePosition()
                playlist.historyChanged()
            }
            if let viewModel {
                NowPlayingManager.shared.update(from: viewModel)
            }
        }
        .onChange(of: viewModel?.playbackState) { _, state in
            if state == .finished { currentItemFinished() }
        }
        .onChange(of: viewModel?.airPlay.isFinished) { _, finished in
            guard finished == true, let viewModel else { return }
            // The engine loops local playback itself; a cast is restarted here.
            if viewModel.player.isLooping {
                Task {
                    await viewModel.airPlay.seek(to: viewModel.player.playbackRange.lowerBound)
                    viewModel.airPlay.play()
                }
            } else {
                currentItemFinished()
            }
        }
        .onChange(of: viewModel?.player.playbackDirection) { _, _ in
            if let viewModel {
                NowPlayingManager.shared.update(from: viewModel)
            }
        }
        .onChange(of: playlist.count) { updateLooping() }
        .onChange(of: [playlist.nextItem?.id, playlist.previousItem?.id]) {
            if let viewModel { NowPlayingManager.shared.update(from: viewModel) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            saveResumePosition()
        }
        .onDrop(of: [.fileURL], delegate: PlaylistWindowDropDelegate(zone: $dropZone, height: contentHeight) { urls, zone in
            handleDrop(urls, zone: zone)
        })
        .frame(minWidth: isPinnedSidebarMounted && !pushesVideo ? Self.minimumSize.width : windowMinimumSize.width,
               minHeight: windowMinimumSize.height, alignment: .topLeading)
        .background {
            TitlebarHeightReader(height: $titlebarHeight)
        }
        .background {
            PlaybackWindowSizing(
                audioWindow: audioWindow,
                aspectRatio: viewModel.map { !$0.isAudioOnly && $0.player.videoInfo != nil ? $0.player.effectiveDisplayAspectRatio : nil } ?? nil,
                naturalSize: viewModel?.videoNaturalSize,
                sizeRequest: viewModel?.windowSizeRequest,
                minimumSize: Self.minimumSize,
                trailingInset: pushesVideo ? sidebarWidth : 0,
                sidebarTransition: sidebarTransition,
                windowMinimumSize: $windowMinimumSize,
                onSidebarTransitionEnd: { isPinnedOpen in
                    if !isFullScreen {
                        isPinnedClosing = false
                        if !isPinnedOpen && !pushesVideo && pinTransitionPhase != .preparingPinnedOpen {
                            isPinnedSidebarMounted = false
                        }
                        if !isPinnedOpen, pinTransitionPhase == .closingPinnedToUnpin {
                            effectivePinned = false
                            pinTransitionPhase = .idle
                        }
                    }
                },
                onFullScreenChange: { fullScreen in
                    isFullScreen = fullScreen
                },
                onFillsBounds: { [viewModel] fill in
                    viewModel?.player.renderer?.setFillsBounds(fill)
                }
            )
        }
    }

    @ViewBuilder
    private func sidebar(isFloating: Bool) -> some View {
        switch displayedSidebar {
        case .playlist:
            PlaylistSidebar(playlist: playlist, isFloating: isFloating, width: $sidebarWidth, onClose: { context.closeSidebar() })
                .frame(width: sidebarWidth)
        case .tracks:
            if let activeModel = viewModel ?? outgoing {
                TrackSidebar(viewModel: activeModel, isFloating: isFloating, width: $sidebarWidth, onClose: { context.closeSidebar() })
                    .frame(width: sidebarWidth)
            }
        }
    }

    private func preparePinnedSidebar() {
        pinTransitionPhase = .preparingPinnedOpen
        effectivePinned = true
        isPinnedSidebarMounted = true
    }

    private func animateFullScreenSidebar(open: Bool) {
        fullScreenAnimationToken += 1
        let token = fullScreenAnimationToken
        withAnimation(.snappy(duration: 0.3)) {
            fullScreenReveal = open ? 1 : 0
        } completion: {
            guard token == fullScreenAnimationToken else { return }
            if !pushesVideo && pinTransitionPhase != .preparingPinnedOpen {
                isPinnedSidebarMounted = false
                isPinnedClosing = false
                if pinTransitionPhase == .closingPinnedToUnpin {
                    effectivePinned = false
                    pinTransitionPhase = .idle
                }
            }
        }
    }

    // MARK: - Playlist

    private func configurePlaylist() {
        playlist.onSelect = { [weak context] item in context?.load(item.url) }
        playlist.mayLeaveCurrent = { [weak context] reason in
            guard let viewModel = context?.viewModel, viewModel.warnsAboutEdits else { return true }
            // An edited item that ends by itself waits at its end rather than discarding edits unasked.
            guard reason == .user else { return false }
            return viewModel.confirmDiscardingEdits(for: "playing another item")
        }
        playlist.onRepeatChange = { [weak context] _ in
            guard let context else { return }
            context.viewModel?.player.isLooping = context.playlist.loopsCurrentItem
        }
    }

    /// Repeat One loops in the engine, as does Repeat All with a single item.
    private func updateLooping() {
        viewModel?.player.isLooping = playlist.loopsCurrentItem
    }

    private func currentItemFinished() {
        guard let viewModel, outgoing == nil, !viewModel.isTrimming, !viewModel.discMenuActive else { return }
        if viewModel.warnsAboutEdits {
            playlist.show("pencil.circle", "Paused at the end", detail: "Save or discard your changes to continue the playlist.")
            return
        }
        // Stopped by the Up Next card's ✕, not by the list running out.
        let isHeld = playlist.holdsAtEnd == playlist.currentID
        guard !playlist.advance(.finished) else { return }
        if !isHeld, playlist.count > 1 {
            playlist.show("checkmark.circle", "End of playlist")
            withAnimation(.snappy) { playlist.isSidebarVisible = true }
        }
    }

    private func handleDrop(_ urls: [URL], zone: PlaylistDropZone) {
        for url in urls { BookmarkManager.shared.saveBookmark(for: url) }
        switch zone {
        case .add:
            Task { await playlist.add(urls) }
            withAnimation(.snappy) { playlist.isSidebarVisible = true }
        case .playNow:
            // Replacing an edited window would discard its edits unasked.
            if viewModel?.warnsAboutEdits == true {
                PlayerWindows.shared.open(urls)
                return
            }
            Task {
                let expanded = await PlaylistLoader.expanding(urls)
                guard !expanded.entries.isEmpty else { return }
                context.replace(with: expanded)
            }
        }
    }

    /// Keeps the outgoing player's last picture on screen while the next item loads.
    private func beginHandOver() {
        guard let previous = viewModel else { return }
        saveResumePosition()
        finishHandOver()
        previous.pause()
        previous.isHandingOver = true
        NowPlayingManager.shared.deactivate(previous)
        outgoing = previous
        context.isHandingOver = true
        outgoingAccessedURL = accessedURL
        accessedURL = nil
        viewModel = nil
    }

    private func finishHandOver() {
        guard let previous = outgoing else { return }
        outgoing = nil
        context.isHandingOver = false
        previous.cleanup()
        outgoingAccessedURL?.stopAccessingSecurityScopedResource()
        outgoingAccessedURL = nil
    }

    /// Waits briefly for the new player's first picture, so the hand-over shows no black frame.
    private func waitForFirstFrame(_ model: PlayerViewModel) async {
        for _ in 0..<90 where !model.player.hasCurrentFrame && !model.didCleanup && !Task.isCancelled {
            if case .error = model.playbackState { return }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    private func loadAndPlay(target: URL) async {
        guard !Task.isCancelled else { return }
        beginHandOver()
        hasReachedStart = false
        let item = playlist.current

        var resolvedTarget = target
        if target.isFileURL, let bookmarked = BookmarkManager.shared.resolveBookmark(for: target),
           bookmarked.startAccessingSecurityScopedResource() {
            resolvedTarget = bookmarked
            accessedURL = bookmarked
        } else if target.isFileURL, target.startAccessingSecurityScopedResource() {
            accessedURL = target
        }

        let launch = LaunchOptions.shared.consumePending()
        suppressHistory = !target.isFileURL || launch?.isAutomated == true

        // A playlist is remembered as a whole when saved; its items are not each added to Recents.
        if !suppressHistory, playlist.count <= 1 {
            RecentDocuments.shared.noteOpened(resolvedTarget)
        }
        let vm = PlayerViewModel(url: resolvedTarget)
        vm.playlist = playlist
        if let outgoing { vm.takeOverAirPlay(from: outgoing) }
        self.viewModel = vm
        updateLooping()
        if !suppressHistory, await vm.discMenu.startIfSupported(for: vm) {
            guard !Task.isCancelled, viewModel === vm, !vm.didCleanup else { return }
            finishHandOver()
            hasReachedStart = true
            // A disc's menu plays here, not on the receiver.
            vm.airPlay.disconnect()
            NowPlayingManager.shared.activate(vm)
            let history = PlaybackHistoryManager.shared
            if let title = history.lastDiscTitle(for: resolvedTarget),
               let time = history.savedPosition(for: resolvedTarget, title: title) {
                vm.discMenu.offerContinue(title: title, at: time)
            }
            return
        }
        guard !Task.isCancelled, !vm.didCleanup else { return }
        await vm.loadVideo()
        guard !Task.isCancelled, !vm.didCleanup else { return }
        if case .error = vm.playbackState {
            finishHandOver()
            itemFailed(item, url: resolvedTarget)
            return
        }
        if let item {
            playlist.update(item.id, duration: vm.duration, isMissing: false)
            await playlist.carriedTracks.apply(to: vm.player)
            guard !Task.isCancelled, viewModel === vm, !vm.didCleanup else { return }
        }
        if !suppressHistory {
            Task { await playlist.fillFromFolder(around: resolvedTarget) }
        }
        NowPlayingManager.shared.activate(vm)
        if let seek = launch?.seekSeconds {
            await vm.player.seek(to: seek)
        } else if !suppressHistory,
            let resume = PlaybackHistoryManager.shared.savedPosition(
                for: resolvedTarget, title: vm.selectedDiscTitle?.titleName, as: PlayerKind(isAudioOnly: vm.isAudioOnly)),
            resume < vm.duration - 5
        {
            await vm.player.seek(to: resume)
        }
        guard !Task.isCancelled, !vm.didCleanup else { return }
        hasReachedStart = true
        await vm.airPlay.castNextItem()
        guard !Task.isCancelled, !vm.didCleanup else { return }
        if !vm.isAudioOnly { await waitForFirstFrame(vm) }
        guard !Task.isCancelled, viewModel === vm, !vm.didCleanup else { return }
        finishHandOver()
        if launch?.startPaused != true {
            vm.play()
        }
        if let scrubSeconds = launch?.scrubTestSeconds {
            await ScrubTest.run(vm, seconds: scrubSeconds)
        }
        if let count = launch?.playlistTestCount, count > 0 {
            Task { await PlaylistTest.run(context, transitions: count, airPlay: launch?.airPlay == true, output: launch?.statsURL) }
        }
        if let schedule = launch?.subtitleTest {
            await SubtitleGenerationTest.run(vm, schedule: schedule)
        }
        if let seconds = launch?.stemTestSeconds {
            await StemSeparationTest.run(vm, seconds: seconds)
        }
        if let launch, launch.airPlay, launch.playlistTestCount == 0, let seconds = launch.playSeconds {
            await AirPlayStatsRecorder.record(
                vm, seconds: seconds, seekTestCount: launch.seekTestCount, reencode: launch.airPlayReencode,
                output: launch.statsURL)
        } else if let seconds = launch?.playSeconds, launch?.playlistTestCount == 0 {
            await PlaybackStatsRecorder.record(
                vm, seconds: seconds, seekTestCount: launch?.seekTestCount ?? 0,
                skipTestCount: launch?.skipTestCount ?? 0, output: launch?.statsURL)
        }
        if let screenshotURL = launch?.screenshotURL {
            try? await Task.sleep(for: .milliseconds(250))
            if let screenshot = await vm.player.captureScreenshot(includeSubtitles: false) {
                let format: ScreenshotFormat
                switch screenshotURL.pathExtension.lowercased() {
                case "heic":
                    format = screenshot.isHDR ? .heicHDR : .heic
                case "jpg", "jpeg":
                    format = .jpeg
                default:
                    format = screenshot.isHDR ? .pngHDR : .png
                }
                if let data = ScreenshotService.encode(screenshot, as: format) {
                    try? data.write(to: screenshotURL)
                }
                let stats = vm.player.renderer?.statistics
                let summary = ScreenshotService.debugSummary(
                    for: screenshot,
                    videoInfo: vm.player.videoInfo,
                    renderPath: stats?.renderMode ?? "",
                    displayPeakNits: stats?.displayPeakNits ?? 0,
                    pts: vm.player.currentFrame?.presentationTime ?? vm.currentTime,
                    format: format,
                    outputURL: screenshotURL
                )
                print(summary)
                fflush(stdout)
            }
        }
        if launch?.quitAfterScreenshot == true, launch?.playlistTestCount == 0,
            launch?.screenshotURL != nil || launch?.playSeconds != nil || launch?.scrubTestSeconds != nil
                || launch?.subtitleTest != nil || launch?.stemTestSeconds != nil
        {
            NSApp.terminate(nil)
        }
    }

    private func itemFailed(_ item: Playlist.Item?, url: URL) {
        guard let item, playlist.count > 1 else {
            viewModel?.airPlay.disconnect()
            return
        }
        playlist.update(item.id, isMissing: true)
        let folder = url.deletingLastPathComponent()
        // Unreadable rather than gone: the sandbox needs the folder granted.
        if !FileManager.default.isReadableFile(atPath: url.path) { playlist.folderNeedingAccess = folder }
        playlist.show("exclamationmark.triangle.fill", "Skipped “\(item.title)”",
                      detail: FileManager.default.fileExists(atPath: url.path) ? "The file couldn’t be opened." : "File not found.")
        if playlist.nextItem == nil || !playlist.advance(.user) { viewModel?.airPlay.disconnect() }
    }

    private func saveResumePosition() {
        guard !suppressHistory, hasReachedStart, let viewModel, !viewModel.isSwitchingDiscTitle else { return }
        if viewModel.discMenuActive {
            // Under the disc's menu, remember the title being watched (not a menu clip).
            guard viewModel.discMenuOverlay == nil, (viewModel.discMenu.state?.titleNumber ?? 0) > 0,
                  let title = viewModel.selectedDiscTitle?.titleName else { return }
            PlaybackHistoryManager.shared.savePosition(
                viewModel.currentTime, duration: viewModel.duration, for: viewModel.url, title: title)
            PlaybackHistoryManager.shared.saveLastDiscTitle(title, for: viewModel.url)
            return
        }
        PlaybackHistoryManager.shared.savePosition(
            viewModel.currentTime,
            duration: viewModel.duration,
            for: viewModel.url, title: viewModel.selectedDiscTitle?.titleName
        )
    }

    private func cleanupCurrent() {
        saveResumePosition()
        viewModel?.cleanup()
        viewModel = nil
        if let accessedURL {
            accessedURL.stopAccessingSecurityScopedResource()
            self.accessedURL = nil
        }
    }
}

extension PlayerViewModel {
    /// Identity for the window's player stack while one item hands over to the next.
    var identity: ObjectIdentifier { ObjectIdentifier(self) }
}
