// Player windows are AppKit windows rather than SwiftUI `WindowGroup`, whose controller
// answers `newWindowForTab:` with a New Tab button that opens an empty player.

import AppKit
import Observation
import SwiftUI
import VidCoreEngine

@MainActor
@Observable
final class PlayerWindowContext {
    var viewModel: PlayerViewModel?
    @ObservationIgnored var onURLChange: ((URL) -> Void)?

    var url: URL {
        didSet { if url != oldValue { onURLChange?(url) } }
    }

    init(url: URL) {
        self.url = url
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

    var hasWindows: Bool { !controllers.isEmpty }

    func open(_ url: URL) {
        let controller = PlayerWindowController(url: url)
        controllers.append(controller)
        updateTabDragWatch()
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
        activeViewModel = controllers.first {
            $0.window === mainWindow || $0.context.viewModel?.airPlay.ownsWindow(mainWindow) == true
        }?.context.viewModel
    }
}

@MainActor
final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    let context: PlayerWindowContext

    init(url: URL) {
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
        super.init(window: window)
        window.delegate = self

        let hosting = NSHostingController(rootView: PlayerWindowView(context: context))
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 960, height: 540))

        context.onURLChange = { [weak self] url in self?.showURL(url) }
        showURL(url)
        observeViewModel()
    }

    required init?(coder: NSCoder) { nil }

    private func showURL(_ url: URL) {
        window?.title = url.lastPathComponent
        window?.representedURL = url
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
