import SwiftUI
import VidCoreEngine

struct TrackSelectorView<AirPlay: View, PictureInPicture: View>: View {
    private enum PresentedMenu: Equatable {
        case video
        case audio
        case subtitles
        case disc
    }

    @Bindable var viewModel: PlayerViewModel
    @Binding var isMenuPresented: Bool
    @Binding var isSubtitleAppearanceOpen: Bool
    /// The width the buttons may use; those that don't fit move into More. Nil shows them all.
    var availableWidth: CGFloat?
    @ViewBuilder var airPlay: () -> AirPlay
    @ViewBuilder var pictureInPicture: () -> PictureInPicture
    @State private var presentedMenu: PresentedMenu?
    @State private var isMorePresented = false

    private var items: [PlaybackTool] { viewModel.playbackTools }

    /// Buttons that move into More so the rest plus More fit the available width.
    private var folded: Set<PlaybackTool> {
        let items = items
        guard let availableWidth, CGFloat(items.count) * PlayerControlsMetrics.toolItemWidth > availableWidth else { return [] }
        let fitting = max(0, Int(availableWidth / PlayerControlsMetrics.toolItemWidth) - 1)  // Leave room for More.
        let foldCount = items.count - fitting
        return Set(PlaybackTool.foldOrder.filter(items.contains).prefix(foldCount))
    }

    private func menuBinding(_ menu: PresentedMenu) -> Binding<Bool> {
        Binding(
            get: { presentedMenu == menu },
            set: { isPresented in
                if isPresented {
                    presentedMenu = menu
                } else if presentedMenu == menu {
                    presentedMenu = nil
                }
            }
        )
    }

    var body: some View {
        let items = items
        let folded = folded
        HStack(spacing: PlayerControlsMetrics.toolSpacing) {
            ForEach(items.filter { !folded.contains($0) }, id: \.self) { item in
                view(for: item)
            }
            if !folded.isEmpty {
                moreButton(items.filter(folded.contains))
            }
        }
        .onChange(of: presentedMenu) { _, newValue in
            isMenuPresented = newValue != nil || isMorePresented
            if newValue != .subtitles {
                isSubtitleAppearanceOpen = false
            }
        }
        .onChange(of: isMorePresented) { _, open in
            isMenuPresented = open || presentedMenu != nil
        }
        .onChange(of: isMenuPresented) { _, newValue in
            if !newValue {
                presentedMenu = nil
                isMorePresented = false
            }
        }
        .onChange(of: folded) { _, newValue in
            if newValue.isEmpty { isMorePresented = false }
        }
    }

    private func moreButton(_ items: [PlaybackTool]) -> some View {
        Button { isMorePresented.toggle() } label: {
            PlaybackToolGlyph(symbol: "ellipsis")
        }
        .buttonStyle(.playerControl)
        .help("More")
        .accessibilityLabel("More")
        .opacity(isSubtitleAppearanceOpen ? 0 : 1)
        .allowsHitTesting(!isSubtitleAppearanceOpen)
        // Folded buttons keep their own popovers, which open from here.
        .popover(isPresented: $isMorePresented, arrowEdge: .top) {
            HStack(spacing: PlayerControlsMetrics.toolSpacing) {
                ForEach(items, id: \.self) { item in
                    view(for: item)
                }
            }
            .padding(6)
        }
    }

    @ViewBuilder private func view(for item: PlaybackTool) -> some View {
        let chromeOpacity = isSubtitleAppearanceOpen ? 0.0 : 1.0
        switch item {
        case .video:
            Button(action: {
                presentedMenu = presentedMenu == .video ? nil : .video
            }) {
                PlaybackToolGlyph(symbol: item.symbol())
            }
            .buttonStyle(.playerControl)
            .disabled(viewModel.isSwitchingVideoTrack)
            .help(item.accessibilityLabel)
            .accessibilityLabel(item.accessibilityLabel)
            .opacity(chromeOpacity)
            .allowsHitTesting(!isSubtitleAppearanceOpen)
            .popover(isPresented: menuBinding(.video), arrowEdge: .top) {
                VideoPopover(viewModel: viewModel, isPresented: menuBinding(.video))
            }
        case .audio:
            Button(action: {
                presentedMenu = presentedMenu == .audio ? nil : .audio
            }) {
                PlaybackToolGlyph(symbol: item.symbol())
            }
            .buttonStyle(.playerControl)
            .help(item.accessibilityLabel)
            .accessibilityLabel(item.accessibilityLabel)
            .opacity(chromeOpacity)
            .allowsHitTesting(!isSubtitleAppearanceOpen)
            .popover(isPresented: menuBinding(.audio), arrowEdge: .top) {
                AudioTrackMenu(viewModel: viewModel, isPresented: menuBinding(.audio))
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 400)
            }
        case .subtitles:
            Button(action: {
                presentedMenu = presentedMenu == .subtitles ? nil : .subtitles
            }) {
                PlaybackToolGlyph(symbol: item.symbol(hasSelectedSubtitle: viewModel.hasSelectedSubtitle))
            }
            .buttonStyle(.playerControl)
            .shadow(color: .black.opacity(isSubtitleAppearanceOpen ? 0.6 : 0), radius: 2, y: 1)
            .help(item.accessibilityLabel)
            .accessibilityLabel(item.accessibilityLabel)
            .popover(isPresented: menuBinding(.subtitles), arrowEdge: .top) {
                SubtitleTrackMenu(
                    viewModel: viewModel,
                    isPresented: menuBinding(.subtitles),
                    isAppearanceOpen: $isSubtitleAppearanceOpen
                )
                .frame(minWidth: 280, idealWidth: 320, maxWidth: 400)
            }
        case .disc:
            Button(action: {
                presentedMenu = presentedMenu == .disc ? nil : .disc
            }) {
                PlaybackToolGlyph(symbol: item.symbol())
            }
            .buttonStyle(.playerControl)
            .help(item.accessibilityLabel)
            .accessibilityLabel(item.accessibilityLabel)
            .opacity(chromeOpacity)
            .allowsHitTesting(!isSubtitleAppearanceOpen)
            .popover(isPresented: menuBinding(.disc), arrowEdge: .top) {
                DiscMenuPopover(viewModel: viewModel, isPresented: menuBinding(.disc))
                    .frame(minWidth: 260, idealWidth: 300, maxWidth: 360)
            }
        case .airPlay:
            airPlay()
                .opacity(chromeOpacity)
                .allowsHitTesting(!isSubtitleAppearanceOpen)
        case .pictureInPicture:
            pictureInPicture()
                .opacity(chromeOpacity)
                .allowsHitTesting(!isSubtitleAppearanceOpen)
        }
    }
}

struct VideoPopover: View {
    let viewModel: PlayerViewModel
    @Binding var isPresented: Bool
    @State private var panel = Panel.tracks

    private enum Panel: Hashable {
        case tracks
        case page(VideoAdjustmentsView.Page)
    }

    var body: some View {
        let hasMultipleTracks = viewModel.videoTracks.count > 1
        // Without other tracks to pick, the Tracks tab is hidden and Adjustments shows first.
        let shown = panel == .tracks && !hasMultipleTracks ? .page(.adjustments) : panel
        VStack(spacing: 0) {
            let picker = Picker("Video Panel", selection: Binding(get: { shown }, set: { panel = $0 })) {
                if hasMultipleTracks {
                    Text("Tracks").tag(Panel.tracks)
                }
                ForEach(VideoAdjustmentsView.Page.allCases, id: \.self) { page in
                    Text(page.rawValue).tag(Panel.page(page))
                }
            }
            Group {
                if #available(macOS 27, *) {
                    picker.pickerStyle(.tabs)
                } else {
                    picker.pickerStyle(.segmented)
                }
            }
            .labelsHidden()
            .padding(12)
            Divider()

            let preload: [Panel] = (hasMultipleTracks ? [Panel.tracks] : [])
                + VideoAdjustmentsView.Page.allCases.map(Panel.page)
            PanelHost(shown: shown, preload: preload) { key in
                switch key {
                case .tracks:
                    AnyView(VideoTrackMenu(viewModel: viewModel, isPresented: $isPresented))
                case .page(let page):
                    AnyView(VideoAdjustmentsView(player: viewModel.player, viewModel: viewModel, page: page))
                }
            }
            .frame(height: 420)
        }
        .frame(width: 410)
    }
}

/// Hosts each popover tab in its own `NSHostingView` and switches by hiding the others.
/// Only the visible tab is built synchronously; the rest pre-warm after open so tab switches
/// don't stall the Liquid Glass animation. Tab content must observe state via `@Observable`
/// or `@Binding`, as `rootView` is built once per key.
struct PanelHost<Key: Hashable>: NSViewRepresentable {
    let shown: Key
    let preload: [Key]
    let content: (Key) -> AnyView

    final class Coordinator {
        var hosts: [Key: NSHostingView<AnyView>] = [:]
        var lastShown: Key?
        var transitionGeneration = 0
        var preloadTask: Task<Void, Never>?

        deinit {
            preloadTask?.cancel()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.clipsToBounds = true
        ensureHost(for: shown, in: container, coordinator: context.coordinator, hidden: false)
        context.coordinator.lastShown = shown

        let remaining = preload.filter { $0 != shown }
        if !remaining.isEmpty {
            let coordinator = context.coordinator
            let build = content
            coordinator.preloadTask = Task { @MainActor [weak container] in
                // Let the popover finish presenting before building hidden tabs.
                try? await Task.sleep(for: .milliseconds(150))
                for key in remaining {
                    guard !Task.isCancelled, let container else { return }
                    if coordinator.hosts[key] == nil {
                        let host = Self.makeHost(rootView: build(key), in: container, hidden: true)
                        coordinator.hosts[key] = host
                        host.layoutSubtreeIfNeeded()
                    }
                    await Task.yield()
                }
            }
        }
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        let incoming = ensureHost(for: shown, in: nsView, coordinator: coordinator, hidden: false)
        let previous = coordinator.lastShown
        coordinator.lastShown = shown

        guard let previous, previous != shown, let outgoing = coordinator.hosts[previous] else {
            for (key, host) in coordinator.hosts {
                let shouldHide = key != shown
                if host.isHidden != shouldHide {
                    host.isHidden = shouldHide
                }
            }
            return
        }

        coordinator.transitionGeneration += 1
        let generation = coordinator.transitionGeneration
        let width = nsView.bounds.width
        let oldIndex = preload.firstIndex(of: previous)
        let newIndex = preload.firstIndex(of: shown)

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || width <= 0
            || oldIndex == nil
            || newIndex == nil
            || oldIndex == newIndex
        {
            for (key, host) in coordinator.hosts {
                host.layer?.removeAnimation(forKey: "panelSlide")
                host.layer?.transform = CATransform3DIdentity
                host.isHidden = key != shown
            }
            return
        }

        let direction: CGFloat = newIndex! > oldIndex! ? 1 : -1

        for (key, host) in coordinator.hosts where key != shown && key != previous {
            host.layer?.removeAnimation(forKey: "panelSlide")
            host.layer?.transform = CATransform3DIdentity
            host.isHidden = true
        }

        incoming.isHidden = false
        outgoing.isHidden = false
        incoming.layoutSubtreeIfNeeded()

        let duration: CFTimeInterval = 0.22
        let timing = CAMediaTimingFunction(name: .easeOut)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated {
                guard coordinator.transitionGeneration == generation else { return }
                outgoing.isHidden = true
                outgoing.layer?.transform = CATransform3DIdentity
            }
        }

        incoming.layer?.removeAnimation(forKey: "panelSlide")
        incoming.layer?.transform = CATransform3DIdentity
        let inAnim = CABasicAnimation(keyPath: "transform.translation.x")
        inAnim.fromValue = direction * width
        inAnim.toValue = 0
        inAnim.duration = duration
        inAnim.timingFunction = timing
        incoming.layer?.add(inAnim, forKey: "panelSlide")

        outgoing.layer?.removeAnimation(forKey: "panelSlide")
        outgoing.layer?.transform = CATransform3DMakeTranslation(-direction * width, 0, 0)
        let outAnim = CABasicAnimation(keyPath: "transform.translation.x")
        outAnim.fromValue = 0
        outAnim.toValue = -direction * width
        outAnim.duration = duration
        outAnim.timingFunction = timing
        outgoing.layer?.add(outAnim, forKey: "panelSlide")

        CATransaction.commit()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.preloadTask?.cancel()
        coordinator.preloadTask = nil
    }

    @discardableResult
    private func ensureHost(
        for key: Key,
        in container: NSView,
        coordinator: Coordinator,
        hidden: Bool
    ) -> NSHostingView<AnyView> {
        if let existing = coordinator.hosts[key] {
            return existing
        }
        let host = Self.makeHost(rootView: content(key), in: container, hidden: hidden)
        coordinator.hosts[key] = host
        return host
    }

    private static func makeHost(rootView: AnyView, in container: NSView, hidden: Bool) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: rootView)
        host.wantsLayer = true
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        host.isHidden = hidden
        container.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return host
    }
}
