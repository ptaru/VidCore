import SwiftUI
import VidCoreEngine

struct VideoTrackMenu: View {
    @Bindable var viewModel: PlayerViewModel
    @Binding var isPresented: Bool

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
        let badge = fallbackBadge
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section(
                        header:
                            VStack(alignment: .leading, spacing: 0) {
                                MenuSectionHeader(title: "Video Tracks")
                                Divider()
                            }
                            .background(.ultraThinMaterial)
                    ) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(viewModel.videoTracks.enumerated()), id: \.element.id) {
                                index, track in
                                let isSelected = index == viewModel.selectedVideoTrackIndex
                                VideoTrackRow(
                                    track: track,
                                    index: index,
                                    isSelected: isSelected,
                                    fallback: badge?.trackID == track.id ? badge?.reason : nil,
                                    action: {
                                        Task { await viewModel.selectVideoTrack(at: index) }
                                        isPresented = false
                                    }
                                )
                                .disabled(viewModel.isSwitchingVideoTrack)
                            }
                        }
                    }
                }
            }
        }
        .padding(.bottom, 6)
    }
}

struct AudioTrackMenu: View {
    @Bindable var viewModel: PlayerViewModel
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section(
                        header:
                            VStack(alignment: .leading, spacing: 0) {
                                MenuSectionHeader(title: "Audio Tracks")
                                Divider()
                            }
                            .background(.ultraThinMaterial)
                    ) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(viewModel.audioTracks.enumerated()), id: \.element.id) {
                                index, track in
                                AudioTrackRow(
                                    track: track,
                                    index: index,
                                    isSelected: index == viewModel.selectedAudioTrackIndex,
                                    action: {
                                        Task { await viewModel.selectAudioTrack(at: index) }
                                        isPresented = false
                                    }
                                )
                            }
                            AddTrackRow(title: "Add Audio File…") {
                                isPresented = false
                                Task { await viewModel.openExternalAudioFiles() }
                            }
                            .disabled(!viewModel.player.canSwitchTracks)
                        }
                    }
                }
            }
            #if os(macOS)
            .frame(maxHeight: 300)
            #else
            .frame(maxHeight: .infinity)
            #endif
            Divider()
            // One padded block, so the margins stay the same with one or two controls.
            VStack(spacing: 4) {
                TrackDelayControl(
                    title: "Audio Delay", delay: $viewModel.audioDelay, step: 0.05,
                    adjust: viewModel.adjustAudioDelay(by:)
                )
                if viewModel.externalAudioOffset != nil {
                    TrackDelayControl(
                        title: "External Audio Offset", delay: viewModel.externalAudioOffsetBinding,
                        step: 0.1, adjust: viewModel.adjustExternalAudioOffset(by:)
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            #if os(iOS)
            .padding(.bottom, 10)
            #else
            .padding(.bottom, 6)
            #endif
        }
        #if os(iOS)
        .padding(.top, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }
}

struct SubtitleTrackMenu: View {
    @Bindable var viewModel: PlayerViewModel
    @Binding var isPresented: Bool
    @Binding var isAppearanceOpen: Bool
    @State private var secondary = false
    @State private var showsAppearance = false

    var body: some View {
        @Bindable var player = viewModel.player
        let showsTracks = !showsAppearance

        VStack(alignment: .leading, spacing: 0) {
            let picker = Picker("Subtitle Panel", selection: $showsAppearance) {
                Text("Subtitles").tag(false)
                Text("Appearance").tag(true)
            }
            Group {
                #if os(macOS)
                if #available(macOS 27, *) {
                    picker.pickerStyle(.tabs)
                } else {
                    picker.pickerStyle(.segmented)
                }
                #else
                picker.pickerStyle(.segmented)
                #endif
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
            #if os(iOS)
            .padding(.top, 20)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            #else
            .padding(12)
            #endif
            Divider()

            // Both panels apply to the chosen role.
            VStack(alignment: .leading, spacing: 0) {
                Menu {
                    Picker("Subtitle Role", selection: $secondary) {
                        Text("Primary Subtitles").tag(false)
                        Text("Secondary Subtitles").tag(true)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Text(secondary ? "Secondary Subtitles" : "Primary Subtitles")
                        .font(.headline)
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                #endif
                .menuIndicator(.visible)
                .padding(.horizontal, 13)
                .padding(.top, 10)
                .padding(.bottom, 8)
                Divider()
            }
            .background(.ultraThinMaterial)

            PanelHost(shown: showsTracks, preload: [true, false]) { isTracks in
                if isTracks {
                    AnyView(SubtitleTracksPanel(viewModel: viewModel, isPresented: $isPresented, secondary: $secondary))
                } else {
                    AnyView(SubtitleAppearancePanel(player: player, secondary: $secondary))
                }
            }
            #if os(macOS)
            .frame(height: 360)
            #else
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
        .task(id: showsAppearance) {
            guard isAppearanceOpen != showsAppearance else { return }
            // Let the Liquid Glass tab pill settle before toggling the controls bar glass.
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            isAppearanceOpen = showsAppearance
        }
        .onDisappear { isAppearanceOpen = false }
    }
}

private struct SubtitleTracksPanel: View {
    @Bindable var viewModel: PlayerViewModel
    @Binding var isPresented: Bool
    @Binding var secondary: Bool

    var body: some View {
        @Bindable var player = viewModel.player
        let selected = secondary ? player.selectedSecondarySubtitleTrackIndex : player.selectedSubtitleTrackIndex
        let other = secondary ? player.selectedSubtitleTrackIndex : player.selectedSecondarySubtitleTrackIndex

        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    SubtitleRow(track: nil, index: -1, isSelected: selected == -1) {
                        selectSubtitleTrack(at: -1, secondary: secondary)
                    }

                    ForEach(Array(player.subtitleTracks.enumerated()), id: \.element.id) { index, track in
                        SubtitleRow(track: track, index: index, isSelected: selected == index) {
                            selectSubtitleTrack(at: index, secondary: secondary)
                        }
                        .disabled(index == other)
                    }

                    AddTrackRow(title: "Add Subtitle File…") { [secondary] in
                        isPresented = false
                        Task { await viewModel.openExternalSubtitleFiles(secondary: secondary) }
                    }
                    .disabled(!player.canSwitchTracks || player.isLoadingExternalSubtitles)

                    AddTrackRow(title: "Find Subtitles in Video Folder…") { [secondary] in
                        isPresented = false
                        Task { await viewModel.openExternalSubtitleFolder(secondary: secondary) }
                    }
                    .disabled(!player.canSwitchTracks || player.isLoadingExternalSubtitles)
                    #if os(iOS)
                    Text("Files may grant access to only one subtitle file at a time. Use Find Subtitles in Video Folder to load matching subtitles from the video’s folder.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .padding(.bottom, 8)
                        .fixedSize(horizontal: false, vertical: true)
                    #endif
                }
            }
            Divider()
            TrackDelayControl(
                title: "Subtitle Delay",
                delay: secondary ? $player.secondarySubtitleDelay : $player.subtitleDelay,
                step: 0.1,
                adjust: { [secondary] delta in viewModel.adjustSubtitleDelay(by: delta, secondary: secondary) }
            )
            .padding(.horizontal, 12)
            .padding(.top, 4)
            #if os(iOS)
            .padding(.bottom, 10)
            #else
            .padding(.bottom, 6)
            #endif
        }
    }

    private func selectSubtitleTrack(at index: Int, secondary: Bool) {
        Task { await viewModel.selectSubtitleTrack(at: index, secondary: secondary) }
        isPresented = false
    }
}

private struct SubtitleAppearancePanel: View {
    @Bindable var player: MediaPlayer
    @Binding var secondary: Bool

    var body: some View {
        let selectedIndex = secondary ? player.selectedSecondarySubtitleTrackIndex : player.selectedSubtitleTrackIndex
        let scope = player.subtitleTracks.indices.contains(selectedIndex)
            ? player.subtitleTracks[selectedIndex].customizationScope
            : .full

        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                SubtitleAppearanceControls(
                    appearance: secondary ? $player.secondarySubtitleAppearance : $player.subtitleAppearance,
                    defaultPosition: secondary ? 1 : 0,
                    scope: scope
                )
            }
            .padding(12)
        }
    }
}

func formatPlaybackDelay(_ seconds: Double) -> String {
    let ms = Int((seconds * 1000).rounded())
    return ms > 0 ? "+\(ms) ms" : "\(ms) ms"
}

struct TrackDelayControl: View {
    let title: String
    @Binding var delay: Double
    let step: Double
    let adjust: (Double) -> Void

    var body: some View {
        let formattedDelay = formatPlaybackDelay(delay)
        HStack {
            Stepper {
                HStack {
                    Text(title)
                    Spacer()
                    Text(formattedDelay)
                        .monospacedDigit()
                }
            } onIncrement: {
                adjust(step)
            } onDecrement: {
                adjust(-step)
            }
            .accessibilityLabel(title)
            .accessibilityValue(formattedDelay)
            Button("Reset") { delay = 0 }
                .disabled(delay == 0)
                .accessibilityLabel("Reset \(title)")
        }
    }
}

struct MenuSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)
    }
}

struct VideoTrackRow: View {
    let track: VideoTrackInfo
    let index: Int
    let isSelected: Bool
    let fallback: DolbyVisionFallbackReason?
    let action: () -> Void

    private var fallbackHelp: String {
        guard let fallback else { return "" }
        if track.usesBaseLayer, let name = track.baseLayerName {
            return "\(fallback.explanation) Playing the \(name) base layer while Dolby Vision remains selected."
        }
        if track.doviProfile == 5 {
            return "\(fallback.explanation) Metal is applying Profile 5 reshaping."
        }
        return fallback.explanation
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .font(.system(size: 16))

                VStack(alignment: .leading, spacing: 2) {
                    let displayTitle =
                        track.selectionTitle ?? "Track \(index + 1)"
                    Text(displayTitle)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .help(displayTitle)

                    Text(track.formatDetails)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Spacer(minLength: 0)

                if fallback != nil {
                    Text("Fallback active")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                        .fixedSize()
                        .help(fallbackHelp)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        }
        .buttonStyle(.plain)
        .accessibilityHint(fallbackHelp)
    }
}

struct AudioTrackRow: View {
    let track: AudioTrackInfo
    let index: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .font(.system(size: 16))

                VStack(alignment: .leading, spacing: 2) {
                    let displayTitle =
                        track.title?.isEmpty == false ? track.title! : "Track \(index + 1)"
                    Text(displayTitle)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .help(displayTitle)

                    HStack(spacing: 6) {
                        let codecUpper = track.codecName.uppercased()
                        let langPart =
                            track.language?.isEmpty == false
                            ? "\(track.language!.uppercased()) • " : ""
                        Text(
                            "\(langPart)\(codecUpper) • \(track.sampleRate / 1000) kHz • \(track.channels)ch"
                        )
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                        if track.isDefault {
                            DefaultBadge()
                        }
                    }
                }

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        }
        .buttonStyle(.plain)
    }
}

struct AddTrackRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "plus.circle")
                    .foregroundColor(.accentColor)
                    .font(.system(size: 16))
                Text(title)
                    .font(.system(size: 13))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SubtitleRow: View {
    let track: SubtitleTrackInfo?
    let index: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .font(.system(size: 16))

                VStack(alignment: .leading, spacing: 2) {
                    if let track = track {
                        let displayTitle =
                            track.title?.isEmpty == false
                            ? track.title! : (track.language?.uppercased() ?? "Track \(index + 1)")
                        Text(displayTitle)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? .primary : .secondary)
                            .lineLimit(1)
                            .help(displayTitle)

                        HStack(spacing: 6) {
                            let codecUpper = track.codecName.uppercased()
                            let typeInfo = track.isBitmap ? "Bitmap" : "Text"
                            Text("\(codecUpper) • \(typeInfo)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)

                            if track.isDefault {
                                DefaultBadge()
                            }
                        }
                    } else {
                        Text("Off")
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? .primary : .secondary)
                    }
                }

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        }
        .buttonStyle(.plain)
    }
}

struct DefaultBadge: View {
    var body: some View {
        Text("Default")
            .font(.system(size: 9, weight: .medium))
            .foregroundColor(.orange)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.orange.opacity(0.15))
            .cornerRadius(3)
    }
}
