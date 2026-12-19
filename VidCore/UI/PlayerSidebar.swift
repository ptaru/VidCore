import AppKit
import SwiftUI
import VidCoreEngine

enum PlayerSidebarPanel: Equatable {
    case playlist
    case tracks
}

enum TrackSidebarTab: String, CaseIterable, Hashable {
    case video = "Video"
    case audio = "Audio"
    case subtitles = "Subtitles"
}

enum PlayerSidebarMetrics {
    static let defaultWidth = 400.0
    static let widthRange = 260.0...480.0
    static let snapThreshold = 10.0
}

/// Shared trailing sidebar shell used by both `PlaylistSidebar` and `TrackSidebar`.
struct PlayerSidebarContainer<Header: View, Content: View>: View {
    let isFloating: Bool
    @Binding var width: Double
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content

    @State private var resizeStart: Double?
    @State private var isSnappedWidth = false

    static var widthRange: ClosedRange<Double> { PlayerSidebarMetrics.widthRange }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            content
        }
        .frame(maxHeight: .infinity)
        .background {
            if isFloating {
                Color.clear.playbackControlBackground(in: RoundedRectangle(cornerRadius: 14))
            } else {
                // Beside the video, the window's own sidebar vibrancy: the desktop shows through.
                BehindWindowVibrancy()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: isFloating ? 14 : 0))
        .overlay(alignment: .leading) { resizeHandle }
        .environment(\.colorScheme, .dark)
    }

    private var resizeHandle: some View {
        Color.clear
            .frame(width: 6)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if resizeStart == nil {
                        resizeStart = width
                        isSnappedWidth = abs(width - PlayerSidebarMetrics.defaultWidth) <= PlayerSidebarMetrics.snapThreshold
                    }
                    let start = resizeStart!
                    let rawWidth = min(
                        max(start - value.translation.width, PlayerSidebarMetrics.widthRange.lowerBound),
                        PlayerSidebarMetrics.widthRange.upperBound
                    )
                    let nowSnapped = abs(rawWidth - PlayerSidebarMetrics.defaultWidth) <= PlayerSidebarMetrics.snapThreshold
                    if nowSnapped && !isSnappedWidth {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                    isSnappedWidth = nowSnapped
                    width = nowSnapped ? PlayerSidebarMetrics.defaultWidth : rawWidth
                }
                .onEnded { _ in resizeStart = nil })
            .onTapGesture(count: 2) {
                width = PlayerSidebarMetrics.defaultWidth
            }
    }
}

struct SidebarHeaderButton: View {
    let help: String
    let symbol: String
    let isOn: Bool
    let action: () -> Void

    init(_ help: String, symbol: String, isOn: Bool, action: @escaping () -> Void) {
        self.help = help
        self.symbol = symbol
        self.isOn = isOn
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 24, height: 22)
                .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

struct SidebarPinButton: View {
    @AppStorage(Preferences.Key.playlistSidebarPinned) private var isPinned = false

    var body: some View {
        SidebarHeaderButton(
            isPinned ? "Float Over Video" : "Pin Beside Video",
            symbol: isPinned ? "pin.fill" : "pin",
            isOn: isPinned
        ) {
            withAnimation(.snappy) { isPinned.toggle() }
        }
    }
}

struct SidebarCloseButton: View {
    let action: () -> Void

    var body: some View {
        SidebarHeaderButton("Close", symbol: "xmark", isOn: false, action: action)
    }
}

/// A sidebar backdrop that blends with what is behind the window, as Finder's sidebar does.
struct BehindWindowVibrancy: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Hosts a floating sidebar inside a dedicated `NSHostingView` and animates show/hide purely on
/// `CALayer` so Auto Layout and AppKit controls (`NSStepper`, `NSSlider`) are never mutated during
/// the spring animation (avoiding per-frame constraint passes and fractional-size layout loops).
struct FloatingSidebarHost<Content: View>: NSViewRepresentable {
    let isVisible: Bool
    var useOpacityOnly = false
    var onHideComplete: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    final class ContainerView: NSView {
        let host: NSHostingView<Content>
        var isVisible = false
        var useOpacityOnly = false
        var onHideComplete: (() -> Void)?
        private var transitionGeneration = 0
        private var pendingAppearAnimation = false
        private var lastAppliedVisibility: Bool?

        init(rootView: Content) {
            host = NSHostingView(rootView: rootView)
            super.init(frame: .zero)
            wantsLayer = true
            clipsToBounds = false
            host.wantsLayer = true
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: leadingAnchor),
                host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.topAnchor.constraint(equalTo: topAnchor),
                host.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard isVisible else { return nil }
            return super.hitTest(point)
        }

        override func layout() {
            super.layout()
            if pendingAppearAnimation, bounds.width > 0 {
                pendingAppearAnimation = false
                prepareAppearance()
            }
        }

        private func prepareAppearance() {
            let generation = transitionGeneration
            // Let the hosting view commit its first layout before starting the layer spring.
            DispatchQueue.main.async { [weak self] in
                guard let self, isVisible, transitionGeneration == generation else { return }
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                runAnimation(show: true)
            }
        }

        func setVisible(_ visible: Bool, useOpacityOnly: Bool) {
            self.useOpacityOnly = useOpacityOnly
            self.isVisible = visible
            guard lastAppliedVisibility != visible else { return }
            let isInitial = lastAppliedVisibility == nil
            lastAppliedVisibility = visible

            if isInitial {
                if visible {
                    host.isHidden = false
                    host.layer?.opacity = 0
                    if bounds.width > 0 {
                        prepareAppearance()
                    } else {
                        pendingAppearAnimation = true
                    }
                } else {
                    host.isHidden = true
                    host.layer?.opacity = 0
                    host.layer?.transform = CATransform3DIdentity
                }
                return
            }

            pendingAppearAnimation = false
            runAnimation(show: visible)
        }

        private func runAnimation(show: Bool) {
            guard let layer = host.layer else {
                host.isHidden = !show
                return
            }

            transitionGeneration += 1
            let generation = transitionGeneration
            let reduceMotion = useOpacityOnly || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

            let currentOpacity = (layer.presentation() ?? layer).opacity
            let currentTransform = (layer.presentation() ?? layer).transform
            let targetOpacity: Float = show ? 1 : 0
            let targetTransform = show || reduceMotion
                ? CATransform3DIdentity
                : Self.scaledTrailingTransform(size: host.bounds.size, scale: 0.95)
            let startTransform = show && currentOpacity <= 0.01 && !reduceMotion
                ? Self.scaledTrailingTransform(size: host.bounds.size, scale: 0.95)
                : currentTransform

            host.isHidden = false

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.transitionGeneration == generation else { return }
                    if !show {
                        self.host.isHidden = true
                        self.host.layer?.transform = CATransform3DIdentity
                        self.onHideComplete?()
                    }
                }
            }

            layer.removeAnimation(forKey: "sidebarOpacity")
            layer.removeAnimation(forKey: "sidebarTransform")

            if reduceMotion {
                let opacityAnim = CABasicAnimation(keyPath: "opacity")
                opacityAnim.fromValue = currentOpacity
                opacityAnim.toValue = targetOpacity
                opacityAnim.duration = 0.15
                opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.opacity = targetOpacity
                layer.transform = CATransform3DIdentity
                layer.add(opacityAnim, forKey: "sidebarOpacity")
            } else if show {
                // Matches SwiftUI .spring(response: 0.24, dampingFraction: 0.86).
                let opacityAnim = CASpringAnimation(keyPath: "opacity")
                opacityAnim.fromValue = currentOpacity
                opacityAnim.toValue = targetOpacity
                opacityAnim.mass = 1
                opacityAnim.stiffness = 685.4
                opacityAnim.damping = 45.03
                opacityAnim.duration = opacityAnim.settlingDuration

                let transformAnim = CASpringAnimation(keyPath: "transform")
                transformAnim.fromValue = NSValue(caTransform3D: startTransform)
                transformAnim.toValue = NSValue(caTransform3D: targetTransform)
                transformAnim.mass = 1
                transformAnim.stiffness = 685.4
                transformAnim.damping = 45.03
                transformAnim.duration = transformAnim.settlingDuration

                layer.opacity = targetOpacity
                layer.transform = targetTransform
                layer.add(opacityAnim, forKey: "sidebarOpacity")
                layer.add(transformAnim, forKey: "sidebarTransform")
            } else {
                let opacityAnim = CABasicAnimation(keyPath: "opacity")
                opacityAnim.fromValue = currentOpacity
                opacityAnim.toValue = targetOpacity
                opacityAnim.duration = 0.18
                opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

                let transformAnim = CABasicAnimation(keyPath: "transform")
                transformAnim.fromValue = NSValue(caTransform3D: startTransform)
                transformAnim.toValue = NSValue(caTransform3D: targetTransform)
                transformAnim.duration = 0.18
                transformAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

                layer.opacity = targetOpacity
                layer.transform = targetTransform
                layer.add(opacityAnim, forKey: "sidebarOpacity")
                layer.add(transformAnim, forKey: "sidebarTransform")
            }

            CATransaction.commit()
        }

        private static func scaledTrailingTransform(size: CGSize, scale: CGFloat) -> CATransform3D {
            let tx = (1 - scale) * size.width
            let ty = (1 - scale) * size.height * 0.5
            var transform = CATransform3DMakeTranslation(tx, ty, 0)
            transform = CATransform3DScale(transform, scale, scale, 1)
            return transform
        }
    }

    func makeNSView(context: Context) -> ContainerView {
        let view = ContainerView(rootView: content())
        view.onHideComplete = onHideComplete
        view.setVisible(isVisible, useOpacityOnly: useOpacityOnly)
        return view
    }

    func updateNSView(_ view: ContainerView, context: Context) {
        view.onHideComplete = onHideComplete
        view.setVisible(isVisible, useOpacityOnly: useOpacityOnly)
    }
}

/// Shared mutable layout state for pinned-sidebar window animations. Updated from
/// `PlaybackWindowSizing.updateNSView` so `PinnedSidebarLayout` reads the exact video width
/// on the first frame without triggering a state-mutation warning during view updates.
@MainActor
final class PinnedSidebarTransition {
    /// Video width held while the window animates the pinned sidebar open or closed; nil otherwise.
    var fixedVideoWidth: CGFloat?
}

/// Keeps the video and pinned sidebar glued together while animating open or closed:
/// in windowed mode the video holds `fixedVideoWidth` as the window edge sweeps over the sidebar;
/// when `fixedVideoWidth` is nil, `reveal` (`0...1`) positions the sidebar off-screen or revealed.
struct PinnedSidebarLayout: Layout {
    let transition: PinnedSidebarTransition
    let preparing: Bool
    let sidebarWidth: CGFloat
    var reveal: CGFloat

    var animatableData: CGFloat {
        get { reveal }
        set { reveal = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let video = subviews.first else { return }
        guard subviews.count > 1, let sidebar = subviews.dropFirst().first else {
            video.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
            return
        }
        // SwiftUI always lays out views on the main actor.
        let fixedVideoWidth = MainActor.assumeIsolated { transition.fixedVideoWidth }
        let videoWidth: CGFloat
        if let fixedVideoWidth {
            videoWidth = min(max(fixedVideoWidth, 0), bounds.width)
        } else {
            videoWidth = max(0, bounds.width - sidebarWidth * reveal)
        }
        video.place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: videoWidth, height: bounds.height)
        )
        sidebar.place(
            at: CGPoint(x: preparing ? bounds.maxX - sidebarWidth : bounds.minX + videoWidth, y: bounds.minY),
            proposal: ProposedViewSize(width: sidebarWidth, height: bounds.height)
        )
    }
}
