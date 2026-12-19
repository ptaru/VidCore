import SwiftUI
import UIKit
import VidCoreEngine

/// A media file or disc folder opened for playback. Replaces `UIDocument`'s default read (which
/// loads the whole item into memory) with a reachability check; the player streams from `fileURL`.
/// Ownership: `read(from:)` runs on UIDocument's background queue and touches no stored state;
/// the read-only security scope lives from `init` to `deinit` (`accessingScope` is immutable).
final class MediaDocument: UIDocument {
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

/// Root controller: shows the system document launch view/browser until a file opens, then hosts
/// the SwiftUI player. Each opened file/folder becomes the `MediaDocument` holding the access
/// scope; going back hides the player, stops playback and clears the document.
@MainActor
final class PlayerDocumentViewController: UIDocumentViewController {
    private let session = PhoneSession()
    private var host: PlayerHostingController?
    private var networkPresented = false
    private weak var loadedDocument: MediaDocument?
    private weak var presentedSettings: UIViewController?
    private var playerVisible: UIViewController? { host?.view.isHidden == false ? host : nil }

    /// Lets UIKit's undo gestures and Edit commands use the player's edit history.
    override var undoManager: UndoManager? { session.undoManager }

    override func viewDidLoad() {
        super.viewDidLoad()
        session.closeDocument = { [weak self] in self?.closeDocument() }
        session.openDroppedDocument = { [weak self] url in self?.presentMedia(at: url) }
        session.pictureInPicture.onRestoreUserInterface = { [weak self] in
            guard let self else { return }
            if self.host?.view.isHidden == true { self.setPlayerVisible(true) }
            self.view.layoutIfNeeded()
        }
        launchOptions.title = "VidCore"
        launchOptions.background.backgroundColor = UIColor(
            red: 0x01 / 255, green: 0x4A / 255, blue: 0x99 / 255, alpha: 1)
        launchOptions.backgroundAccessoryView = LaunchGradientView()
        updateLaunchActions()
        let browser = launchOptions.browserViewController
        browser.allowsDocumentCreation = false
        browser.allowsPickingMultipleItems = false
        let settingsItem = UIBarButtonItem(
            image: UIImage(systemName: "gearshape"),
            style: .plain,
            target: self,
            action: #selector(presentSettings)
        )
        settingsItem.menuRepresentation = UIAction (
            title: "Settings",
            image: UIImage(systemName: "gearshape")
        ) { [weak self] _ in self?.presentSettings() }
        browser.additionalLeadingNavigationBarButtonItems = [settingsItem]
        loadCurrentDocument()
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
        controller.modalPresentationStyle = .fullScreen
        (presentedViewController ?? self).present(controller, animated: true) { [weak self] in
            Task { await self?.session.receive(url) }
        }
    }

    #if DEBUG
    private var checkedLaunch = false
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !checkedLaunch else { return }
        checkedLaunch = true
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--network-url"), args.indices.contains(index + 1),
           let url = Self.networkURL(args[index + 1]) {
            playNetworkLocation(url)
        }
    }
    #endif

    private func continueWatching() {
        for recent in session.recents {
            let resolved = BookmarkManager.shared.resolveBookmark(for: recent, logMissing: false) ?? recent
            presentMedia(at: resolved)
            return
        }
        updateLaunchActions()
    }

    @objc private func presentSettings() {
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

    /// Makes `url` the current document. Repeating the open document is ignored unless it failed to load.
    func presentMedia(at url: URL) {
        if networkPresented {
            closeNetworkLocation { [weak self] in self?.presentMedia(at: url) }
            return
        }
        guard !isPresenting(url) else { return }
        guard session.warnsAboutEdits else {
            document = MediaDocument(fileURL: url)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.session.confirmDiscardingEdits(for: "opening another file") else { return }
            // The prompt waited for the user; the same file may have opened, or a save or
            // load may have started, in the meantime.
            guard !self.isPresenting(url), !self.session.busy else { return }
            self.session.discardEditHistory()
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
        let closing = document
        setPlayerVisible(false)
        Task {
            await session.closePlayback()
            guard self.document === closing else { return }
            loadedDocument = nil
            document = nil
            updateLaunchActions()
        }
    }

    private func loadCurrentDocument() {
        guard isViewLoaded, let document = document as? MediaDocument,
              !document.documentState.contains(.closed), document !== loadedDocument else { return }
        loadedDocument = document
        embedPlayer()
        setPlayerVisible(true)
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
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    override var childForStatusBarHidden: UIViewController? { playerVisible }
    override var childForStatusBarStyle: UIViewController? { playerVisible }
    override var childForHomeIndicatorAutoHidden: UIViewController? { playerVisible }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { playerVisible }
}

/// Hosts the player and gives UIKit undo gestures and Edit commands the session's undo history.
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
        let window = UIWindow(windowScene: scene)
        window.rootViewController = PlayerDocumentViewController(document: launchURL.map(MediaDocument.init(fileURL:)))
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

/// Launch-view backdrop: app icon blue darkened so the light title and action tint stay readable,
/// with soft glows drifting slowly; glows hold still under Reduce Motion.
private final class LaunchGradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    /// Size relative to the longer side, closed unit-coordinate drift path, and duration.
    private static let glowSpecs: [(scale: CGFloat, path: [CGPoint], duration: CFTimeInterval)] = [
        (1.1, [CGPoint(x: 0.15, y: 0.1), CGPoint(x: 0.45, y: 0.25), CGPoint(x: 0.3, y: 0.45), CGPoint(x: 0.15, y: 0.1)], 48),
        (0.9, [CGPoint(x: 0.9, y: 0.55), CGPoint(x: 0.65, y: 0.8), CGPoint(x: 0.85, y: 0.95), CGPoint(x: 0.9, y: 0.55)], 60),
        (0.7, [CGPoint(x: 0.7, y: 0.05), CGPoint(x: 0.95, y: 0.3), CGPoint(x: 0.6, y: 0.35), CGPoint(x: 0.7, y: 0.05)], 40),
    ]

    private let glows: [CAGradientLayer]

    override init(frame: CGRect) {
        glows = Self.glowSpecs.map { _ in
            let glow = CAGradientLayer()
            glow.type = .radial
            glow.startPoint = CGPoint(x: 0.5, y: 0.5)
            glow.endPoint = CGPoint(x: 1, y: 1)
            return glow
        }
        super.init(frame: frame)
        isUserInteractionEnabled = false
        let gradient = layer as! CAGradientLayer
        gradient.locations = [0, 0.45, 1]
        gradient.startPoint = CGPoint(x: 0.2, y: 0)
        gradient.endPoint = CGPoint(x: 0.8, y: 1)
        glows.forEach(layer.addSublayer)
        applyPalette()
        NotificationCenter.default.addObserver(
            self, selector: #selector(motionPreferenceChanged),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func applyPalette() {
        let gradient = layer as! CAGradientLayer
        let stops: [UIColor] = [
            UIColor(red: 0x0A / 255, green: 0x5C / 255, blue: 0xB8 / 255, alpha: 1),
            UIColor(red: 0x01 / 255, green: 0x4A / 255, blue: 0x99 / 255, alpha: 1),
            UIColor(red: 0x00 / 255, green: 0x0D / 255, blue: 0x24 / 255, alpha: 1),
        ]
        let glowColours: [(colour: UIColor, alpha: CGFloat)] = [
            (UIColor(red: 0x2E / 255, green: 0xA8 / 255, blue: 0xFF / 255, alpha: 1), 0.55),
            (UIColor(red: 0x6A / 255, green: 0x4C / 255, blue: 0xFF / 255, alpha: 1), 0.35),
            (UIColor(red: 0x00 / 255, green: 0xD4 / 255, blue: 0xE8 / 255, alpha: 1), 0.25),
        ]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.colors = stops.map(\.cgColor)
        for ((glow, _), entry) in zip(zip(glows, Self.glowSpecs), glowColours) {
            let colour = entry.colour.withAlphaComponent(entry.alpha)
            glow.colors = [colour.cgColor, colour.withAlphaComponent(0).cgColor]
        }
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutGlows()
    }

    @objc private func motionPreferenceChanged() { layoutGlows() }

    private func layoutGlows() {
        let side = max(bounds.width, bounds.height)
        guard side > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (glow, spec) in zip(glows, Self.glowSpecs) {
            let points = spec.path.map { CGPoint(x: $0.x * bounds.width, y: $0.y * bounds.height) }
            glow.bounds = CGRect(x: 0, y: 0, width: side * spec.scale, height: side * spec.scale)
            glow.position = points[0]
            glow.removeAnimation(forKey: "drift")
            guard !UIAccessibility.isReduceMotionEnabled else { continue }
            let drift = CAKeyframeAnimation(keyPath: "position")
            drift.values = points.map { NSValue(cgPoint: $0) }
            drift.calculationMode = .cubic
            drift.duration = spec.duration
            drift.repeatCount = .infinity
            drift.isRemovedOnCompletion = false
            glow.add(drift, forKey: "drift")
        }
        CATransaction.commit()
    }
}
