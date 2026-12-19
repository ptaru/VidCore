import AppKit
import SwiftUI
import VidCoreEngine

/// Routes scroll and pinch events over the player to it before other views see them.
struct TrackpadGestureMonitor: NSViewRepresentable {
    let onScroll: (NSEvent, Bool) -> Bool
    let onMagnify: (NSEvent, Bool) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        MonitorView(onScroll: onScroll, onMagnify: onMagnify)
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onScroll = onScroll
        view.onMagnify = onMagnify
    }

    final class MonitorView: NSView {
        var onScroll: (NSEvent, Bool) -> Bool
        var onMagnify: (NSEvent, Bool) -> Bool
        /// Set on the main actor; read only by `deinit`.
        private nonisolated(unsafe) var monitor: Any?

        init(
            onScroll: @escaping (NSEvent, Bool) -> Bool,
            onMagnify: @escaping (NSEvent, Bool) -> Bool
        ) {
            self.onScroll = onScroll
            self.onMagnify = onMagnify
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.handle(event) == true }
                return handled ? nil : event
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            let isOverPlayer = bounds.contains(convert(event.locationInWindow, from: nil))
            switch event.type {
            case .scrollWheel: return onScroll(event, isOverPlayer)
            case .magnify: return onMagnify(event, isOverPlayer)
            default: return false
            }
        }

        private func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

/// Resizes the player window or toggles full screen for a trackpad pinch, per the chosen action.
@MainActor
final class TrackpadPinchController {
    private struct ResizeGesture {
        /// The video area at the start, without a pinned sidebar.
        let startContentSize: NSSize
        /// Width of a pinned sidebar beside the video, which pinching leaves alone.
        let trailingInset: CGFloat
        let center: NSPoint
        let visibleFrame: NSRect
        var scale: CGFloat = 1
    }

    private enum Gesture {
        case resizing(ResizeGesture)
        case fullScreen(decided: Bool)
        case passive
    }

    private var gesture: Gesture?
    private var totalMagnification: CGFloat = 0

    nonisolated init() {}

    func handle(
        _ event: NSEvent,
        isOverPlayer: Bool,
        action: PinchAction,
        window: NSWindow?,
        isFullScreen: Bool,
        toggleFullScreen: @MainActor () -> Void
    ) -> Bool {
        guard action != .none else {
            reset()
            return false
        }
        let phase = event.phase
        if phase.contains(.mayBegin) { return false }
        let isEnd = phase.contains(.ended) || phase.contains(.cancelled)
        let isStandalone = phase.isEmpty

        if (phase.contains(.began) || isStandalone), gesture != nil {
            finishGesture(window: window)
        }
        if gesture == nil {
            guard isOverPlayer, !isEnd else { return false }
            begin(action, window: window)
        }
        guard let current = gesture else { return false }
        let shouldFinish = isEnd || isStandalone

        var next = current
        switch current {
        case .resizing(var state):
            state.scale += event.magnification
            if let window, let frame = frame(for: state, in: window), frame != window.frame {
                window.setFrame(frame, display: true)
            }
            next = .resizing(state)
        case .fullScreen(let decided):
            totalMagnification += event.magnification
            var decidedNow = decided
            if !decidedNow, totalMagnification != 0 {
                decidedNow = true
                let enlarging = totalMagnification > 0
                let fullScreen = window?.styleMask.contains(.fullScreen) ?? isFullScreen
                if enlarging != fullScreen { toggleFullScreen() }
            }
            next = .fullScreen(decided: decidedNow)
        case .passive:
            break
        }

        if shouldFinish {
            finishGesture(window: window)
        } else {
            gesture = next
        }
        return true
    }

    private func begin(_ action: PinchAction, window: NSWindow?) {
        switch action {
        case .none:
            gesture = .passive
        case .fullScreen:
            totalMagnification = 0
            gesture = .fullScreen(decided: false)
        case .resizeWindow:
            guard let window, !window.styleMask.contains(.fullScreen),
                let screen = window.screen ?? NSScreen.main
            else {
                gesture = .passive
                return
            }
            let inset = (window.delegate as? PlayerWindowController)?.trailingInset ?? 0
            var contentSize = window.contentRect(forFrameRect: window.frame).size
            contentSize.width -= inset
            guard contentSize.width > 0, contentSize.height > 0 else {
                gesture = .passive
                return
            }
            gesture = .resizing(ResizeGesture(
                startContentSize: contentSize,
                trailingInset: inset,
                center: NSPoint(x: window.frame.midX, y: window.frame.midY),
                visibleFrame: screen.visibleFrame
            ))
        }
    }

    /// Scales the video area; a pinned sidebar beside it keeps its width.
    private func frame(for state: ResizeGesture, in window: NSWindow) -> NSRect? {
        let inset = state.trailingInset
        let start = state.startContentSize
        let minimum = NSSize(width: window.contentMinSize.width - inset, height: window.contentMinSize.height)
        var available = window.contentRect(forFrameRect: state.visibleFrame).size
        available.width -= inset
        let minScale = max(minimum.width / start.width, minimum.height / start.height)
        let maxScale = min(available.width / start.width, available.height / start.height)
        guard maxScale > 0 else { return nil }
        var scale = min(max(state.scale, 0.01), maxScale)
        if maxScale >= minScale { scale = max(scale, minScale) }
        let contentSize = NSSize(width: start.width * scale + inset, height: start.height * scale)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
        let visible = state.visibleFrame
        frame.origin.x = clamp(
            state.center.x - frame.width / 2, visible.minX, visible.maxX - frame.width)
        frame.origin.y = clamp(
            state.center.y - frame.height / 2, visible.minY, visible.maxY - frame.height)
        return frame
    }

    private func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
        guard lower <= upper else { return lower }
        return min(max(value, lower), upper)
    }

    private func finishGesture(window: NSWindow?) {
        if let window, let gesture, case .resizing(let state) = gesture {
            // Remembered sizes are the video's, without a pinned sidebar.
            var size = window.contentRect(forFrameRect: window.frame).size
            size.width -= state.trailingInset
            Preferences.recordWindowSize(size)
        }
        reset()
    }

    private func reset() {
        gesture = nil
        totalMagnification = 0
    }
}

struct TitlebarVisibilityFader: NSViewRepresentable {
    let isVisible: Bool
    let recheckToken: Int
    let onWindowChange: (Int?) -> Void
    let onFullScreenChange: (Bool) -> Void
    let onTitlebarHoverChange: (Bool) -> Void
    let onFullScreenTitlebarVisibilityChange: (Bool) -> Void

    func makeNSView(context: Context) -> FaderView {
        FaderView(
            isVisible: isVisible,
            onWindowChange: onWindowChange,
            onFullScreenChange: onFullScreenChange,
            onTitlebarHoverChange: onTitlebarHoverChange,
            onFullScreenTitlebarVisibilityChange: onFullScreenTitlebarVisibilityChange
        )
    }

    func updateNSView(_ view: FaderView, context: Context) {
        view.onWindowChange = onWindowChange
        view.onFullScreenChange = onFullScreenChange
        view.onTitlebarHoverChange = onTitlebarHoverChange
        view.onFullScreenTitlebarVisibilityChange = onFullScreenTitlebarVisibilityChange
        view.setVisible(isVisible, animated: true)
        view.recheckFullScreenTitlebar(token: recheckToken)
    }

    final class FaderView: NSView {
        var onWindowChange: (Int?) -> Void
        var onFullScreenChange: (Bool) -> Void
        var onTitlebarHoverChange: (Bool) -> Void
        var onFullScreenTitlebarVisibilityChange: (Bool) -> Void
        private var isVisible: Bool
        private weak var trackedTitlebarView: NSView?
        private var titlebarTrackingArea: NSTrackingArea?
        private weak var observedTitlebarWindow: NSWindow?
        private var titlebarObservations: [NSKeyValueObservation] = []
        private var lastReportedFullScreen = false
        private var lastReportedTitlebarHover = false
        private var lastReportedTitlebarVisible = false
        private var lastRecheckToken = 0

        init(
            isVisible: Bool,
            onWindowChange: @escaping (Int?) -> Void,
            onFullScreenChange: @escaping (Bool) -> Void,
            onTitlebarHoverChange: @escaping (Bool) -> Void,
            onFullScreenTitlebarVisibilityChange: @escaping (Bool) -> Void
        ) {
            self.isVisible = isVisible
            self.onWindowChange = onWindowChange
            self.onFullScreenChange = onFullScreenChange
            self.onTitlebarHoverChange = onTitlebarHoverChange
            self.onFullScreenTitlebarVisibilityChange = onFullScreenTitlebarVisibilityChange
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window {
                NotificationCenter.default.removeObserver(self, name: nil, object: window)
                titlebarContainerView(for: window)?.alphaValue = 1
            }
            stopTrackingTitlebar(async: true)
            stopObservingFullScreenTitlebar()
            reportFullScreen(false)
            if newWindow == nil {
                DispatchQueue.main.async { [weak self] in
                    self?.onWindowChange(nil)
                }
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let windowNumber = window?.windowNumber
            DispatchQueue.main.async { [weak self] in
                self?.onWindowChange(windowNumber)
            }
            guard let window else { return }
            for name in [
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(fullScreenChanged), name: name, object: window
                )
            }
            reportFullScreen(window.styleMask.contains(.fullScreen))
            applyVisibility(animated: false)
            updateTitlebarTrackingArea(async: true)
            updateFullScreenTitlebarObserver()
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            reportTitlebarHover(true, async: false)
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            reportTitlebarHover(false, async: false)
        }

        func setVisible(_ visible: Bool, animated: Bool) {
            guard isVisible != visible else { return }
            isVisible = visible
            applyVisibility(animated: animated)
        }

        func recheckFullScreenTitlebar(token: Int) {
            guard token != lastRecheckToken else { return }
            lastRecheckToken = token
            evaluateFullScreenTitlebarVisibility()
        }

        @objc private func fullScreenChanged() {
            reportFullScreen(window?.styleMask.contains(.fullScreen) == true)
            applyVisibility(animated: false)
            updateTitlebarTrackingArea(async: false)
            updateFullScreenTitlebarObserver()
        }

        private func reportFullScreen(_ fullScreen: Bool) {
            guard fullScreen != lastReportedFullScreen else { return }
            lastReportedFullScreen = fullScreen
            DispatchQueue.main.async { [weak self] in
                self?.onFullScreenChange(fullScreen)
            }
        }

        private func stopTrackingTitlebar(async: Bool) {
            if let trackedTitlebarView, let titlebarTrackingArea {
                trackedTitlebarView.removeTrackingArea(titlebarTrackingArea)
            }
            trackedTitlebarView = nil
            titlebarTrackingArea = nil
            reportTitlebarHover(false, async: async)
        }

        private func updateTitlebarTrackingArea(async: Bool) {
            stopTrackingTitlebar(async: async)
            guard let window, !window.styleMask.contains(.fullScreen),
                let titlebar = titlebarContainerView(for: window)
            else { return }

            let isInside: Bool
            if NSApp.isActive,
                NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
                    == window.windowNumber
            {
                let location = titlebar.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                isInside = titlebar.bounds.contains(location)
            } else {
                isInside = false
            }

            var options: NSTrackingArea.Options = [
                .mouseEnteredAndExited,
                .activeInActiveApp,
                .inVisibleRect
            ]
            if isInside {
                options.insert(.assumeInside)
            }
            let trackingArea = NSTrackingArea(
                rect: .zero,
                options: options,
                owner: self,
                userInfo: nil
            )
            titlebar.addTrackingArea(trackingArea)
            trackedTitlebarView = titlebar
            titlebarTrackingArea = trackingArea
            reportTitlebarHover(isInside, async: async)
        }

        private func reportTitlebarHover(_ hovering: Bool, async: Bool) {
            guard hovering != lastReportedTitlebarHover else { return }
            lastReportedTitlebarHover = hovering
            if async {
                DispatchQueue.main.async { [weak self] in
                    self?.onTitlebarHoverChange(hovering)
                }
            } else {
                onTitlebarHoverChange(hovering)
            }
        }

        @objc private func fullScreenTitlebarChanged() {
            evaluateFullScreenTitlebarVisibility()
        }

        private func titlebarContainerView(for window: NSWindow) -> NSView? {
            window.standardWindowButton(.closeButton)?.superview?.superview
        }

        private func stopObservingFullScreenTitlebar() {
            titlebarObservations.removeAll()
            if let observedTitlebarWindow {
                NotificationCenter.default.removeObserver(
                    self, name: nil, object: observedTitlebarWindow
                )
                self.observedTitlebarWindow = nil
            }
            reportTitlebarVisible(false)
        }

        private func updateFullScreenTitlebarObserver() {
            stopObservingFullScreenTitlebar()
            guard let window, window.styleMask.contains(.fullScreen),
                let titlebarWindow = window.standardWindowButton(.closeButton)?.window,
                titlebarWindow !== window
            else { return }

            observedTitlebarWindow = titlebarWindow
            for name in [
                NSWindow.didMoveNotification,
                NSWindow.didResizeNotification,
                NSWindow.didChangeOcclusionStateNotification
            ] {
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(fullScreenTitlebarChanged),
                    name: name,
                    object: titlebarWindow
                )
            }
            titlebarObservations = [
                titlebarWindow.observe(\.isVisible, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.evaluateFullScreenTitlebarVisibility() }
                },
                titlebarWindow.observe(\.alphaValue, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.evaluateFullScreenTitlebarVisibility() }
                }
            ]
            evaluateFullScreenTitlebarVisibility()
        }

        private func evaluateFullScreenTitlebarVisibility() {
            guard let window, window.styleMask.contains(.fullScreen),
                let titlebarWindow = observedTitlebarWindow,
                let screen = window.screen ?? titlebarWindow.screen
            else {
                reportTitlebarVisible(false)
                return
            }

            let visible = titlebarWindow.isVisible
                && titlebarWindow.alphaValue > 0.01
                && titlebarWindow.frame.minY < screen.frame.maxY - 1
            reportTitlebarVisible(visible)
        }

        private func reportTitlebarVisible(_ visible: Bool) {
            guard visible != lastReportedTitlebarVisible else { return }
            lastReportedTitlebarVisible = visible
            DispatchQueue.main.async { [weak self] in
                self?.onFullScreenTitlebarVisibilityChange(visible)
            }
        }

        private func applyVisibility(animated: Bool) {
            guard let window, let titlebar = titlebarContainerView(for: window) else { return }
            let targetAlpha: CGFloat = (window.styleMask.contains(.fullScreen) || isVisible) ? 1 : 0
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    titlebar.animator().alphaValue = targetAlpha
                }
            } else {
                titlebar.alphaValue = targetAlpha
            }
        }
    }
}

extension View {
    func playbackControlBackground<G: Gesture>(dragGesture: G, hidden: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        // The content shape goes inside the glass so clicks on empty parts of the bar reach it too.
        return contentShape(shape)
            .playbackControlBackground(in: shape, interactive: true, hidden: hidden)
            .gesture(dragGesture)
    }
}

struct HorizontalResizePointer: ViewModifier {
    let edge: HorizontalEdge

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.pointerStyle(.frameResize(position: edge == .leading ? .leading : .trailing))
        } else {
            content.onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
        }
    }
}

/// Reports the height of the window's title bar area, including the tab bar while it is shown.
struct TitlebarHeightReader: NSViewRepresentable {
    @Binding var height: CGFloat

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = { height = $0 }
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = { height = $0 }
    }

    final class ReaderView: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = window?.observe(\.contentLayoutRect, options: [.initial, .new]) { [weak self] window, _ in
                // AppKit changes the window's layout, and so sends this, on the main thread.
                MainActor.assumeIsolated {
                    // The layout rect sits below the title bar and tab bar in the full-size content view.
                    let contentHeight = window.contentView?.bounds.height ?? window.frame.height
                    let height = max(0, contentHeight - window.contentLayoutRect.maxY)
                    DispatchQueue.main.async { self?.onChange?(height) }
                }
            }
        }
    }
}
