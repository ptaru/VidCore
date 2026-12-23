import AppKit
import SwiftUI
import VidCoreEngine

struct TrackSidebar: View {
    @Bindable var viewModel: PlayerViewModel
    let isFloating: Bool
    @Binding var width: Double
    let onClose: () -> Void
    @AppStorage(Preferences.Key.trackSidebarTab) private var videoTab = TrackSidebarTab.video
    @AppStorage(Preferences.Key.audioTrackSidebarTab) private var audioTab = TrackSidebarTab.audio

    private var selectedTab: TrackSidebarTab { viewModel.isAudioOnly ? audioTab : videoTab }
    private var selectedTabBinding: Binding<TrackSidebarTab> {
        viewModel.isAudioOnly ? $audioTab : $videoTab
    }

    var body: some View {
        PlayerSidebarContainer(isFloating: isFloating, width: $width) {
            header
        } content: {
            PanelHost(shown: selectedTab, preload: TrackSidebarTab.allCases) { tab in
                switch tab {
                case .video:
                    AnyView(VideoSidebarTab(viewModel: viewModel).environment(\.colorScheme, .dark))
                case .audio:
                    AnyView(AudioSidebarTab(viewModel: viewModel).environment(\.colorScheme, .dark))
                case .subtitles:
                    AnyView(SubtitleOrLyricsTab(viewModel: viewModel).environment(\.colorScheme, .dark))
                }
            }
            .id(viewModel.identity)
        }
    }

    private var header: some View {
        let picker = Picker("Track Category", selection: selectedTabBinding) {
            ForEach(TrackSidebarTab.allCases, id: \.self) { tab in
                Text(tab == .subtitles && viewModel.isAudioOnly ? "Lyrics" : tab.rawValue).tag(tab)
            }
        }
        return HStack(spacing: 6) {
            Group {
                if #available(macOS 27, *) {
                    picker.pickerStyle(.tabs)
                } else {
                    picker.pickerStyle(.segmented)
                }
            }
            .labelsHidden()
            Spacer(minLength: 4)
            SidebarPinButton()
            SidebarCloseButton(action: onClose)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct VideoSidebarTab: View {
    let viewModel: PlayerViewModel

    var body: some View {
        // Decided here rather than in `TrackSidebar`, since panels are cached across files.
        if viewModel.isAudioOnly {
            ContentUnavailableView("No Video Tracks", systemImage: "film")
        } else {
            NavigationStack {
                Form {
                    VideoTrackFormSections(viewModel: viewModel)
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            }
        }
    }
}

private struct AudioSidebarTab: View {
    let viewModel: PlayerViewModel

    var body: some View {
        Form {
            AudioTrackFormSections(viewModel: viewModel)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

/// Audio-only files get the lyrics form in place of subtitles, as on iOS; panels are cached, so the choice is
/// made here.
private struct SubtitleOrLyricsTab: View {
    let viewModel: PlayerViewModel

    var body: some View {
        if viewModel.isAudioOnly {
            LyricsSourcesForm(lyrics: viewModel.lyrics, track: viewModel.lyricsTrack, duration: viewModel.duration)
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
        } else {
            SubtitleSidebarTab(viewModel: viewModel)
        }
    }
}

private struct SubtitleSidebarTab: View {
    @Bindable var viewModel: PlayerViewModel
    @State private var secondary = false

    var body: some View {
        let rolePicker = Picker("Subtitle Role", selection: $secondary) {
            Text("Primary").tag(false)
            Text("Secondary").tag(true)
        }

        VStack(spacing: 0) {
            Group {
                if #available(macOS 27, *) {
                    rolePicker.pickerStyle(.tabs)
                } else {
                    rolePicker.pickerStyle(.segmented)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                SidebarHeaderButton(
                    "Search Subtitles (⌘F)",
                    symbol: "magnifyingglass",
                    isOn: viewModel.subtitleSearch.isPresented
                ) {
                    viewModel.openSubtitleSearch()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            PanelHost(shown: secondary, preload: [false, true]) { isSecondary in
                AnyView(
                    SubtitleRoleForm(viewModel: viewModel, secondary: isSecondary)
                        .environment(\.colorScheme, .dark)
                )
            }
        }
    }
}

private struct SubtitleRoleForm: View {
    let viewModel: PlayerViewModel
    let secondary: Bool

    var body: some View {
        Form {
            SubtitleTrackFormSections(viewModel: viewModel, secondary: secondary)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .padding(.top, -10)
    }
}

/// Hosts tabs in `NSHostingView` and hides others; visible tab builds now, rest pre-warm after open. Tab
/// content needs `@Observable`/`@Binding`.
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
                // Let both the floating hide and pinned window expansion finish before building hidden tabs.
                try? await Task.sleep(for: .milliseconds(550))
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

        let start = oldIndex!
        let end = newIndex!
        let direction: CGFloat = end > start ? 1 : -1

        var strip: [NSHostingView<AnyView>] = [outgoing]
        let step = end > start ? 1 : -1
        var index = start + step
        while index != end {
            if let middle = coordinator.hosts[preload[index]] {
                strip.append(middle)
            }
            index += step
        }
        strip.append(incoming)

        let participating = Set(strip.map(ObjectIdentifier.init))
        for host in coordinator.hosts.values where !participating.contains(ObjectIdentifier(host)) {
            host.layer?.removeAnimation(forKey: "panelSlide")
            host.layer?.transform = CATransform3DIdentity
            host.isHidden = true
        }

        for host in strip {
            host.isHidden = false
            host.layoutSubtreeIfNeeded()
        }

        let isMultiHop = strip.count > 2
        let duration: CFTimeInterval = isMultiHop ? 0.28 : 0.22
        let timing = CAMediaTimingFunction(name: isMultiHop ? .easeInEaseOut : .easeOut)
        let lastOffset = strip.count - 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated {
                guard coordinator.transitionGeneration == generation else { return }
                for host in strip where host !== incoming {
                    host.isHidden = true
                    host.layer?.transform = CATransform3DIdentity
                }
            }
        }

        for (offset, host) in strip.enumerated() {
            let fromX = CGFloat(offset) * direction * width
            let toX = CGFloat(offset - lastOffset) * direction * width
            host.layer?.removeAnimation(forKey: "panelSlide")
            host.layer?.transform = toX == 0 ? CATransform3DIdentity : CATransform3DMakeTranslation(toX, 0, 0)
            let anim = CABasicAnimation(keyPath: "transform.translation.x")
            anim.fromValue = fromX
            anim.toValue = toX
            anim.duration = duration
            anim.timingFunction = timing
            host.layer?.add(anim, forKey: "panelSlide")
        }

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
