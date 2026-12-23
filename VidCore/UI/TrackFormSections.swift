import SwiftUI
import VidCoreEngine

// Shared by Mac sidebar and iOS panel (each wraps them in its own `Form`); on iOS `PlayerViewModel` is `PhoneSession`.

struct VideoTrackFormSections: View {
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

        if !viewModel.videoTracks.isEmpty {
            Section("Tracks") {
                ForEach(Array(viewModel.videoTracks.enumerated()), id: \.element.id) { index, track in
                    VideoTrackRow(
                        track: track,
                        index: index,
                        isSelected: index == viewModel.selectedVideoTrackIndex,
                        fallback: badge?.trackID == track.id ? badge?.reason : nil,
                        inForm: true
                    ) {
                        Task { await viewModel.selectVideoTrack(at: index) }
                    }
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
}

struct AudioTrackFormSections: View {
    @Bindable var viewModel: PlayerViewModel

    var body: some View {
        let hasOffset = viewModel.externalAudioOffset != nil
        let isTimingZero = viewModel.audioDelay == 0 && (viewModel.externalAudioOffset ?? 0) == 0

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
                        inForm: true
                    ) {
                        Task { await viewModel.selectAudioTrack(at: index) }
                    }
                    .fullWidthRowSeparator()
                }
            }
            Button {
                Task { await viewModel.openExternalAudioFiles() }
            } label: {
                IconRowLabel("Add Audio File…", systemImage: "plus.circle")
            }
            .disabled(!viewModel.player.canSwitchTracks)
        }

        // Without video there is nothing to synchronise audio with.
        if !viewModel.isAudioOnly {
            Section("Timing") {
                TrackDelayRow(
                    title: "Audio Delay",
                    delay: $viewModel.audioDelay,
                    step: 0.05,
                    adjust: viewModel.adjustAudioDelay(by:)
                )
                if hasOffset {
                    TrackDelayRow(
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

        if viewModel.player.offersLoudSoundReduction && !viewModel.airPlay.isActive {
            @Bindable var player = viewModel.player
            Section {
                Toggle("Reduce loud sounds", isOn: $player.reducesLoudSounds)
            } footer: {
                Text("Uses the dynamic range compression in Dolby tracks. Some tracks have none.")
                    .foregroundStyle(.secondary)
            }
        }

        KaraokeFormSection(player: viewModel.player)
    }
}

struct SubtitleTrackFormSections: View {
    @Bindable var viewModel: PlayerViewModel
    let secondary: Bool
    var filesFooter: String?

    var body: some View {
        @Bindable var player = viewModel.player
        let selected = secondary ? player.selectedSecondarySubtitleTrackIndex : player.selectedSubtitleTrackIndex
        let other = secondary ? player.selectedSubtitleTrackIndex : player.selectedSecondarySubtitleTrackIndex
        let scope = player.subtitleTracks.indices.contains(selected)
            ? player.subtitleTracks[selected].customizationScope
            : .full
        let delayBinding = secondary ? $player.secondarySubtitleDelay : $player.subtitleDelay

        Section("Tracks") {
            SubtitleRow(track: nil, index: -1, isSelected: selected == -1, inForm: true) {
                Task { await viewModel.selectSubtitleTrack(at: -1, secondary: secondary) }
            }
            .fullWidthRowSeparator(!player.subtitleTracks.isEmpty)

            ForEach(Array(player.subtitleTracks.enumerated()), id: \.element.id) { index, track in
                SubtitleRow(track: track, index: index, isSelected: selected == index, inForm: true) {
                    Task { await viewModel.selectSubtitleTrack(at: index, secondary: secondary) }
                }
                .disabled(index == other)
                .fullWidthRowSeparator(index < player.subtitleTracks.count - 1)
            }
        }

        Section {
            Button { [secondary] in
                Task { await viewModel.openExternalSubtitleFiles(secondary: secondary) }
            } label: {
                IconRowLabel("Add Subtitle File…", systemImage: "plus.circle")
            }
            .disabled(!player.canSwitchTracks || player.isLoadingExternalSubtitles)
            .fullWidthRowSeparator()

            Button { [secondary] in
                Task { await viewModel.openExternalSubtitleFolder(secondary: secondary) }
            } label: {
                IconRowLabel("Find Subtitles in Video Folder…", systemImage: "folder")
            }
            .disabled(!player.canSwitchTracks || player.isLoadingExternalSubtitles)
            .fullWidthRowSeparator(!secondary)

            if !secondary {
                if player.isGeneratingSubtitles {
                    Button {
                        player.cancelSubtitleGeneration()
                    } label: {
                        IconRowLabel("Stop Generating", systemImage: "stop.circle")
                    }
                } else {
                    Button {
                        SpeechSubtitleSettings.generate(with: player)
                    } label: {
                        IconRowLabel("Generate from Speech", systemImage: "waveform.circle")
                    }
                    .disabled(!player.canGenerateSubtitles)
                }
            }
        } footer: {
            if let filesFooter {
                Text(filesFooter)
            }
        }

        Section("Timing") {
            TrackDelayRow(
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
}

struct TrackDelayRow: View {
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
