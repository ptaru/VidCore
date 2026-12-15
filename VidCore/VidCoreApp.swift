import AppKit
import SwiftUI
import VidCoreEngine

@main
struct VidCoreApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        Preferences.register()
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
            }
            CommandGroup(after: .appSettings) {
                Button("Install Command-Line Tool…") { CommandLineToolInstaller.install() }
            }
            PlaybackCommands()
            CommandGroup(replacing: .newItem) {
                Button("Open File…") { appDelegate.showOpenPanel() }
                    .keyboardShortcut("o", modifiers: .command)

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
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshAudioAfterWake), name: NSWorkspace.didWakeNotification, object: nil)
        didFinishLaunching = true
        openPendingURLs()
        // Give any file-open event queued by Launch Services a chance to create its player.
        DispatchQueue.main.async {
            if !PlayerWindows.shared.hasWindows { self.showOpenPanel() }
        }
    }

    @objc private func refreshAudioAfterWake(_ notification: Notification) {
        NotificationCenter.default.post(name: AudioOutputRouting.didWakeNotification, object: nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showOpenPanel() }
        return flag
    }

    func showOpenPanel() {
        if let openPanel {
            openPanel.makeKeyAndOrderFront(nil)
            return
        }

        let panel = OpenFileHelper.makeVideoOpenPanel()
        openPanel = panel
        panel.begin { [weak self] response in
            guard let self else { return }
            self.openPanel = nil
            if response == .OK, let url = panel.url { self.openMedia(url) }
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

        let urls = pendingURLs
        pendingURLs.removeAll()
        var openedURLs = Set<URL>()
        for url in urls where openedURLs.insert(url).inserted {
            openMedia(url)
        }
    }

    func openMedia(_ url: URL) {
        BookmarkManager.shared.saveBookmark(for: url)
        PlayerWindows.shared.open(url)
    }
}
