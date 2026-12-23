import AppKit
import SwiftUI
import VidCoreEngine

@main
struct VidCoreApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        Preferences.register()
        WindowShadow.removeInnerRim()
    }

    var body: some Scene {
        Settings {
            SettingsView()
        }
        .handlesExternalEvents(matching: [])
        // Settings is the sole scene because playback windows are managed by AppKit.
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About VidCore") { appDelegate.showAbout() }
                Button("Check for Updates…") { UpdateController.shared.check() }
            }
            CommandGroup(after: .appSettings) {
                Button("Install Command-Line Tool…") { CommandLineToolInstaller.install() }
            }
            PlaybackCommands()
            CommandGroup(replacing: .newItem) {
                Button("Open File…") { appDelegate.showOpenPanel() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Open Network Location…") { appDelegate.openNetworkLocation() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                PlaylistFileCommands(appDelegate: appDelegate)

                let recents = RecentDocuments.shared.urls
                Menu("Open Recent") {
                    ForEach(recents, id: \.self) { url in
                        Button(FileManager.default.displayName(atPath: url.path)) {
                            appDelegate.openMedia(url)
                        }
                    }
                    if !recents.isEmpty { Divider() }
                    Button("Clear Menu") { RecentDocuments.shared.clear() }
                        .disabled(recents.isEmpty)
                }
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var didFinishLaunching = false
    private var pendingURLs: [URL] = []
    private var openPanel: NSOpenPanel?
    /// Unit tests run inside the app, which should then stay out of the way.
    private let isHostingTests = NSClassFromString("XCTestCase") != nil
    private lazy var aboutWindow: NSWindow = {
        let window = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "About VidCore"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: AboutView())
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
        return window
    }()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // VidCore is dark-only; override the system appearance for every window and panel.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        // Hosting tests: accessory app (no Dock icon or focus theft).
        if isHostingTests { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshAudioAfterWake), name: NSWorkspace.didWakeNotification, object: nil)
        if !LaunchOptions.shared.isAutomated && !isHostingTests {
            UpdateController.shared.start()
        }
        didFinishLaunching = true
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--network-url"), index + 1 < arguments.count,
           let url = networkURL(arguments[index + 1]) {
            PlayerWindows.shared.open(url)
        }
        openPendingURLs()
        // Give any file-open event queued by Launch Services a chance to create its player.
        DispatchQueue.main.async {
            if !PlayerWindows.shared.hasWindows { self.showOpenPanel() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        UpdateController.shared.stop()
    }

    @objc private func refreshAudioAfterWake(_ notification: Notification) {
        NotificationCenter.default.post(name: AudioOutputRouting.didWakeNotification, object: nil)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showOpenPanel() }
        return flag
    }

    private func networkURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https", "rtsp"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return url
    }

    func openNetworkLocation() {
        openPanel?.cancel(nil)
        let alert = NSAlert()
        alert.messageText = "Open Network Location"
        alert.informativeText = "Enter an HTTP, HTTPS or RTSP address."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "https://example.com/video.mkv"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        while alert.runModal() == .alertFirstButtonReturn {
            if let url = networkURL(field.stringValue) {
                PlayerWindows.shared.open(url)
                return
            }
            alert.informativeText = "Enter a valid HTTP, HTTPS or RTSP address."
        }
    }

    func showOpenPanel() {
        guard !isHostingTests else { return }
        if let openPanel {
            openPanel.makeKeyAndOrderFront(nil)
            return
        }

        let panel = OpenFileHelper.makeVideoOpenPanel()
        panel.allowsMultipleSelection = true
        OpenFileHelper.allowPlaylistFiles(in: panel)
        openPanel = panel
        panel.begin { [weak self] response in
            guard let self else { return }
            self.openPanel = nil
            if response == .OK { self.openMedia(panel.urls) }
        }
    }

    func showAbout() {
        aboutWindow.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard PlayerWindows.shared.hasEditedWindows else { return .terminateNow }
        PlayerWindows.shared.reviewEditedWindowsBeforeQuit { proceed in
            sender.reply(toApplicationShouldTerminate: proceed)
        }
        return .terminateLater
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let ignored = LaunchOptions.shared.ignoredOpenPaths
        pendingURLs.append(contentsOf: urls.filter { !ignored.contains($0.standardizedFileURL.path) })
        openPendingURLs()
    }

    private func openPendingURLs() {
        guard didFinishLaunching else { return }

        var seen = Set<URL>()
        let urls = pendingURLs.filter { seen.insert($0).inserted }
        pendingURLs.removeAll()
        openMedia(urls)
    }

    func openMedia(_ url: URL) {
        openMedia([url])
    }

    /// Several files opened together (a Finder selection, a drop on the Dock icon) make one playlist.
    func openMedia(_ urls: [URL]) {
        for url in urls { BookmarkManager.shared.saveBookmark(for: url) }
        PlayerWindows.shared.open(urls)
    }

    func showAddToPlaylistPanel(for playlist: Playlist, in window: NSWindow?) {
        let panel = OpenFileHelper.makeVideoOpenPanel()
        panel.title = "Add to Playlist"
        panel.prompt = "Add"
        panel.allowsMultipleSelection = true
        OpenFileHelper.allowPlaylistFiles(in: panel)
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            let urls = panel.urls
            for url in urls { BookmarkManager.shared.saveBookmark(for: url) }
            Task { await playlist.add(urls) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { panel.begin(completionHandler: handler) }
    }
}
