#if os(macOS)
import AppKit
import SwiftUI
import VidCoreEngine

@MainActor
@Observable
final class PreviewPresentation {
    enum HostMode: Int {
        case inline = 1
        case panel = 5
    }

    var hostMode: HostMode?

    func isInline(size: CGSize, fullPreviewSize: CGSize) -> Bool {
        if let hostMode { return hostMode == .inline }
        return size.width < fullPreviewSize.width || size.height < fullPreviewSize.height
    }
}

struct PreviewPlayerView: View {
    private static let playbackRates = [2.0, 1.5, 1.25, 1.0, 0.5]
    private static let fullSizeIconSize: CGFloat = 16

    let player: MediaPlayer
    let fullPreviewSize: CGSize
    let presentation: PreviewPresentation
    let trackpadScrubber: TrackpadScrubber
    let togglePlayback: () -> Void
    let beginTimelineDrag: () -> Void
    @State private var isPointerOverPreview = false
    @State private var isDragging = false
    @State private var showsTracks = false
    @State private var scrubTime = 0.0

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let isCompact = presentation.isInline(size: size, fullPreviewSize: fullPreviewSize)
            let videoSize = isCompact
                ? VideoDisplayGeometry.fittedRect(aspect: player.effectiveDisplayAspectRatio, in: size).size
                : size
            let cornerRadius: CGFloat = isCompact ? 6 : 0
            let videoShape = RoundedRectangle(cornerRadius: cornerRadius)
            let cornerFraction = min(0.5, cornerRadius / max(1, videoSize.height))

            MetalVideoRenderer(player: player)
                .overlay { PlaybackSubtitleOverlay(player: player) }
                .frame(width: videoSize.width, height: videoSize.height)
                .clipShape(videoShape)
                .overlay {
                    if isCompact {
                        videoShape.strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: .white.opacity(0.21), location: 0),
                                    .init(color: .clear, location: cornerFraction),
                                    .init(color: .clear, location: 1 - cornerFraction),
                                    .init(color: .white.opacity(0.21), location: 1),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                        .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(isCompact ? Color.clear : Color.black)
                .contentShape(Rectangle())
                .overlay {
                    if isCompact && (isPointerOverPreview || trackpadScrubber.position != nil) {
                        compactPlaybackControl.transition(.identity)
                    }
                }
                .overlay(alignment: .bottom) {
                    if !isCompact {
                        transportControls
                            .padding(.horizontal, 18)
                            .padding(.bottom, 12)
                            .opacity(showFullControls ? 1 : 0)
                            .animation(.easeInOut(duration: 0.2), value: showFullControls)
                            .allowsHitTesting(showFullControls)
                            .accessibilityHidden(!showFullControls)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if !isCompact && player.hasAudio {
                        volumeControls
                            .padding(12)
                            .opacity(showFullControls ? 1 : 0)
                            .animation(.easeInOut(duration: 0.2), value: showFullControls)
                            .allowsHitTesting(showFullControls)
                            .accessibilityHidden(!showFullControls)
                    }
                }
                .onHover { isPointerOverPreview = $0 }
                .onChange(of: isCompact) { _, compact in
                    if compact { showsTracks = false }
                }
        }
        .environment(\.colorScheme, .dark)
    }

    private var showFullControls: Bool {
        isPointerOverPreview || isDragging || showsTracks || trackpadScrubber.position != nil
    }

    private var timelinePosition: Double {
        let time = isDragging ? scrubTime : (trackpadScrubber.position ?? player.currentTime)
        return min(max(0, time), player.duration)
    }

    private var compactPlaybackControl: some View {
        Button(action: togglePlayback) {
            Image(systemName: playbackIcon)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(CompactPlaybackButtonStyle())
        .playbackControlBackground(in: Circle(), clear: true)
        .overlay {
            if playbackProgress > 0 {
                Circle()
                    .trim(from: 0, to: playbackProgress)
                    .stroke(.white, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(3)
                    .allowsHitTesting(false)
            }
        }
        .scaleEffect(player.isPlaying ? 1.5 : 1)
        .animation(.easeInOut(duration: 0.4), value: player.isPlaying)
        .accessibilityLabel(playbackLabel)
        .accessibilityValue(hasTimeline ? playbackProgress.formatted(.percent.precision(.fractionLength(0))) : "")
    }

    private var playbackProgress: Double {
        guard hasTimeline, timelinePosition.isFinite else { return 0 }
        return timelinePosition / player.duration
    }

    private struct CompactPlaybackButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.brightness(configuration.isPressed ? -0.22 : 0)
        }
    }

    private var transportControls: some View {
        HStack(spacing: 12) {
            if hasTimeline {
                skipButton(by: -15, icon: "gobackward.15", label: "Back 15 seconds")
            }

            Button(action: togglePlayback) {
                Image(systemName: playbackIcon)
                    .font(.system(size: Self.fullSizeIconSize, weight: .semibold))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playbackLabel)

            if hasTimeline {
                skipButton(by: 15, icon: "goforward.15", label: "Forward 15 seconds")
                timeLabel(timelinePosition)
                Slider(value: Binding(
                    get: { timelinePosition },
                    set: updatePosition
                ), in: 0...player.duration, onEditingChanged: scrubEditingChanged)
                .tint(.white)
                .accessibilityLabel("Playback position")
                timeLabel(player.duration)
            }

            playbackOptionsMenu

            if player.audioTracks.count > 1 || !player.subtitleTracks.isEmpty || videoTrackIndices.count > 1 {
                tracksButton
            }
        }
        .controlSize(.small)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(maxWidth: 680)
        .playbackControlBackground(in: RoundedRectangle(cornerRadius: 16))
    }

    private var volumeControls: some View {
        HStack(spacing: 7) {
            Button {
                player.toggleMute()
                PreviewVolume.save(from: player)
            } label: {
                Image(systemName: player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: Self.fullSizeIconSize))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isMuted ? "Unmute" : "Mute")

            Slider(value: Binding(get: { player.volume }, set: { player.volume = $0
                PreviewVolume.save(from: player)
            }), in: 0...1)
                .frame(width: 88)
                .tint(.white)
                .accessibilityLabel("Volume")
        }
        .controlSize(.small)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .playbackControlBackground(in: Capsule())
    }

    private var hasTimeline: Bool { player.duration.isFinite && player.duration > 0 }

    private var playbackOptionsMenu: some View {
        Menu {
            Picker("Playback speed", selection: Binding(
                get: { player.playbackRate },
                set: { player.playbackRate = $0 }
            )) {
                ForEach(Self.playbackRates, id: \.self) { rate in
                    Text(rateLabel(rate)).tag(rate)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            Divider()

            Picker("Playback direction", selection: Binding(
                get: { player.playbackDirection },
                set: { direction in Task { await player.setPlaybackDirection(direction) } }
            )) {
                Text("Forward").tag(PlaybackDirection.forward)
                Text("Backward (Video Only)").tag(PlaybackDirection.backward)
            }
            .pickerStyle(.inline)
            .disabled(!player.canReversePlayback)
        } label: {
            menuIcon("speedometer")
        }
        .menuOrder(.fixed)
        .fixedSize()
        .accessibilityLabel("Playback options")
        .accessibilityValue(
            player.playbackDirection == .forward
                ? "Forward, \(rateLabel(player.playbackRate))"
                : "Backward, \(rateLabel(player.playbackRate))"
        )
    }

    private func rateLabel(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private func skipButton(by offset: Double, icon: String, label: String) -> some View {
        Button {
            let target = min(max(0, player.currentTime + offset), player.duration)
            Task { await player.seek(to: target) }
        } label: {
            Image(systemName: icon)
                .font(.system(size: Self.fullSizeIconSize))
                .frame(width: 22, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var playbackIcon: String {
        if player.state == .finished { return "arrow.counterclockwise" }
        return player.isPlaying ? "pause.fill" : "play.fill"
    }

    private var playbackLabel: String {
        if player.state == .finished { return "Replay" }
        return player.isPlaying ? "Pause" : "Play"
    }

    private func timeLabel(_ seconds: Double) -> some View {
        Text(Duration.seconds(max(0, seconds)).formatted(.time(pattern: player.duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
            .font(.caption.monospacedDigit())
            .fixedSize()
    }

    private var videoTrackIndices: [Int] {
        let tracks = player.videoTracks
        return tracks.indices.filter { tracks[$0].presentation == .original }
    }

    private var tracksButton: some View {
        Button {
            showsTracks.toggle()
        } label: {
            menuIcon("list.bullet")
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Tracks")
        .accessibilityLabel("Tracks")
        .popover(isPresented: $showsTracks, arrowEdge: .top) {
            ViewThatFits(in: .vertical) {
                trackSections.fixedSize(horizontal: false, vertical: true)
                ScrollView { trackSections }
            }
            .frame(width: 320)
            .frame(maxHeight: 320)
            .background(.black.opacity(0.12))
        }
    }

    private var trackSections: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !player.audioTracks.isEmpty {
                trackSection("Audio") {
                    ForEach(Array(player.audioTracks.enumerated()), id: \.element.id) { index, track in
                        trackRow(track.displayName, selected: index == player.selectedAudioTrackIndex) {
                            await player.selectAudioTrack(at: index)
                        }
                    }
                }
            }

            if !player.subtitleTracks.isEmpty {
                trackSection("Subtitles") {
                    trackRow("Off", selected: player.selectedSubtitleTrackIndex == -1) {
                        await player.selectSubtitleTrack(at: -1)
                    }
                    ForEach(Array(player.subtitleTracks.enumerated()), id: \.element.id) { index, track in
                        trackRow(track.displayName, selected: index == player.selectedSubtitleTrackIndex) {
                            await player.selectSubtitleTrack(at: index)
                        }
                    }
                }
            }

            let tracks = player.videoTracks
            let selectedIndex = player.selectedVideoTrackIndex
            let selectedStream = tracks.indices.contains(selectedIndex) ? tracks[selectedIndex].streamIndex : nil
            if videoTrackIndices.count > 1 {
                trackSection("Video") {
                    ForEach(videoTrackIndices, id: \.self) { index in
                        let track = tracks[index]
                        trackRow(track.displayName, selected: track.streamIndex == selectedStream) {
                            await player.selectVideoTrack(at: index)
                        }
                    }
                }
            }
        }
        .padding(.bottom, 6)
    }

    private func trackSection<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        Section {
            content()
        } header: {
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                Divider()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.black.opacity(0.10))
        }
    }

    private func trackRow(_ name: String, selected: Bool, action: @escaping () async -> Void) -> some View {
        Button {
            showsTracks = false
            Task { await action() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)

                Text(name)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .help(name)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.1) : Color.clear)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!player.canSwitchTracks)
    }

    private func menuIcon(_ name: String) -> some View {
        let configuration = NSImage.SymbolConfiguration(pointSize: Self.fullSizeIconSize, weight: .regular)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        return (image.map { Image(nsImage: $0) } ?? Image(systemName: name))
            .frame(width: 22, height: 24)
    }

    private func updatePosition(_ time: Double) {
        if isDragging {
            scrubTime = time
            player.scrub(to: time)
        } else {
            Task { await player.seek(to: time) }
        }
    }

    private func scrubEditingChanged(_ editing: Bool) {
        if editing {
            scrubTime = timelinePosition
            beginTimelineDrag()
            player.startScrub()
        } else {
            Task { await player.endScrub() }
        }
        isDragging = editing
    }
}
#endif
