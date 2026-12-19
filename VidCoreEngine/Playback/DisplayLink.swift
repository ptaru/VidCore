import Foundation
import QuartzCore

#if os(macOS)
    import AppKit
#endif

/// On macOS 14+, `CADisplayLink` comes from an AppKit view/window/screen to sync with its display.
@MainActor
public protocol DisplayLinkSource: AnyObject {
    #if os(macOS)
        func displayLink(target: Any, selector: Selector) -> CADisplayLink
    #endif
}

#if os(macOS)
    extension NSScreen: DisplayLinkSource {}
    extension NSWindow: DisplayLinkSource {}
    extension NSView: DisplayLinkSource {}
#endif

@MainActor
public final class DisplayLink {
    /// Weak-referencing target so `CADisplayLink` does not retain `DisplayLink`.
    @MainActor
    private final class TargetProxy: NSObject {
        weak var owner: DisplayLink?

        init(owner: DisplayLink) {
            self.owner = owner
        }

        @objc func handleUpdate() {
            owner?.handleUpdate()
        }
    }

    private var displayLink: CADisplayLink?
    private let onUpdate: () -> Void
    private weak var source: DisplayLinkSource?
    private var isRunning = false
    private var preferredFrameRate: Double?

    public init(onUpdate: @escaping () -> Void) {
        self.onUpdate = onUpdate
    }

    /// While running, restarts with the new source to sync with the correct display.
    public func setSource(_ source: DisplayLinkSource?) {
        self.source = source
        if isRunning {
            stop()
            start()
        }
    }

    /// Pass nil to let the system choose.
    public func setPreferredFrameRate(_ fps: Double?) {
        preferredFrameRate = fps
        applyPreferredFrameRate()
    }

    public func start() {
        guard displayLink == nil else { return }
        isRunning = true

        let proxy = TargetProxy(owner: self)
        let selector = #selector(TargetProxy.handleUpdate)

        #if os(macOS)
            if let sourceDisplayLink = source?.displayLink(
                target: proxy, selector: selector)
            {
                self.displayLink = sourceDisplayLink
            } else {
                self.displayLink = NSScreen.main?.displayLink(
                    target: proxy, selector: selector)
            }
        #else
            self.displayLink = CADisplayLink(target: proxy, selector: selector)
        #endif

        applyPreferredFrameRate()
        displayLink?.add(to: .main, forMode: .common)
    }

    public func stop() {
        isRunning = false
        displayLink?.invalidate()
        displayLink = nil
    }

    private func handleUpdate() {
        onUpdate()
    }

    private func applyPreferredFrameRate() {
        guard let displayLink = displayLink else { return }
        if #available(macOS 14.0, *) {
            // Keep UI display-link frame rate unconstrained so ProMotion displays
            // do not fight the video presenter's own display link cadence.
            displayLink.preferredFrameRateRange = .default
        }
    }

    deinit {
        // Ensure the CADisplayLink is invalidated to break the retain cycle.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                stop()
            }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    stop()
                }
            }
        }
    }
}
