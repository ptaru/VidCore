import AppKit
import SwiftUI
import VidCoreEngine

/// Trailing sidebar for selecting video, audio, and subtitle tracks and adjusting them
/// without dismissing playback or crowding the transport bar.
struct TrackSidebar: View {
    @Bindable var viewModel: PlayerViewModel
    let isFloating: Bool
    @Binding var width: Double
    let onClose: () -> Void
    @AppStorage(Preferences.Key.trackSidebarTab) private var selectedTab = TrackSidebarTab.video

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
                    AnyView(SubtitleSidebarTab(viewModel: viewModel).environment(\.colorScheme, .dark))
                }
            }
            .id(viewModel.identity)
        }
    }

    private var header: some View {
        let picker = Picker("Track Category", selection: $selectedTab) {
            ForEach(TrackSidebarTab.allCases, id: \.self) { tab in
                Text(tab.rawValue).tag(tab)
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
    @Bindable var viewModel: PlayerViewModel

    private var fallbackBadge: (trackID: Int, reason: DolbyVisionFallbackReason)? {
        let tracks = viewModel.videoTracks
        let selectedIndex = viewModel.selectedVideoTrackIndex
        guard let reason = viewModel.dolbyVisionFallback, tracks.indices.contains(selectedIndex) else { return nil }
        let selected = tracks[selectedIndex]
        guard selected.doviProfile > 0, !selected.usesBaseLayer else { return nil }

        let metalTrack = tracks.first { $0.streamIndex == selected.streamIndex && $0.usesBaseLayer }
        return ((metalTrack ?? selected).id, reason)
    }

    var body: some View {
        @Bindable var player = viewModel.player
        let badge = fallbackBadge

        NavigationStack {
            Form {
                if !viewModel.videoTracks.isEmpty {
                    Section("Tracks") {
                        ForEach(Array(viewModel.videoTracks.enumerated()), id: \.element.id) { index, track in
                            VideoTrackRow(
                                track: track,
                                index: index,
                                isSelected: index == viewModel.selectedVideoTrackIndex,
                                fallback: badge?.trackID == track.id ? badge?.reason : nil,
                                inForm: true,
                                action: {
                                    Task { await viewModel.selectVideoTrack(at: index) }
                                }
                            )
                            .disabled(viewModel.isSwitchingVideoTrack)
                        }
                    }
                }

                VideoAdjustmentsControls(
                    picture: $player.pictureAdjustments,
                    geometry: $player.geometryOverrides,
                    effectiveGeometry: player.effectiveDisplayGeometry,
                    hasBlackBarMetadata: player.hasBlackBarMetadata
                )

                VideoProcessingFormSections(player: player, viewModel: viewModel)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
    }
}

private struct AudioSidebarTab: View {
    @Bindable var viewModel: PlayerViewModel

    var body: some View {
        let hasOffset = viewModel.externalAudioOffset != nil
        let isTimingZero = viewModel.audioDelay == 0 && (viewModel.externalAudioOffset ?? 0) == 0

        Form {
            Section("Tracks") {
                if viewModel.audioTracks.isEmpty {
                    Text("No Audio Tracks")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(viewModel.audioTracks.enumerated()), id: \.element.id) { index, track in
                        AudioTrackRow(
                            track: track,
                            index: index,
                            isSelected: index == viewModel.selectedAudioTrackIndex,
                            inForm: true,
                            action: {
                                Task { await viewModel.selectAudioTrack(at: index) }
                            }
                        )
                    }
                }
            }

            Section {
                Button {
                    Task { await viewModel.openExternalAudioFiles() }
                } label: {
                    Label("Add Audio File…", systemImage: "plus.circle")
                }
                .disabled(!viewModel.player.canSwitchTracks)
            }

            Section("Timing") {
                FormDelayRow(
                    title: "Audio Delay",
                    delay: $viewModel.audioDelay,
                    step: 0.05,
                    adjust: viewModel.adjustAudioDelay(by:)
                )
                if hasOffset {
                    FormDelayRow(
                        title: "External Audio Offset",
                        delay: viewModel.externalAudioOffsetBinding,
                        step: 0.1,
                        adjust: viewModel.adjustExternalAudioOffset(by:)
                    )
                }
                Button("Reset Timing") {
                    viewModel.audioDelay = 0
                    if hasOffset {
                        viewModel.externalAudioOffsetBinding.wrappedValue = 0
                    }
                }
                .disabled(isTimingZero)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
    @Bindable var viewModel: PlayerViewModel
    let secondary: Bool

    var body: some View {
        @Bindable var player = viewModel.player
        let selected = secondary ? player.selectedSecondarySubtitleTrackIndex : player.selectedSubtitleTrackIndex
        let other = secondary ? player.selectedSubtitleTrackIndex : player.selectedSecondarySubtitleTrackIndex
        let scope = player.subtitleTracks.indices.contains(selected)
            ? player.subtitleTracks[selected].customizationScope
            : .full
        let delayBinding = secondary ? $player.secondarySubtitleDelay : $player.subtitleDelay

        Form {
            Section("Tracks") {
                SubtitleRow(track: nil, index: -1, isSelected: selected == -1, inForm: true) {
                    Task { await viewModel.selectSubtitleTrack(at: -1, secondary: secondary) }
                }

                ForEach(Array(player.subtitleTracks.enumerated()), id: \.element.id) { index, track in
                    SubtitleRow(track: track, index: index, isSelected: selected == index, inForm: true) {
                        Task { await viewModel.selectSubtitleTrack(at: index, secondary: secondary) }
                    }
                    .disabled(index == other)
                }
            }

            Section {
                Button { [secondary] in
                    Task { await viewModel.openExternalSubtitleFiles(secondary: secondary) }
                } label: {
                    Label("Add Subtitle File…", systemImage: "plus.circle")
                }
                .disabled(!player.canSwitchTracks || player.isLoadingExternalSubtitles)

                Button { [secondary] in
                    Task { await viewModel.openExternalSubtitleFolder(secondary: secondary) }
                } label: {
                    Label("Find Subtitles in Video Folder…", systemImage: "folder")
                }
                .disabled(!player.canSwitchTracks || player.isLoadingExternalSubtitles)

                if !secondary {
                    if player.isGeneratingSubtitles {
                        Button {
                            player.cancelSubtitleGeneration()
                        } label: {
                            Label("Stop Generating Subtitles", systemImage: "stop.circle")
                        }
                    } else {
                        Button {
                            SpeechSubtitleSettings.generate(with: player)
                        } label: {
                            Label("Generate Subtitles from Speech", systemImage: "waveform.circle")
                        }
                        .disabled(!player.canGenerateSubtitles)
                    }
                }
            }

            Section("Timing") {
                FormDelayRow(
                    title: "Subtitle Delay",
                    delay: delayBinding,
                    step: 0.1,
                    adjust: { [secondary] delta in viewModel.adjustSubtitleDelay(by: delta, secondary: secondary) }
                )
                Button("Reset Delay") {
                    delayBinding.wrappedValue = 0
                }
                .disabled(delayBinding.wrappedValue == 0)
            }

            Section("Appearance") {
                SubtitleAppearanceControls(
                    appearance: secondary ? $player.secondarySubtitleAppearance : $player.subtitleAppearance,
                    defaultPosition: secondary ? 1 : 0,
                    inForm: true,
                    scope: scope
                )
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .padding(.top, -10)
    }
}

/// Compact delay row for grouped `Form` timing sections.
private struct FormDelayRow: View {
    let title: String
    @Binding var delay: Double
    let step: Double
    let adjust: (Double) -> Void

    var body: some View {
        let formattedDelay = formatPlaybackDelay(delay)
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(formattedDelay)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Stepper {
                    EmptyView()
                } onIncrement: {
                    adjust(step)
                } onDecrement: {
                    adjust(-step)
                }
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityValue(formattedDelay)
            }
        }
    }
}

/// Hosts each tab in its own `NSHostingView` and switches by hiding the others.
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
