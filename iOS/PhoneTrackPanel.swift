import SwiftUI
import VidCoreEngine

enum PhoneTrackTab: String, CaseIterable, Hashable {
    case video = "Video"
    case audio = "Audio"
    case subtitles = "Subtitles"
}

/// Unified three-tab track selector for iOS/iPadOS: shown as a sheet on portrait iPhone and
/// tabletop mode, and as a floating trailing glass sidebar on iPad and landscape iPhone.
struct PhoneTrackPanel: View {
    @Bindable var session: PhoneSession
    let isSidebar: Bool
    let onClose: () -> Void
    @AppStorage("trackSidebarTab") private var selectedTab = PhoneTrackTab.video

    var body: some View {
        let content = VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            switch selectedTab {
            case .video:
                PhoneVideoTab(session: session, isSidebar: isSidebar)
            case .audio:
                PhoneAudioTab(session: session, isSidebar: isSidebar)
            case .subtitles:
                PhoneSubtitleTab(
                    session: session,
                    isSidebar: isSidebar,
                    onSearch: openSubtitleSearch
                )
            }
        }
        .tint(.accentColor)

        if isSidebar {
            content
                .frame(maxHeight: .infinity)
                .playbackControlBackground(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .environment(\.colorScheme, .dark)
        } else {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Picker("Track Category", selection: $selectedTab) {
                ForEach(PhoneTrackTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if isSidebar {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, isSidebar ? 12 : 20)
        .padding(.bottom, 10)
    }

    private func openSubtitleSearch() {
        if !isSidebar {
            onClose()
        }
        session.openSubtitleSearch()
    }
}

private struct PhoneVideoTab: View {
    @Bindable var session: PhoneSession
    let isSidebar: Bool

    private var fallbackBadge: (trackID: Int, reason: DolbyVisionFallbackReason)? {
        let tracks = session.videoTracks
        let selectedIndex = session.selectedVideoTrackIndex
        guard let reason = session.dolbyVisionFallback, tracks.indices.contains(selectedIndex) else { return nil }
        let selected = tracks[selectedIndex]
        guard selected.doviProfile > 0, !selected.usesBaseLayer else { return nil }

        let metalTrack = tracks.first { $0.streamIndex == selected.streamIndex && $0.usesBaseLayer }
        return ((metalTrack ?? selected).id, reason)
    }

    var body: some View {
        @Bindable var player = session.player
        let badge = fallbackBadge

        NavigationStack {
            Form {
                if !session.videoTracks.isEmpty {
                    Section("Tracks") {
                        ForEach(Array(session.videoTracks.enumerated()), id: \.element.id) { index, track in
                            VideoTrackRow(
                                track: track,
                                index: index,
                                isSelected: index == session.selectedVideoTrackIndex,
                                fallback: badge?.trackID == track.id ? badge?.reason : nil,
                                inForm: true
                            ) {
                                Task { await session.selectVideoTrack(at: index) }
                            }
                            .disabled(session.isSwitchingVideoTrack)
                        }
                    }
                }

                VideoAdjustmentsControls(
                    picture: $player.pictureAdjustments,
                    geometry: $player.geometryOverrides,
                    effectiveGeometry: player.effectiveDisplayGeometry,
                    hasBlackBarMetadata: player.hasBlackBarMetadata
                )

                VideoProcessingFormSections(player: player, viewModel: session)
            }
            .scrollContentBackground(isSidebar ? .hidden : .visible)
            .containerBackground(isSidebar ? AnyShapeStyle(.clear) : AnyShapeStyle(.background), for: .navigation)
            .toolbar(.hidden, for: .navigationBar)
        }
    }
}

private struct PhoneAudioTab: View {
    @Bindable var session: PhoneSession
    let isSidebar: Bool

    var body: some View {
        let hasOffset = session.externalAudioOffset != nil
        let isTimingZero = session.audioDelay == 0 && (session.externalAudioOffset ?? 0) == 0

        Form {
            Section("Tracks") {
                if session.audioTracks.isEmpty {
                    Text("No Audio Tracks")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(session.audioTracks.enumerated()), id: \.element.id) { index, track in
                        AudioTrackRow(
                            track: track,
                            index: index,
                            isSelected: index == session.selectedAudioTrackIndex,
                            inForm: true
                        ) {
                            Task { await session.selectAudioTrack(at: index) }
                        }
                    }
                }
            }

            Section {
                Button {
                    Task { await session.openExternalAudioFiles() }
                } label: {
                    Label("Add Audio File…", systemImage: "plus.circle")
                }
                .disabled(!session.player.canSwitchTracks)
            }

            Section("Timing") {
                PhoneDelayRow(
                    title: "Audio Delay",
                    delay: $session.audioDelay,
                    step: 0.05,
                    adjust: session.adjustAudioDelay(by:)
                )
                if hasOffset {
                    PhoneDelayRow(
                        title: "External Audio Offset",
                        delay: session.externalAudioOffsetBinding,
                        step: 0.1,
                        adjust: session.adjustExternalAudioOffset(by:)
                    )
                }
                Button("Reset Timing") {
                    session.audioDelay = 0
                    if hasOffset {
                        session.externalAudioOffsetBinding.wrappedValue = 0
                    }
                }
                .disabled(isTimingZero)
            }
        }
        .scrollContentBackground(isSidebar ? .hidden : .visible)
        .contentMargins(.horizontal, isSidebar ? 16 : 0, for: .scrollContent)
    }
}

private struct PhoneSubtitleTab: View {
    @Bindable var session: PhoneSession
    let isSidebar: Bool
    let onSearch: () -> Void
    @State private var secondary = false

    var body: some View {
        @Bindable var player = session.player
        let selected = secondary ? player.selectedSecondarySubtitleTrackIndex : player.selectedSubtitleTrackIndex
        let other = secondary ? player.selectedSubtitleTrackIndex : player.selectedSecondarySubtitleTrackIndex
        let scope = player.subtitleTracks.indices.contains(selected)
            ? player.subtitleTracks[selected].customizationScope
            : .full
        let delayBinding = secondary ? $player.secondarySubtitleDelay : $player.subtitleDelay

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Subtitle Role", selection: $secondary) {
                    Text("Primary").tag(false)
                    Text("Secondary").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button(action: onSearch) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .foregroundStyle(session.subtitleSearch.isPresented ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Search Subtitles")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Form {
                Section("Tracks") {
                    SubtitleRow(track: nil, index: -1, isSelected: selected == -1, inForm: true) {
                        Task { await session.selectSubtitleTrack(at: -1, secondary: secondary) }
                    }

                    ForEach(Array(player.subtitleTracks.enumerated()), id: \.element.id) { index, track in
                        SubtitleRow(track: track, index: index, isSelected: selected == index, inForm: true) {
                            Task { await session.selectSubtitleTrack(at: index, secondary: secondary) }
                        }
                        .disabled(index == other)
                    }
                }

                Section {
                    Button { [secondary] in
                        Task { await session.openExternalSubtitleFiles(secondary: secondary) }
                    } label: {
                        Label("Add Subtitle File…", systemImage: "plus.circle")
                    }
                    .disabled(!player.canSwitchTracks || player.isLoadingExternalSubtitles)

                    Button { [secondary] in
                        Task { await session.openExternalSubtitleFolder(secondary: secondary) }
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
                } footer: {
                    Text("Files may grant access to only one subtitle file at a time. Use Find Subtitles in Video Folder to load matching subtitles from the video’s folder.")
                }

                Section("Timing") {
                    PhoneDelayRow(
                        title: "Subtitle Delay",
                        delay: delayBinding,
                        step: 0.1,
                        adjust: { [secondary] delta in session.adjustSubtitleDelay(by: delta, secondary: secondary) }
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
            .scrollContentBackground(isSidebar ? .hidden : .visible)
            .contentMargins(.horizontal, isSidebar ? 16 : 0, for: .scrollContent)
        }
    }
}

private struct PhoneDelayRow: View {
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
