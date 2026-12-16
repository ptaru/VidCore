#if os(macOS)
import AppKit
import OSLog
import QuickLookUI
import SwiftUI
import VidCoreEngine

final class PreviewViewController: NSViewController, QLPreviewingController {
    private static let minimumFullPreviewSize = NSSize(width: 560, height: 300)
    private static weak var playbackOwner: PreviewViewController?
    private static let previewsByWindow = NSMapTable<NSWindow, PreviewViewController>.weakToWeakObjects()

    private let presentation = PreviewPresentation()
    private var hasAppeared = false
    private var isDetachedFromHost = false
    private var session: PreviewSession?
    private var hostingView: NSHostingView<PreviewPlayerView>?
    /// Set on the main actor; read only by `deinit`.
    private nonisolated(unsafe) var windowObservers: [NSObjectProtocol] = []
    /// Set on the main actor; read only by `deinit`.
    private nonisolated(unsafe) var scrollMonitor: Any?

    override func loadView() {
        _ = Self.borderProbe
        _ = Self.observeHostPresentation
        _ = Self.observeHostAttachment
        view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
    }

    private static let borderProbe: Void = {
        let logger = Logger(subsystem: "uk.tarun.vidcore.quicklook", category: "BorderProbe")
        guard let replyClass = NSClassFromString("QLPreviewReply") else {
            logger.notice("QLPreviewReply unavailable")
            return
        }

        let selector = NSSelectorFromString("initWithViewControllerOfPreferredContentSize:minimumSize:title:wantsBorder:")
        guard let method = class_getInstanceMethod(replyClass, selector) else {
            logger.notice("Live-view reply initializer unavailable")
            return
        }
        typealias Initializer = @convention(c) (AnyObject, Selector, NSSize, NSSize, NSString?, Bool) -> Unmanaged<AnyObject>?
        let original = unsafeBitCast(method_getImplementation(method), to: Initializer.self)
        let replacement: @convention(block) (AnyObject, NSSize, NSSize, NSString?, Bool) -> Unmanaged<AnyObject>? = {
            receiver, preferredSize, minimumSize, title, wantsBorder in
            logger.notice("Live-view reply requested border: \(wantsBorder, privacy: .public). Forcing it off.")
            return original(receiver, selector, preferredSize, minimumSize, title, false)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        logger.notice("Installed live-view reply border probe")
    }()

    // Quick Look sends presentation updates through each preview’s service context.
    private static let observeHostPresentation: Void = {
        let modeSelector = NSSelectorFromString("setPreviewMode:")
        let controllerSelector = NSSelectorFromString("previewingController")
        guard let contextClass = NSClassFromString("QLPreviewExtensionServiceContext_mac"),
            let method = class_getInstanceMethod(contextClass, modeSelector),
            let encoding = method_getTypeEncoding(method), String(cString: encoding) == "v24@0:8q16",
            contextClass.instancesRespond(to: controllerSelector)
        else { return }

        typealias Setter = @convention(c) (NSObject, Selector, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let replacement: @convention(block) (NSObject, Int) -> Void = { context, mode in
            original(context, modeSelector, mode)
            nonisolated(unsafe) weak let context = context
            DispatchQueue.main.async {
                let controller = context?.perform(controllerSelector)?.takeUnretainedValue()
                guard let preview = controller as? PreviewViewController else { return }
                let hostMode = PreviewPresentation.HostMode(rawValue: mode)
                guard preview.presentation.hostMode != hostMode else { return }
                preview.presentation.hostMode = hostMode
                preview.updatePlaybackFocus()
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }()

    // Finder can keep the service window key and visible after removing its remote view.
    private static let observeHostAttachment: Void = {
        let dispatchSelector = NSSelectorFromString("connection:handleInvocation:isReply:")
        let geometrySelector = NSSelectorFromString("remoteViewGeometryDidChange:transaction:withReply:")
        let viewControllerSelector = NSSelectorFromString("viewController")
        let selectorGetter = NSSelectorFromString("selector")
        let argumentGetter = NSSelectorFromString("getArgument:atIndex:")
        guard let marshalClass = NSClassFromString("NSViewServiceMarshal"),
            let invocationClass = NSClassFromString("NSInvocation"),
            let dispatch = class_getInstanceMethod(marshalClass, dispatchSelector),
            let geometry = class_getInstanceMethod(marshalClass, geometrySelector),
            let readSelector = class_getInstanceMethod(invocationClass, selectorGetter),
            let readArgument = class_getInstanceMethod(invocationClass, argumentGetter),
            method_getTypeEncoding(dispatch).map({ String(cString: $0) }) == "v36@0:8@16@24B32",
            method_getTypeEncoding(geometry).map({ String(cString: $0) }) ==
                "v136@0:8{?=B{CGRect={CGPoint=dd}{CGSize=dd}}{?=dddd}{CGRect={CGPoint=dd}{CGSize=dd}}}16@120@?128",
            marshalClass.instancesRespond(to: viewControllerSelector)
        else { return }

        typealias Dispatch = @convention(c) (NSObject, Selector, NSObject, NSObject, Bool) -> Void
        typealias ReadSelector = @convention(c) (NSObject, Selector) -> Selector
        typealias ReadArgument = @convention(c) (NSObject, Selector, UnsafeMutableRawPointer, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(dispatch), to: Dispatch.self)
        let getSelector = unsafeBitCast(method_getImplementation(readSelector), to: ReadSelector.self)
        let getArgument = unsafeBitCast(method_getImplementation(readArgument), to: ReadArgument.self)
        let replacement: @convention(block) (NSObject, NSObject, NSObject, Bool) -> Void = {
            marshal, connection, invocation, isReply in
            defer { original(marshal, dispatchSelector, connection, invocation, isReply) }
            guard !isReply, getSelector(invocation, selectorGetter) == geometrySelector else { return }

            // The first CGRect follows the Boolean and its padding. ViewBridge uses
            // a negative size for this host-window frame when the view is detached.
            let detached = withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 13) { storage in
                getArgument(invocation, argumentGetter, UnsafeMutableRawPointer(storage.baseAddress!), 2)
                return Double(bitPattern: storage[3]) < 0 && Double(bitPattern: storage[4]) < 0
            }
            nonisolated(unsafe) weak let marshal = marshal
            DispatchQueue.main.async {
                guard let controller = marshal?.perform(viewControllerSelector)?.takeUnretainedValue() as? NSViewController,
                    let window = controller.viewIfLoaded?.window,
                    let preview = PreviewViewController.previewsByWindow.object(forKey: window)
                else { return }

                guard preview.isDetachedFromHost != detached else { return }
                preview.isDetachedFromHost = detached
                preview.updatePlaybackFocus()
            }
        }
        method_setImplementation(dispatch, imp_implementationWithBlock(replacement))
    }()

    func preparePreviewOfFile(at url: URL) async throws {
        if url.pathExtension.lowercased() == "vidcoreqlprobe" {
            let token = url.deletingPathExtension().lastPathComponent
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("uk.tarun.vidcore.ql-preview-probe"),
                object: token,
                userInfo: nil,
                deliverImmediately: true
            )
            preferredContentSize = NSSize(width: 1, height: 1)
            return
        }
        let previous = session
        let next = PreviewSession(url: url)
        suspendPlayback()
        session = next
        hostingView?.removeFromSuperview()
        hostingView = nil
        if let previous, previous.isPrepared {
            await previous.close()
        }

        do {
            try Task.checkCancellation()
            guard session === next else { throw CancellationError() }
            try await next.player.load(url: url, playlistID: nil, discoverSidecarSubtitles: false)
            try Task.checkCancellation()
            guard session === next else { throw CancellationError() }
            guard let info = next.player.videoInfo, info.width > 0, info.height > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }

            let geometry = next.player.effectiveDisplayGeometry
            let height = geometry.screenshotHeight(width: info.width, height: info.height)
            let videoSize = NSSize(width: height * geometry.aspectRatio, height: height)
            preferredContentSize = preferredPreviewSize(
                for: videoSize,
                aspect: geometry.aspectRatio,
                inlineWidth: inlinePreviewWidth
            )

            let hosting = NSHostingView(rootView: PreviewPlayerView(
                player: next.player,
                fullPreviewSize: fullPreviewSize,
                presentation: presentation,
                trackpadScrubber: next.trackpadScrubber,
                togglePlayback: { [weak self, weak next] in
                    guard let self, let next, self.session === next else { return }
                    self.togglePlayback(next)
                },
                beginTimelineDrag: { [weak next] in next?.trackpadScrubber.clear() }
            ))
            hosting.frame = view.bounds
            hosting.autoresizingMask = [.width, .height]
            view.addSubview(hosting)
            hostingView = hosting
            next.isPrepared = true
            updatePlaybackFocus()
        } catch {
            if session === next { session = nil }
            await next.close()
            throw error
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        hasAppeared = true
        removeWindowObservation()
        guard let window = view.window else { return }
        Self.previewsByWindow.setObject(self, forKey: window)
        let notifications = NotificationCenter.default
        windowObservers = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
        ].map { name in
            notifications.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSWindow.didResignKeyNotification {
                        self?.suspendPlayback()
                    } else {
                        self?.updatePlaybackFocus()
                    }
                }
            }
        }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                self?.handleTrackpadScroll(event) == true
            }
            return handled ? nil : event
        }
        updatePlaybackFocus()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if presentation.hostMode == nil { updatePlaybackFocus() }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        hasAppeared = false
        suspendPlayback()
        removeWindowObservation()
    }

    // Finder's inspector sizes an unloaded preview view to this placeholder height and
    // asks for its natural size only once at load. Report an aspect-fitted size for the
    // widest inspector rather than the current one so it fits at full width and narrower
    // windows letterbox slightly instead of pillarboxing when widened.
    private static let inlinePlaceholderHeight: CGFloat = 128
    // A 400-point Get Info window, Finder's maximum, gives a 368-point preview.
    private static let widestInspectorPreviewWidth: CGFloat = 368

    private var inlinePreviewWidth: CGFloat? {
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height <= Self.inlinePlaceholderHeight + 0.5 else { return nil }
        return max(bounds.width, Self.widestInspectorPreviewWidth)
    }

    private func preferredPreviewSize(for videoSize: NSSize, aspect: Double, inlineWidth: CGFloat?) -> NSSize {
        guard let inlineWidth, aspect > 0 else {
            return panelPreviewSize(for: videoSize, aspect: aspect)
        }
        return NSSize(width: inlineWidth, height: max(1, (inlineWidth / aspect).rounded()))
    }

    private func panelPreviewSize(for videoSize: NSSize, aspect: Double) -> NSSize {
        guard let screen = view.window?.screen ?? NSScreen.main else { return videoSize }

        // Match a native Quick Look movie panel's content bounds, leaving room for chrome and margins.
        let available = screen.visibleFrame.insetBy(dx: 56, dy: 56).size
        guard available.width > 0, available.height > 0 else { return videoSize }
        let limit = NSSize(
            width: min(videoSize.width, available.width),
            height: min(videoSize.height, available.height)
        )
        return VideoDisplayGeometry.fittedRect(aspect: aspect, in: limit).size
    }

    private var fullPreviewSize: NSSize {
        NSSize(
            width: max(Self.minimumFullPreviewSize.width, min(640, preferredContentSize.width / 2)),
            height: max(Self.minimumFullPreviewSize.height, min(360, preferredContentSize.height / 2))
        )
    }

    private func updatePlaybackFocus() {
        guard hasAppeared, let session, session.isPrepared, let window = view.window else { return }
        let isInline = presentation.isInline(size: view.bounds.size, fullPreviewSize: fullPreviewSize)

        if isDetachedFromHost || !window.occlusionState.contains(.visible)
            || (isInline && session.startedAutomatically) {
            if Self.playbackOwner === self { suspendPlayback() }
            return
        }

        guard !isInline, window.isKeyWindow, !session.userPaused,
            session.player.state == .ready || session.player.state == .paused
        else { return }

        takePlaybackFocus()
        session.startedAutomatically = true
        session.player.play()
    }

    private func takePlaybackFocus() {
        guard Self.playbackOwner !== self else { return }
        Self.playbackOwner?.suspendPlayback()
        Self.playbackOwner = self
    }

    private func togglePlayback(_ session: PreviewSession) {
        guard !isDetachedFromHost else { return }
        if session.player.isPlaying {
            session.userPaused = true
            suspendPlayback()
        } else {
            session.userPaused = false
            session.startedAutomatically = false
            takePlaybackFocus()
            if session.trackpadScrubber.isTracking {
                // Trackpad momentum keeps a scrub open: finish it, then play.
                session.trackpadScrubber.finish(for: session.player) { [weak self, weak session] in
                    guard let self, let session, self.session === session,
                        Self.playbackOwner === self, !session.userPaused
                    else { return }
                    session.player.play()
                }
            } else {
                session.player.play()
            }
        }
    }

    private func handleTrackpadScroll(_ event: NSEvent) -> Bool {
        // Finder's inline preview can receive scroll events without being the key window.
        guard hasAppeared, !isDetachedFromHost, let window = view.window,
            event.window === window, window.occlusionState.contains(.visible), let session
        else { return false }

        return session.trackpadScrubber.handle(event, player: session.player, canBegin: {
            view.bounds.contains(view.convert(event.locationInWindow, from: nil))
        })
    }

    private func suspendPlayback() {
        if Self.playbackOwner === self { Self.playbackOwner = nil }
        guard let session else { return }
        session.pause()
        session.trackpadScrubber.finish(for: session.player)
    }

    private func removeWindowObservation() {
        for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
        windowObservers.removeAll()
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
    }

    deinit {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
        if let session {
            Task { await session.close() }
        }
    }
}

/// Volume and mute shared by every Quick Look preview. All previews run in this extension,
/// so its own defaults (in its sandbox container) are global across preview windows.
@MainActor
enum PreviewVolume {
    private static let levelKey = "previewVolume"
    private static let mutedKey = "previewMuted"

    static func restore(to player: MediaPlayer) {
        let defaults = UserDefaults.standard
        if let level = defaults.object(forKey: levelKey) as? Double, level > 0 {
            player.volume = min(level, 1)
        }
        if defaults.bool(forKey: mutedKey) { player.isMuted = true }
    }

    static func save(from player: MediaPlayer) {
        let defaults = UserDefaults.standard
        // Muting sets the volume to 0, so keep the last audible level for unmuting.
        if player.volume > 0 { defaults.set(player.volume, forKey: levelKey) }
        defaults.set(player.isMuted, forKey: mutedKey)
    }
}

@MainActor
private final class PreviewSession {
    let player = MediaPlayer()
    let trackpadScrubber = TrackpadScrubber()
    let url: URL
    let hasSecurityScope: Bool
    var isPrepared = false
    var userPaused = false
    var startedAutomatically = false

    init(url: URL) {
        self.url = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()
        PreviewVolume.restore(to: player)
    }

    func pause() {
        player.wasPlayingBeforeScrub = false
        player.pause()
    }

    func close() async {
        trackpadScrubber.clear()
        pause()
        await player.close()
        await player.setRenderer(nil)
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }
}
#endif
