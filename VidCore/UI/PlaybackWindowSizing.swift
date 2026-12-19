import AppKit
import SwiftUI

struct PlaybackWindowSizing: NSViewRepresentable {
    let aspectRatio: Double?
    let naturalSize: CGSize?
    let sizeRequest: PlayerViewModel.WindowSizeRequest?
    let minimumSize: NSSize
    /// Width of a pinned sidebar beside the video. Sizes and the aspect lock apply to the video
    /// area alone. Opening and closing the sidebar also changes the window width.
    let trailingInset: CGFloat
    let sidebarTransition: PinnedSidebarTransition
    @Binding var windowMinimumSize: NSSize
    let onSidebarTransitionEnd: (Bool) -> Void
    let onFullScreenChange: (Bool) -> Void
    let onFillsBounds: (Bool) -> Void

    func makeNSView(context: Context) -> SizingView {
        SizingView(
            minimumSize: minimumSize,
            sidebarTransition: sidebarTransition,
            windowMinimumSize: $windowMinimumSize,
            onSidebarTransitionEnd: onSidebarTransitionEnd,
            onFullScreenChange: onFullScreenChange,
            onFillsBounds: onFillsBounds
        )
    }

    func updateNSView(_ view: SizingView, context: Context) {
        view.onSidebarTransitionEnd = onSidebarTransitionEnd
        view.onFullScreenChange = onFullScreenChange
        view.onFillsBounds = onFillsBounds
        view.naturalSize = naturalSize
        view.updateTrailingInset(trailingInset)
        view.updateAspectRatio(aspectRatio)
        view.apply(sizeRequest)
    }

    final class SizingView: NSView {
        private let minimumSize: NSSize
        private let sidebarTransition: PinnedSidebarTransition
        private let windowMinimumSize: Binding<NSSize>
        var onSidebarTransitionEnd: (Bool) -> Void
        var onFullScreenChange: (Bool) -> Void
        var onFillsBounds: (Bool) -> Void
        private enum HeldAxis { case width, height }
        private var aspectRatio: Double?
        private var heldAxis: HeldAxis?
        private var needsFit = true
        private var sidebarWidthChanged = false
        var naturalSize: CGSize?
        /// The new-window size still to apply on the first fit that can use it.
        private var initialSize: NewWindowSize? = Preferences.newWindowSize
        /// A size from the Video menu, applied on the next fit.
        private var requestedSize: NSSize?
        private var lastRequestID: UUID?
        private var isAspectLocked = Preferences.lockAspectRatio
        private var trailingInset: CGFloat = 0
        /// The first inset is the window's starting layout, not a change to make room for.
        private var hasInset = false
        /// Target frame of an in-flight pinned sidebar animation, so rapid toggles reverse cleanly.
        private var animatedTargetFrame: NSRect?
        private var resizeLink: CADisplayLink?
        private var startFrame = NSRect.zero
        private var elapsed: CFTimeInterval = 0
        private var previousTick: CFTimeInterval?

        init(
            minimumSize: NSSize,
            sidebarTransition: PinnedSidebarTransition,
            windowMinimumSize: Binding<NSSize>,
            onSidebarTransitionEnd: @escaping (Bool) -> Void,
            onFullScreenChange: @escaping (Bool) -> Void,
            onFillsBounds: @escaping (Bool) -> Void
        ) {
            self.minimumSize = minimumSize
            self.sidebarTransition = sidebarTransition
            self.windowMinimumSize = windowMinimumSize
            self.onSidebarTransitionEnd = onSidebarTransitionEnd
            self.onFullScreenChange = onFullScreenChange
            self.onFillsBounds = onFillsBounds
            super.init(frame: .zero)
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenEntered(_:)),
                name: NSWindow.didEnterFullScreenNotification, object: nil
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenEnded(_:)),
                name: NSWindow.didExitFullScreenNotification, object: nil
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(defaultsChanged(_:)),
                name: UserDefaults.didChangeNotification, object: nil
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(liveResizeEnded(_:)),
                name: NSWindow.didEndLiveResizeNotification, object: nil
            )
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stopSidebarAnimation() }
            (window?.delegate as? PlayerWindowController)?.trailingInset = trailingInset
            let isFullScreen = window?.styleMask.contains(.fullScreen) ?? false
            DispatchQueue.main.async { [weak self] in
                self?.onFullScreenChange(isFullScreen)
            }
            needsFit = true
            scheduleFit()
        }

        func updateAspectRatio(_ ratio: Double?) {
            let validRatio = ratio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            guard aspectRatio != validRatio else { return }
            if let old = aspectRatio, let new = validRatio {
                if heldAxis == nil {
                    heldAxis = new > old ? .width : .height
                }
            } else {
                heldAxis = nil
            }
            aspectRatio = validRatio
            needsFit = true
            scheduleFit()
        }

        func updateTrailingInset(_ inset: CGFloat) {
            (window?.delegate as? PlayerWindowController)?.trailingInset = inset
            guard hasInset else {
                hasInset = true
                trailingInset = inset
                return
            }
            guard inset != trailingInset else { return }
            let oldInset = trailingInset
            let delta = inset - oldInset
            let showsOrHides = oldInset == 0 || inset == 0
            trailingInset = inset
            guard let window, !window.styleMask.contains(.fullScreen),
                  let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame
            else {
                stopSidebarAnimation()
                needsFit = true
                scheduleFit()
                return
            }
            // Only opening or closing adds or removes space outside the video.
            // A divider drag redistributes the existing window width.
            sidebarWidthChanged = !showsOrHides
            guard showsOrHides else {
                stopSidebarAnimation()
                needsFit = true
                scheduleFit()
                return
            }

            let baseFrame = animatedTargetFrame ?? window.frame
            var frame = baseFrame
            frame.size.width = min(frame.width + delta, visibleFrame.width)
            if frame.maxX > visibleFrame.maxX {
                frame.origin.x = max(visibleFrame.minX, visibleFrame.maxX - frame.width)
            }
            let currentContentWidth = window.contentRect(forFrameRect: baseFrame).width
            let videoWidth = max(0, currentContentWidth - oldInset)
            let targetContentWidth = window.contentRect(forFrameRect: frame).width
            let targetVideoWidth = max(0, targetContentWidth - inset)
            sidebarTransition.fixedVideoWidth = inset > 0
                ? min(videoWidth, targetVideoWidth)
                : videoWidth
            // Clear aspect locks during the width-only animation; fitWindow re-applies them after.
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            (window.delegate as? PlayerWindowController)?.videoAspectLock = nil
            if inset == 0 {
                // Let the window shrink past the pinned minimum before animating closed.
                window.contentMinSize = minimumSize
            }
            startFrame = window.frame
            animatedTargetFrame = frame
            elapsed = 0
            previousTick = nil
            needsFit = true
            if resizeLink == nil {
                let link = displayLink(target: self, selector: #selector(stepSidebarAnimation(_:)))
                resizeLink = link
                link.add(to: .main, forMode: .common)
            }
        }

        private func stopSidebarAnimation() {
            resizeLink?.invalidate()
            resizeLink = nil
            animatedTargetFrame = nil
            sidebarTransition.fixedVideoWidth = nil
        }

        @objc private func stepSidebarAnimation(_ link: CADisplayLink) {
            guard link === resizeLink, let window, let target = animatedTargetFrame else { return }
            guard !window.styleMask.contains(.fullScreen) else {
                stopSidebarAnimation()
                onSidebarTransitionEnd(trailingInset > 0)
                return
            }
            // Start on the first display tick. Limit catch-up after expensive AppKit layout
            // so a single delayed update cannot skip most of the reveal or dismissal.
            let now = CACurrentMediaTime()
            if let previousTick { elapsed += min(now - previousTick, 1.0 / 45) }
            previousTick = now
            let t = min(elapsed / 0.3, 1)
            let progress = t * t * (3 - 2 * t)
            var frame = target
            if t < 1 {
                frame.origin.x = startFrame.minX + ((target.minX - startFrame.minX) * progress).rounded()
                frame.size.width = startFrame.width + ((target.width - startFrame.width) * progress).rounded()
            }
            if frame != window.frame { window.setFrame(frame, display: false) }
            guard t == 1 else { return }
            stopSidebarAnimation()
            onSidebarTransitionEnd(trailingInset > 0)
            needsFit = true
            fitWindow()
        }

        func apply(_ request: PlayerViewModel.WindowSizeRequest?) {
            guard let request, request.id != lastRequestID else { return }
            lastRequestID = request.id
            guard let naturalSize else { return }
            requestedSize = request.scale.isFinite
                ? NSSize(width: naturalSize.width * request.scale, height: naturalSize.height * request.scale)
                : NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            needsFit = true
            scheduleFit()
        }

        private func takeTargetSize() -> NSSize? {
            if let requestedSize {
                self.requestedSize = nil
                initialSize = nil
                return requestedSize
            }
            switch initialSize {
            case .last:
                initialSize = nil
                return Preferences.rememberedWindowSize
            case .video:
                // Wait for the video's size; it arrives with the first loaded frame.
                guard let naturalSize else { return nil }
                initialSize = nil
                return naturalSize
            case .standard?, nil:
                initialSize = nil
                return nil
            }
        }

        @objc private func fullScreenEntered(_ notification: Notification) {
            guard notification.object as? NSWindow === window else { return }
            onFullScreenChange(true)
        }

        @objc private func fullScreenEnded(_ notification: Notification) {
            guard notification.object as? NSWindow === window else { return }
            onFullScreenChange(false)
            scheduleFit()
        }

        @objc private func defaultsChanged(_ notification: Notification) {
            let locked = Preferences.lockAspectRatio
            guard locked != isAspectLocked else { return }
            isAspectLocked = locked
            needsFit = true
            scheduleFit()
        }

        @objc private func liveResizeEnded(_ notification: Notification) {
            guard let window, notification.object as? NSWindow === window,
                !window.styleMask.contains(.fullScreen)
            else { return }
            // Recorded without the pinned sidebar: remembered sizes are the video's.
            var size = window.contentRect(forFrameRect: window.frame).size
            size.width -= trailingInset
            Preferences.recordWindowSize(size)
        }

        private func scheduleFit() {
            DispatchQueue.main.async { [weak self] in self?.fitWindow() }
        }

        private func fitWindow() {
            guard needsFit, animatedTargetFrame == nil, let window, !window.styleMask.contains(.fullScreen),
                let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame
            else { return }
            needsFit = false
            let resizingSidebar = sidebarWidthChanged
            sidebarWidthChanged = false

            // Setting resize increments also clears any aspect ratio lock.
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            let controller = window.delegate as? PlayerWindowController
            controller?.videoAspectLock = nil
            guard let aspectRatio, isAspectLocked else {
                windowMinimumSize.wrappedValue = minimumSize
                window.contentMinSize = minimumSize
                // Before the video loads there is nothing to size to; keep the initial size pending.
                if aspectRatio != nil || initialSize == .last || requestedSize != nil,
                    let target = takeTargetSize()
                {
                    resize(window, toContentSize: NSSize(width: target.width + trailingInset, height: target.height),
                           in: visibleFrame)
                }
                return
            }

            let oldFrame = window.frame
            let windowContentSize = window.contentRect(forFrameRect: oldFrame).size
            let targetSize = takeTargetSize()
            if targetSize != nil { heldAxis = nil }
            // Everything below is the video area; the pinned sidebar is added back for the window.
            let inset = trailingInset
            let currentSize = targetSize ?? NSSize(width: windowContentSize.width - inset, height: windowContentSize.height)
            var availableSize = window.contentRect(forFrameRect: visibleFrame).size
            availableSize.width -= inset
            let minimumWidth = max(minimumSize.width - inset, minimumSize.height * aspectRatio)
            let maximumWidth = min(availableSize.width, availableSize.height * aspectRatio)
            // Some extreme aspect ratios cannot fit on screen at the minimum window size.
            guard minimumWidth <= maximumWidth else {
                windowMinimumSize.wrappedValue = minimumSize
                return
            }

            let axis: HeldAxis? = resizingSidebar && targetSize == nil ? .width : heldAxis
            let fittedWidth: CGFloat = switch axis {
            case .width: currentSize.width
            case .height: currentSize.height * aspectRatio
            case nil: min(currentSize.width, currentSize.height * aspectRatio)
            }
            let width = min(max(fittedWidth, minimumWidth), maximumWidth)
            let size = NSSize(width: width + inset, height: width / aspectRatio)
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            frame.origin.x = min(
                max(resizingSidebar ? oldFrame.maxX - frame.width : oldFrame.midX - frame.width / 2, visibleFrame.minX),
                visibleFrame.maxX - frame.width
            )
            frame.origin.y = min(
                max(oldFrame.midY - frame.height / 2, visibleFrame.minY),
                visibleFrame.maxY - frame.height
            )

            let fittedMinimum = NSSize(width: minimumWidth + inset, height: minimumWidth / aspectRatio)
            // SwiftUI measures the minimum below the toolbar, while video fills the content rect.
            windowMinimumSize.wrappedValue = NSSize(
                width: fittedMinimum.width,
                height: fittedMinimum.height - (windowContentSize.height - window.contentLayoutRect.height)
            )
            window.contentMinSize = fittedMinimum
            if inset > 0 {
                // AppKit's ratio lock covers the whole window; the controller locks the video area.
                controller?.videoAspectLock = (aspectRatio, inset)
            } else {
                window.contentAspectRatio = NSSize(width: aspectRatio, height: 1)
            }
            let animate = !resizingSidebar && heldAxis != nil
            let isExpanding = animate && (frame.width > oldFrame.width + 0.5 || frame.height > oldFrame.height + 0.5)
            if isExpanding { onFillsBounds(true) }
            window.setFrame(frame, display: true, animate: animate)
            onFillsBounds(false)
        }

        private func resize(_ window: NSWindow, toContentSize size: NSSize, in visibleFrame: NSRect) {
            let available = window.contentRect(forFrameRect: visibleFrame).size
            let clamped = NSSize(
                width: min(max(size.width, minimumSize.width), available.width),
                height: min(max(size.height, minimumSize.height), available.height)
            )
            let oldFrame = window.frame
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: clamped))
            frame.origin.x = min(max(oldFrame.midX - frame.width / 2, visibleFrame.minX), visibleFrame.maxX - frame.width)
            frame.origin.y = min(max(oldFrame.midY - frame.height / 2, visibleFrame.minY), visibleFrame.maxY - frame.height)
            window.setFrame(frame, display: true)
        }
    }
}
