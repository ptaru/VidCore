// Player windows are AppKit windows rather than SwiftUI `WindowGroup`, whose controller
// answers `newWindowForTab:` with a New Tab button that opens an empty player.

import AppKit
import MediaCore
import Observation
import SwiftUI
import VidCoreEngine

@MainActor
@Observable
final class PlayerWindowContext {
    var viewModel: PlayerViewModel?
    let playlist = Playlist()
    var isPointerInSidebar = false
    var activeSidebar: PlayerSidebarPanel? {
        didSet {
            let wantPlaylist = activeSidebar == .playlist
            if playlist.isSidebarVisible != wantPlaylist {
                playlist.isSidebarVisible = wantPlaylist
            }
        }
    }
    @ObservationIgnored var onURLChange: ((URL) -> Void)?

    /// The file the window shows: the playlist's current item; nil in an empty New Playlist window.
    private(set) var url: URL? {
        didSet { if let url, url != oldValue { onURLChange?(url) } }
    }
    /// Changes on every load, so the same file can be loaded again (a playlist may list it twice).
    private(set) var loadRequest = UUID()

    init(url: URL?) {
        self.url = url
        playlist.onSidebarVisibleChange = { [weak self] visible in
            guard let self else { return }
            if visible, self.activeSidebar != .playlist {
                self.activeSidebar = .playlist
            } else if !visible, self.activeSidebar == .playlist {
                self.activeSidebar = nil
            }
        }
    }

    func toggleSidebar(_ panel: PlayerSidebarPanel) {
        activeSidebar = activeSidebar == panel ? nil : panel
    }

    func showSidebar(_ panel: PlayerSidebarPanel) {
        activeSidebar = panel
    }

    func closeSidebar() {
        activeSidebar = nil
    }

    func load(_ url: URL) {
        self.url = url
        loadRequest = UUID()
    }

    /// True while the previous item's picture stays up for the next one (for `--playlist-test`).
    var isHandingOver = false

    /// Replaces the playlist with `expanded` and plays the first item.
    func replace(with expanded: PlaylistLoader.Expanded) {
        guard let first = setPlaylist(expanded) else { return }
        load(first.url)
    }

    /// Fills the playlist without loading; for a new window, whose view loads `url` itself.
    @discardableResult
    func setPlaylist(_ expanded: PlaylistLoader.Expanded) -> Playlist.Item? {
        let items = expanded.entries.map { Playlist.Item(url: $0.location, title: $0.title, duration: $0.duration) }
        guard let first = items.first else { return nil }
        for url in expanded.scopedURLs { playlist.holdAccess(to: url) }
        playlist.reset(items, name: expanded.name)
        playlist.fileURL = expanded.playlistFile
        return first
    }
}

@MainActor
@Observable
final class PlayerWindows {
    static let shared = PlayerWindows()

    /// Player in the main window for menu commands; nil while another app window is main.
    /// Main rather than key: menus, popovers and panels take key but never main. Key changes
    /// and app activation are also followed (inactive windows post no `didBecomeMain`).
    private(set) var activeViewModel: PlayerViewModel?
    /// The main player window's playlist, including an empty New Playlist window with no player yet.
    private(set) var activePlaylist: Playlist?
    /// The main player window's context.
    private(set) var activeContext: PlayerWindowContext?

    @ObservationIgnored private var controllers: [PlayerWindowController] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastFrameTopLeft: NSPoint?
    @ObservationIgnored private var dragWatch: Timer?

    private init() {
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didBecomeKeyNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                // Window notifications are posted on the main thread.
                nonisolated(unsafe) let notification = notification
                MainActor.assumeIsolated {
                    guard let self, let window = notification.object as? NSWindow else { return }
                    // Key changes only ever select a player; menus and panels must not clear it.
                    if name == NSWindow.didBecomeKeyNotification, !self.isPlayer(window) { return }
                    self.updateActive(mainWindow: window)
                }
            })
        }
        observers.append(center.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateTabDragWatch()
                guard let window = NSApp.mainWindow ?? NSApp.keyWindow else { return }
                self.updateActive(mainWindow: window)
            }
        })
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTabDragWatch() }
        })
    }

    /// True while a window is open or one is still being prepared (a folder being scanned).
    var blocksUpdatePrompt: Bool {
        pendingOpens > 0 || controllers.contains { controller in
            guard let model = controller.context.viewModel else { return true }
            return model.isPlaying || model.player.state == .loading || model.pictureInPicture.isActive
        }
    }

    var hasWindows: Bool { !controllers.isEmpty || pendingOpens > 0 }
    @ObservationIgnored private var pendingOpens = 0

    /// Opens files, folders or playlist files; several files make one playlist when Settings say so.
    func open(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if urls.count > 1 && !Preferences.opensFilesAsPlaylist {
            for url in urls { open(url) }
            return
        }
        pendingOpens += 1
        Task {
            let expanded = await PlaylistLoader.expanding(urls)
            pendingOpens -= 1
            guard !expanded.entries.isEmpty else {
                let alert = NSAlert()
                alert.messageText = "Nothing to play in “\(urls[0].lastPathComponent)”"
                alert.informativeText = "VidCore found no video or audio files it can open."
                alert.runModal()
                return
            }
            if let file = expanded.playlistFile { RecentDocuments.shared.noteOpened(file) }
            open(expanded)
        }
    }

    func open(_ expanded: PlaylistLoader.Expanded) {
        guard let first = expanded.entries.first else { return }
        let controller = makeController(url: first.location)
        controller.context.setPlaylist(expanded)
        if expanded.entries.count > 1 { controller.context.playlist.isSidebarVisible = true }
        show(controller)
    }

    func open(_ url: URL) {
        show(makeController(url: url))
    }

    /// A window restored by macOS with its playlist; nil when none of its files can be found.
    func restore(_ snapshot: PlaylistSnapshot) -> NSWindow? {
        let controller = makeController(url: nil)
        guard let start = controller.context.playlist.restore(snapshot) else {
            controller.close()
            return nil
        }
        controller.context.load(start.url)
        controller.showWindow(nil)
        return controller.window
    }

    /// A window with an empty playlist, open in its sidebar, to drop or add files into.
    func openEmptyPlaylist() {
        let controller = makeController(url: nil)
        controller.context.playlist.isSidebarVisible = true
        show(controller)
    }

    private func makeController(url: URL?) -> PlayerWindowController {
        let controller = PlayerWindowController(url: url)
        controllers.append(controller)
        updateTabDragWatch()
        return controller
    }

    private func show(_ controller: PlayerWindowController) {
        if let window = controller.window {
            if let lastFrameTopLeft {
                self.lastFrameTopLeft = window.cascadeTopLeft(from: lastFrameTopLeft)
            } else {
                window.center()
                lastFrameTopLeft = window.cascadeTopLeft(from: NSPoint(x: window.frame.minX, y: window.frame.maxY))
            }
            controller.showWindow(nil)
        }
    }

    var hasEditedWindows: Bool {
        controllers.contains { $0.context.viewModel?.warnsAboutEdits == true }
    }

    /// Asks about each edited window in turn before quitting; `completion` gets false if any cancels.
    func reviewEditedWindowsBeforeQuit(completion: @escaping (Bool) -> Void) {
        let edited = controllers.filter { $0.context.viewModel?.warnsAboutEdits == true }
        func review(_ remaining: ArraySlice<PlayerWindowController>) {
            guard let next = remaining.first else {
                completion(true)
                return
            }
            next.askToSaveChanges { proceed in
                if proceed { review(remaining.dropFirst()) } else { completion(false) }
            }
        }
        review(edited[...])
    }

    fileprivate func didClose(_ controller: PlayerWindowController) {
        controllers.removeAll { $0 === controller }
        if controllers.isEmpty { lastFrameTopLeft = nil }
        updateTabDragWatch()
        updateActive(mainWindow: NSApp.mainWindow)
    }

    fileprivate func viewModelChanged(in controller: PlayerWindowController) {
        guard let window = controller.window else { return }
        // A window opened while the app is inactive is frontmost but neither main nor key yet.
        let isFrontmost = NSApp.orderedWindows.first { $0.canBecomeMain && $0.isVisible } === window
        if window.isMainWindow || window.isKeyWindow || isFrontmost {
            activeViewModel = controller.context.viewModel
            activePlaylist = controller.context.playlist
        }
    }

    /// A dragged tab gets a private tear-off window, while windows it passes over see no drag
    /// events and tab-bar presses never reach event monitors. While players exist and the app
    /// is active, watch for that window and show every player's controls with it.
    private func updateTabDragWatch() {
        if controllers.isEmpty || !NSApp.isActive {
            dragWatch?.invalidate()
            dragWatch = nil
            setTabDragging(false)
        } else if dragWatch == nil {
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkTabDrag() }
            }
            timer.tolerance = 0.02
            // Common modes keep it firing inside AppKit's tab drag loop.
            RunLoop.main.add(timer, forMode: .common)
            dragWatch = timer
        }
    }

    private func checkTabDrag() {
        let dragging = NSApp.windows.contains {
            $0.isVisible && NSStringFromClass(type(of: $0)).contains("TearOffTab")
        }
        setTabDragging(dragging)
    }

    @ObservationIgnored private var isTabDragging = false

    private func setTabDragging(_ dragging: Bool) {
        guard dragging != isTabDragging else { return }
        isTabDragging = dragging
        for controller in controllers {
            controller.context.viewModel?.isWindowDragTarget = dragging
        }
    }

    private func isPlayer(_ window: NSWindow) -> Bool {
        controllers.contains { $0.window === window || $0.context.viewModel?.airPlay.ownsWindow(window) == true }
    }

    private func updateActive(mainWindow: NSWindow?) {
        let controller = controllers.first {
            $0.window === mainWindow || $0.context.viewModel?.airPlay.ownsWindow(mainWindow) == true
        }
        activeViewModel = controller?.context.viewModel
        activePlaylist = controller?.context.playlist
        activeContext = controller?.context
        if let activeViewModel {
            NowPlayingManager.shared.activate(activeViewModel)
        }
    }
}

@MainActor
final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    let context: PlayerWindowContext

    init(url: URL?) {
        context = PlayerWindowContext(url: url)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.tabbingMode = .automatic
        window.tabbingIdentifier = "VidCorePlayer"
        window.collectionBehavior.insert(.fullScreenPrimary)
        // PlayerView draws the title bar's backdrop so it fades with the controls.
        window.titlebarAppearsTransparent = true
        window.isRestorable = true
        window.identifier = PlayerWindowRestoration.identifier
        window.restorationClass = PlayerWindowRestoration.self
        super.init(window: window)
        window.delegate = self

        let hosting = NSHostingController(rootView: PlayerWindowView(context: context))
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 960, height: 540))

        context.onURLChange = { [weak self] url in self?.showURL(url) }
        context.playlist.undoManager = window.undoManager
        if let url {
            context.playlist.reset([Playlist.Item(url: url)])
            showURL(url)
        } else {
            window.title = "Untitled Playlist"
        }
        observeViewModel()
        observePlaylist()
    }

    required init?(coder: NSCoder) { nil }

    private func showURL(_ url: URL) {
        window?.title = url.lastPathComponent
        window?.representedURL = url.isFileURL ? url : nil
    }

    /// Asks macOS to save the window's state again when its playlist changes.
    private func observePlaylist() {
        withObservationTracking {
            let playlist = context.playlist
            _ = (playlist.items, playlist.currentID, playlist.repeatMode, playlist.isShuffled,
                 playlist.isSidebarVisible, playlist.name)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.window?.invalidateRestorableState()
                self?.observePlaylist()
            }
        }
    }

    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
        guard !context.playlist.items.isEmpty,
              let data = try? JSONEncoder().encode(PlaylistSnapshot(context.playlist)) else { return }
        state.encode(data as NSData, forKey: PlaylistSnapshot.coderKey)
    }

    private func observeViewModel() {
        withObservationTracking {
            _ = context.viewModel
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                PlayerWindows.shared.viewModelChanged(in: self)
                self.observeViewModel()
            }
        }
    }

    /// Set while a pinned sidebar sits beside the video: live resizing keeps the video area, not
    /// the whole window, at the video's aspect ratio (`contentAspectRatio` cannot leave room).
    var videoAspectLock: (ratio: Double, inset: CGFloat)?
    /// Which side leads the current live resize; nil until the drag first changes the size.
    private var resizeLeadsWithWidth: Bool?

    func windowWillStartLiveResize(_ notification: Notification) { resizeLeadsWithWidth = nil }
    func windowDidEndLiveResize(_ notification: Notification) { resizeLeadsWithWidth = nil }
    /// Width of the pinned sidebar beside the video (0 when floating or hidden), for pinch resizing.
    var trailingInset: CGFloat = 0

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let lock = videoAspectLock, !sender.styleMask.contains(.fullScreen) else { return frameSize }
        let proposed = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let current = sender.contentRect(forFrameRect: sender.frame).size
        var video = NSSize(width: proposed.width - lock.inset, height: proposed.height)
        // The first change in a drag picks the leading side for the whole drag: deciding per event
        // flips whenever a corner drag moves along one axis only, which makes the window twitch.
        if resizeLeadsWithWidth == nil, proposed != current {
            resizeLeadsWithWidth = proposed.width != current.width
        }
        // Whole points, so rounding never nudges the other side back and forth.
        if resizeLeadsWithWidth ?? true {
            video.width = video.width.rounded()
            video.height = (video.width / lock.ratio).rounded()
        } else {
            video.height = video.height.rounded()
            video.width = (video.height * lock.ratio).rounded()
        }
        let content = NSSize(width: video.width + lock.inset, height: video.height)
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard context.viewModel?.warnsAboutEdits == true else { return true }
        askToSaveChanges { [weak sender] proceed in
            // close() skips this check, unlike performClose(_:).
            if proceed { sender?.close() }
        }
        return false
    }

    /// Asks whether to save an edited window; `completion` gets true if saved or discarded, false on cancel/failure.
    func askToSaveChanges(completion: @escaping (Bool) -> Void) {
        guard let window, let viewModel = context.viewModel, viewModel.warnsAboutEdits else {
            completion(true)
            return
        }
        window.makeKeyAndOrderFront(nil)
        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes made to “\(viewModel.url.lastPathComponent)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them. The original file is never modified."
        alert.addButton(withTitle: "Save…")
        alert.addButton(withTitle: "Cancel")
        let dontSave = alert.addButton(withTitle: "Don’t Save")
        dontSave.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak window] response in
            switch response {
            case .alertFirstButtonReturn:
                viewModel.save(window: window, completion: completion)
            case .alertThirdButtonReturn:
                completion(true)
            default:
                completion(false)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        // Removing the hosted view runs its onDisappear, which stops playback and saves the position.
        window?.contentViewController = nil
        PlayerWindows.shared.didClose(self)
    }
}
