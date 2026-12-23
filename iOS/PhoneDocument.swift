import MediaCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VidCoreEngine

/// Media file or disc folder opened for playback. Replaces `UIDocument`'s default read (which loads the
/// whole item into memory) with a reachability check; the player streams from `fileURL`.
/// Ownership: `read(from:)` runs on UIDocument's background queue and touches no stored state; the
/// read-only security scope lives from `init` to `deinit` (`accessingScope` is immutable).
/// UIKit holds the launch view until `read(from:)` returns, so the read also opens the media in the player,
/// waiting at most `presentationWait`.
final class MediaDocument: UIDocument {
    /// How long a slow open may hold the launch view before the player appears in its loading state.
    private static let presentationWait: DispatchTimeInterval = .seconds(2)

    private let accessingScope: Bool

    override init(fileURL url: URL) {
        accessingScope = url.startAccessingSecurityScopedResource()
        super.init(fileURL: url)
    }

    deinit {
        if accessingScope { fileURL.stopAccessingSecurityScopedResource() }
    }

    override func read(from url: URL) throws {
        guard try url.checkResourceIsReachable() else { throw CocoaError(.fileReadNoSuchFile) }
        // The open runs on the main actor; waiting for it there would deadlock.
        guard !Thread.isMainThread else { return }
        let id = ObjectIdentifier(self)
        let prepared = DispatchSemaphore(value: 0)
        Task { @MainActor in
            await PlayerDocumentViewController.prepareDocument(id)
            prepared.signal()
        }
        _ = prepared.wait(timeout: .now() + Self.presentationWait)
    }

    /// Launch and drop URLs need their security scope examined to tell whether they are directories.
    static func isFolder(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if url.hasDirectoryPath { return true }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    override func contents(forType typeName: String) throws -> Any {
        throw CocoaError(.fileWriteNoPermission)
    }

    // VidCore does not use Handoff. Returning nil prevents UIDocument from vending an
    // NSUserActivity, avoiding a UIKit crash in UIActivityContinuationManager on document clear.
    override var userActivity: NSUserActivity? {
        get { nil }
        set {}
    }
}

/// Hosts the player once a document opens; each opened file/folder becomes the `MediaDocument` holding access.
@MainActor
final class PlayerDocumentViewController: UIDocumentViewController, UIDocumentPickerDelegate {
    private let session = PhoneSession()
    private var host: PlayerHostingController?
    private var networkPresented = false
    private weak var loadedDocument: MediaDocument?
    /// The document whose file the session was asked to open, before or after it was shown.
    private weak var preparedDocument: MediaDocument?
    /// Every scene's controller, so a document being read can find the one presenting it.
    private static let controllers = NSHashTable<PlayerDocumentViewController>.weakObjects()
    private weak var presentedSettings: UIViewController?
    /// A folder the app was launched with, opened once the launch view has appeared.
    var launchFolder: URL?
    /// The newest request to open something, so a slow folder scan cannot replace a later choice.
    private var openRequest = UUID()
    /// The player governs the status bar and home indicator only while a document is open, so the
    /// launch view has its own while it returns. Network locations are presented, not documents.
    private var playerVisible: UIViewController? {
        guard let host, !host.view.isHidden, document != nil || networkPresented else { return nil }
        return host
    }

    /// Lets UIKit's undo gestures and Edit commands use the player's edit history.
    override var undoManager: UndoManager? { session.undoManager }

    override func viewDidLoad() {
        super.viewDidLoad()
        // UIKit opens a launch document once the view appears, after this.
        Self.controllers.add(self)
        session.closeDocument = { [weak self] in self?.closeDocument() }
        session.openDroppedDocument = { [weak self] url in self?.presentMedia(at: url) }
        session.pictureInPicture.onRestoreUserInterface = { [weak self] in
            guard let self else { return }
            if self.host?.view.isHidden == true { self.setPlayerVisible(true) }
            self.view.layoutIfNeeded()
        }
        launchOptions.foregroundAccessoryView = LaunchSettingsAccessoryView { [weak self] in
            self?.presentSettings()
        }
        updateLaunchActions()
        // The folder document type makes UIKit's default launch browser a folder picker, whose
        // card uses a lighter material. A document browser uses the darker document landing card.
        launchOptions.browserViewController = UIDocumentBrowserViewController(forOpening: nil)
        let browser = launchOptions.browserViewController
        browser.allowsDocumentCreation = false
        browser.allowsPickingMultipleItems = false
        let openFolderItem = UIBarButtonItem(
            title: "Open Folder",
            image: UIImage(systemName: "folder"),
            primaryAction: UIAction { [weak self, weak browser] _ in
                guard let self, let browser else { return }
                self.presentFolderPicker(from: browser)
            }
        )
        let networkItem = UIBarButtonItem(
            title: "Open Network Location",
            image: UIImage(systemName: "globe"),
            primaryAction: UIAction { [weak self] _ in self?.promptForNetworkLocation() }
        )
        let settingsItem = UIBarButtonItem(
            title: "Settings",
            image: UIImage(systemName: "gearshape"),
            primaryAction: UIAction { [weak self] _ in self?.presentSettings() }
        )
        if #available(iOS 27.0, *) {
            openFolderItem.visibilityPriority = .high
            networkItem.visibilityPriority = .low
            settingsItem.visibilityPriority = .low
        }
        browser.additionalTrailingNavigationBarButtonItems = [openFolderItem, networkItem, settingsItem]
        loadCurrentDocument()
    }

    private func presentFolderPicker(from presenter: UIViewController) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = self
        picker.allowsMultipleSelection = false
        presenter.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        presentMedia(at: url)
    }

    private func updateLaunchActions() {
        if let recent = session.recents.first {
            let name = recent.deletingPathExtension().lastPathComponent
            launchOptions.primaryAction = UIAction(
                title: "Continue Watching",
                subtitle: name
            ) { [weak self] _ in
                self?.continueWatching()
            }
        } else {
            launchOptions.primaryAction = nil
        }
        launchOptions.secondaryAction = UIAction(title: "Open Network Location") { [weak self] _ in
            self?.promptForNetworkLocation()
        }
    }

    private static func networkURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https", "rtsp"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return url
    }

    private func promptForNetworkLocation() {
        let prompt = UIAlertController(title: "Open Network Location",
                                       message: "Enter an HTTP, HTTPS or RTSP address.", preferredStyle: .alert)
        let open = UIAlertAction(title: "Open", style: .default) { [weak self, weak prompt] _ in
            guard let prompt, let url = Self.networkURL(prompt.textFields?.first?.text) else { return }
            // UIKit dismisses an alert when its action fires. Wait for that transition
            // before presenting the full-screen player from the launch controller.
            if let transition = prompt.transitionCoordinator,
               transition.animate(alongsideTransition: nil, completion: { _ in self?.playNetworkLocation(url) }) {
                return
            }
            if prompt.presentingViewController != nil {
                prompt.dismiss(animated: true) { self?.playNetworkLocation(url) }
            } else {
                self?.playNetworkLocation(url)
            }
        }
        open.isEnabled = false
        prompt.addTextField { field in
            field.placeholder = "https://example.com/video.mkv"
            field.keyboardType = .URL
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.smartQuotesType = .no
            field.smartDashesType = .no
            field.returnKeyType = .go
            field.addAction(UIAction { [weak field] _ in
                open.isEnabled = Self.networkURL(field?.text) != nil
            }, for: .editingChanged)
        }
        prompt.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        prompt.addAction(open)
        prompt.preferredAction = open
        (presentedViewController ?? self).present(prompt, animated: true)
    }

    // The document browser owns the launch screen. Cover it while playing a URL,
    // without creating a UIDocument or granting the URL access to local files.
    private func playNetworkLocation(_ url: URL) {
        guard !networkPresented, document == nil else { return }
        let controller = host ?? PlayerHostingController(session: session)
        if controller.parent != nil {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        host = controller
        networkPresented = true
        controller.view.backgroundColor = .black
        controller.view.isHidden = false
        session.setPlayerOnScreen(true)
        controller.modalPresentationStyle = .fullScreen
        (presentedViewController ?? self).present(controller, animated: true) { [weak self] in
            Task { await self?.session.receive(url) }
        }
    }

    #if DEBUG
    private var checkedLaunch = false
    #endif

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let folder = launchFolder {
            launchFolder = nil
            presentMedia(at: folder)
        }
        #if DEBUG
        guard !checkedLaunch else { return }
        checkedLaunch = true
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--stem-timing") {
            Task { await PhoneSession.checkStemTiming() }
        }
        if args.contains("--karaoke-check") {
            Task { await PhoneSession.checkKaraoke() }
        }
        if args.contains("--karaoke-fault-check") {
            Task { await PhoneSession.checkKaraokeFaults() }
        }
        if args.contains("--suspension-check") {
            Task { await PhoneSession.checkSuspension() }
        }
        if let index = args.firstIndex(of: "--network-url"), args.indices.contains(index + 1),
           let url = Self.networkURL(args[index + 1]) {
            playNetworkLocation(url)
        }
        #endif
    }

    private func continueWatching() {
        for recent in session.recents {
            let resolved = BookmarkManager.shared.resolveBookmark(for: recent, logMissing: false) ?? recent
            // Before a relaunch the list is still here, with any changes made to it.
            if !session.playlist.contains(resolved), let folder = session.recentFolder {
                presentMedia(at: folder, startingAt: resolved)
            } else {
                presentMedia(at: resolved)
            }
            return
        }
        updateLaunchActions()
    }

    private func presentSettings() {
        if let presentedSettings, presentedSettings.presentingViewController != nil { return }
        let panel = PlayerPanel(session: session, panel: .settings)
            .onDisappear { [weak self] in self?.updateLaunchActions() }
        let controller = UIHostingController(rootView: panel)
        controller.modalPresentationStyle = .pageSheet
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
        guard !presenter.isBeingDismissed, presenter.view.window != nil else { return }
        presentedSettings = controller
        presenter.present(controller, animated: true)
    }

    override func documentDidOpen() {
        super.documentDidOpen()
        loadCurrentDocument()
    }

    /// Called from `MediaDocument.read(from:)` while UIKit still shows the launch view (or the
    /// previous file). A second read of the same document, such as a revert, opens nothing.
    static func prepareDocument(_ id: ObjectIdentifier) async {
        for controller in controllers.allObjects {
            guard let document = controller.document as? MediaDocument,
                  ObjectIdentifier(document) == id else { continue }
            guard controller.preparedDocument !== document else { return }
            controller.preparedDocument = document
            await controller.session.prepare(document.fileURL)
            return
        }
    }

    /// Opens a file/disc, or an ordinary folder's media as a playlist starting at `start`; a missing start opens alone.
    func presentMedia(at url: URL, startingAt start: URL? = nil) {
        let request = UUID()
        openRequest = request
        guard MediaDocument.isFolder(url) else {
            presentDocument(at: url)
            return
        }
        // Held through the scan; the playlist or the disc's document then takes its own access.
        let scoped = url.startAccessingSecurityScopedResource()
        Task { @MainActor [weak self] in
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let expanded = await PlaylistLoader.expanding([url])
            guard let self, self.openRequest == request else { return }
            let listed = start?.standardizedFileURL
            if let start, !expanded.entries.contains(where: { $0.location.standardizedFileURL == listed }) {
                self.presentDocument(at: start)
                return
            }
            guard let first = expanded.entries.first else {
                self.showNothingToPlay(in: url)
                return
            }
            // A disc folder expands to itself.
            guard first.location != url else {
                self.presentDocument(at: url)
                return
            }
            self.presentDocument(at: listed ?? first.location.standardizedFileURL) { [session = self.session] in
                session.playlist.holdAccess(to: url)
                BookmarkManager.shared.saveBookmark(for: url)
                session.playlist.replace(with: expanded, startingAt: listed)
                session.playlist.sourceFolder = url
                // Continuing keeps the folder's repeat and shuffle; opening it afresh starts with neither.
                let modes = start == nil ? (repeat: .off, shuffled: false) : session.recentModes
                session.playlist.restoreModes(repeat: modes.repeat, shuffled: modes.shuffled)
            }
        }
    }

    private func showNothingToPlay(in folder: URL) {
        let alert = UIAlertController(title: "Nothing to play in “\(folder.lastPathComponent)”",
                                      message: "VidCore found no video or audio files it can open.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
        presenter.present(alert, animated: true)
    }

    /// Makes `url` the current document. Repeating the open document is ignored unless it failed to
    /// load. `willOpen` runs once `url` is certain to play, after any unsaved-edit prompt.
    private func presentDocument(at url: URL, willOpen: (() -> Void)? = nil) {
        if networkPresented {
            closeNetworkLocation { [weak self] in self?.presentDocument(at: url, willOpen: willOpen) }
            return
        }
        guard !isPresenting(url) else {
            willOpen?()
            session.playlist.noteOpened(url)
            return
        }
        guard session.warnsAboutEdits else {
            willOpen?()
            document = MediaDocument(fileURL: url)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.session.confirmDiscardingEdits(for: "opening another file") else {
                self.session.playlist.selectionCancelled()
                return
            }
            // The prompt waited for the user; the same file may have opened, or a save or
            // load may have started, in the meantime.
            guard !self.isPresenting(url), !self.session.busy else {
                self.session.playlist.selectionCancelled()
                return
            }
            self.session.discardEditHistory()
            willOpen?()
            self.document = MediaDocument(fileURL: url)
        }
    }

    private func isPresenting(_ url: URL) -> Bool {
        guard let current = document, current.fileURL == url,
              !current.documentState.contains(.closed) else { return false }
        return session.file == url || session.busy
    }

    func sceneWillResignActive() { session.isSceneActive = false }
    func sceneDidEnterBackground() { session.isSceneActive = false; session.enterBackground() }
    func sceneWillEnterForeground() { session.enterForeground() }
    func sceneDidBecomeActive() { session.isSceneActive = true; session.enterForeground(becameActive: true) }

    private func closeNetworkLocation(completion: (() -> Void)? = nil) {
        guard let host, !host.isBeingDismissed else { return }
        networkPresented = false
        session.setPlayerOnScreen(false)
        let closing = Task { await session.closePlayback() }
        host.presentingViewController?.dismiss(animated: true) { [weak self] in
            self?.host = nil
            self?.updateLaunchActions()
            Task {
                await closing.value
                completion?()
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--network-check") {
                    print("NetworkCheck returned", self?.view.window != nil, self?.session.file == nil)
                }
                #endif
            }
        }
    }

    private func closeDocument() {
        if networkPresented {
            closeNetworkLocation()
            return
        }
        // Unsaved edits are confirmed before the document is closed. The discard flow clears
        // them first, so this only runs the prompt when something else asks to close.
        if session.warnsAboutEdits {
            session.requestClose()
            return
        }
        // Clearing the document makes UIKit shrink the player back into the file's icon, animating
        // the player as it is now; leave it intact (paused) and tear down once the launch view returns.
        session.player.pause()
        host?.view.isUserInteractionEnabled = false
        loadedDocument = nil
        preparedDocument = nil
        document = nil
        updateLaunchActions()
        // The launch view now owns the status bar and home indicator; see `playerVisible`.
        refreshPlayerPreferences()
        // UIKit starts the return transition on its launch view controller during this run-loop turn;
        // tear down when it completes, or at once if the launch view is already up.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.document == nil else { return }
            let launch = self.children.first { $0 !== self.host }
            guard let transition = self.transitionCoordinator ?? launch?.transitionCoordinator else {
                self.finishClosing()
                return
            }
            transition.animate(alongsideTransition: nil) { [weak self] _ in self?.finishClosing() }
        }
    }

    /// Hides and empties the player under the returned launch view; a document opened meanwhile owns it instead.
    private func finishClosing() {
        host?.view.isUserInteractionEnabled = true
        guard document == nil else { return }
        setPlayerVisible(false)
        Task { await session.closePlayback() }
    }

    private func loadCurrentDocument() {
        guard isViewLoaded, let document = document as? MediaDocument,
              !document.documentState.contains(.closed), document !== loadedDocument else { return }
        loadedDocument = document
        embedPlayer()
        setPlayerVisible(true)
        // Usually opened during the read; not if UIKit read it before this controller existed.
        guard preparedDocument !== document else { return }
        preparedDocument = document
        let url = document.fileURL
        Task { await session.receive(url) }
    }

    private func embedPlayer() {
        guard host == nil else { return }
        let host = PlayerHostingController(session: session)
        host.view.backgroundColor = .black
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        self.host = host
    }

    private func setPlayerVisible(_ visible: Bool) {
        guard let host else { return }
        host.view.isHidden = !visible
        if visible { view.bringSubviewToFront(host.view) }
        session.setPlayerOnScreen(visible)
        refreshPlayerPreferences()
    }

    private func refreshPlayerPreferences() {
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    override var childForStatusBarHidden: UIViewController? { playerVisible }
    override var childForStatusBarStyle: UIViewController? { playerVisible }
    override var childForHomeIndicatorAutoHidden: UIViewController? { playerVisible }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { playerVisible }
}

@MainActor
private final class PlayerHostingController: UIHostingController<PhonePlayer> {
    private let session: PhoneSession

    init(session: PhoneSession) {
        self.session = session
        super.init(rootView: PhonePlayer(session: session))
    }

    @MainActor @preconcurrency required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var undoManager: UndoManager? { session.undoManager }
}

/// The scene delegate is named in the Info.plist scene manifest, so restored sessions use it too.
@main
@MainActor
final class PhoneAppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        ResumePlayback.migrate()
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        configuration.sceneClass = UIWindowScene.self
        configuration.delegateClass = PhoneSceneDelegate.self
        return configuration
    }
}

@MainActor
final class PhoneSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var documentController: PlayerDocumentViewController? {
        window?.rootViewController as? PlayerDocumentViewController
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        // A launch document goes to init(document:). Assigning it once the window is visible makes
        // UIDocumentViewController open it twice (on assignment and on appearance), which UIKit asserts on.
        var launchURL = Self.fileURL(in: connectionOptions)
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--phone-check") || arguments.contains("--decode-check") {
            launchURL = Bundle.main.url(forResource: "hevc-srt.mkv", withExtension: nil)
        }
        #endif
        // A folder may be a playlist rather than a document, which takes a scan to tell.
        let launchFolder = launchURL.flatMap { MediaDocument.isFolder($0) ? $0 : nil }
        if launchFolder != nil { launchURL = nil }
        let window = UIWindow(windowScene: scene)
        let controller = PlayerDocumentViewController(document: launchURL.map(MediaDocument.init(fileURL:)))
        controller.launchFolder = launchFolder
        window.rootViewController = controller
        self.window = window
        window.makeKeyAndVisible()
    }

    private static func fileURL(in options: UIScene.ConnectionOptions) -> URL? {
        if let url = options.urlContexts.lazy.map(\.url).first(where: \.isFileURL) {
            return url
        }
        for activity in options.userActivities {
            if let url = activity.webpageURL, url.isFileURL { return url }
            if let url = activity.referrerURL, url.isFileURL { return url }
        }
        return nil
    }

    // Lifecycle goes through the scene delegate rather than SwiftUI `onReceive`, which is not
    // reliably delivered to a hosting view while the scene is in the background.
    func sceneWillResignActive(_ scene: UIScene) { documentController?.sceneWillResignActive() }
    func sceneDidEnterBackground(_ scene: UIScene) { documentController?.sceneDidEnterBackground() }
    func sceneWillEnterForeground(_ scene: UIScene) { documentController?.sceneWillEnterForeground() }
    func sceneDidBecomeActive(_ scene: UIScene) { documentController?.sceneDidBecomeActive() }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        open(URLContexts)
    }

    private func open(_ contexts: Set<UIOpenURLContext>) {
        guard let url = contexts.first(where: { $0.url.isFileURL })?.url else { return }
        documentController?.presentMedia(at: url)
    }
}

/// Launch-view Settings button in the top trailing corner (launch view offers only two actions; touches pass through).
private final class LaunchSettingsAccessoryView: UIView {
    init(action: @escaping () -> Void) {
        super.init(frame: .zero)
        var configuration = UIButton.Configuration.glass()
        configuration.image = UIImage(systemName: "gearshape")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .title3)
        configuration.cornerStyle = .capsule
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = "Settings"
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 48),
            button.heightAnchor.constraint(equalTo: button.widthAnchor),
            button.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -20),
            button.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
