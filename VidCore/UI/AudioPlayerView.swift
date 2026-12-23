import SwiftUI
import VidCoreEngine

struct AudioPlayerView: View {
    let model: PlayerViewModel
    let context: PlayerWindowContext
    let topInset: CGFloat
    let trailingInset: CGFloat
    /// Content height below the title bar that leaves room for lyrics above the controls.
    private static let lyricsHeight: CGFloat = 560
    private var lyrics: PlaybackLyrics { model.lyrics }
    /// The next song in a window has its own lyrics, which need the height as well.
    private struct LyricsRoom: Equatable {
        let lyrics: ObjectIdentifier
        let heightNeeded: Double?
    }
    @State private var position: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(Preferences.Key.audioTrackSidebarTab) private var trackTab = TrackSidebarTab.audio
    @NavigationButtons(for: .music) private var navigationButtons
    @SkipSeconds(.back, for: .music) private var skipBack
    @SkipSeconds(.forward, for: .music) private var skipForward

    private var format: String { NowPlaying.format(of: NowPlaying.track(in: model), url: model.url) }

    var body: some View {
        GeometryReader { proxy in
            let available = CGSize(width: max(min(proxy.size.width, 320), proxy.size.width - trailingInset),
                                   height: max(0, proxy.size.height - topInset))
            let wide = available.width > available.height && available.width >= 580
            let margin: CGFloat = available.width < 370 ? 20 : 28
            let width = min(960, available.width - 2 * margin)
            let height = max(0, available.height - 16)
            // Too short for artwork or lyrics: show only the controls, with the cover beside the title.
            let mini = wide ? height < 300 : height < 400
            ScrollView {
                Group {
                    if mini {
                        controls(compact: true, mini: true, showsVolume: height >= 250)
                            .frame(maxWidth: 460, minHeight: height)
                            .frame(maxWidth: .infinity)
                    } else if wide {
                        HStack(spacing: 32) {
                            presentation
                                .frame(width: width * 0.44, height: max(160, height - 12))
                            controls(compact: height < 410)
                        }
                        .frame(minHeight: height)
                    } else {
                        VStack(spacing: 0) {
                            // Only the space above the controls flexes; lyrics and artwork share it without
                            // adding intrinsic heights.
                            Spacer(minLength: 160)
                                .frame(maxWidth: .infinity)
                                .overlay { presentation }
                                .padding(.bottom, 12)
                            controls(compact: height < 650)
                        }
                        .frame(maxWidth: 460, minHeight: height)
                        .frame(maxWidth: .infinity)
                    }
                }
                .nowPlayingMovingCover(model: model)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.46), value: lyrics.visible)
            .onChange(of: LyricsRoom(lyrics: ObjectIdentifier(lyrics), heightNeeded: mini ? topInset + Self.lyricsHeight : nil),
                      initial: true) { _, room in
                lyrics.heightNeeded = room.heightNeeded
            }
            // Keep the cover inset, but let its shadow reach the window edges.
            .contentMargins(.horizontal, margin, for: .scrollContent)
            .padding(.horizontal, -margin)
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.never)
            .frame(width: max(0, width))
            .frame(width: available.width)
            .padding(.top, topInset + 8)
        }
        .background { NowPlayingBackground(cover: model.albumCover) }
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .tint(.white)
        .buttonStyle(.plain)
        .modifier(LyricsLookup(model: model, lyrics: lyrics))
        .stemExportSheet(model: model)
        .task(id: model.player.decoder.map(ObjectIdentifier.init)) {
            guard let decoder = model.player.decoder else { return }
            let image = await NowPlayingManager.cover(from: decoder)
            guard !Task.isCancelled, model.player.decoder === decoder, !model.didCleanup else { return }
            model.albumCover = image
            NowPlayingManager.shared.update(from: model)
        }
    }

    private var presentation: some View {
        NowPlayingStage(model: model, position: $position)
    }

    private func controls(compact: Bool, mini: Bool = false, showsVolume: Bool = true) -> some View {
        VStack(spacing: compact ? 6 : 18) {
            NowPlayingTitle(model: model, showsThumbnail: mini) {
                NowPlayingTitleButton(player: model.player, lyricsVisible: lyrics.visible && !mini) {
                    Menu {
                        ForEach(PlaybackSpeed.nowPlaying, id: \.self) { speed in
                            Toggle(PlaybackSpeed.label(speed), isOn: Binding(get: { speed == model.playbackRate },
                                                                               set: { _ in model.playbackRate = speed }))
                        }
                    } label: {
                        NowPlayingSpeedLabel(rate: model.playbackRate)
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .nowPlayingGlass(in: Circle())
                    .help("Playback speed")
                    .accessibilityLabel("Playback speed")
                    .accessibilityValue(PlaybackSpeed.label(model.playbackRate))
                }
            }
            AudioTimeline(model: model, format: format, position: $position)
            transport
            if showsVolume {
                HStack(spacing: 10) {
                    Button(action: model.toggleMute) {
                        Image(systemName: "speaker.fill").frame(width: 20, height: 28).contentShape(Rectangle())
                    }
                    .help(model.volumeSlider == 0 ? "Unmute" : "Mute")
                    .accessibilityLabel(model.volumeSlider == 0 ? "Unmute" : "Mute")
                    Slider(value: Binding(get: { model.volumeSlider }, set: { model.volumeSlider = $0 }), in: 0...1)
                        .controlSize(.small)
                        .accessibilityLabel("Volume")
                    Image(systemName: "speaker.wave.3.fill").frame(width: 24).accessibilityHidden(true)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.76))
            }
            HStack {
                if lyrics.song != nil {
                    let shown = model.showsLyrics
                    symbol(shown ? "Show artwork" : "Show lyrics", shown ? "quote.bubble.fill" : "quote.bubble") {
                        model.toggleLyrics()
                    }
                        .contextMenu {
                            Button("Lyrics Sources…", systemImage: "list.bullet") { openTracks(.subtitles) }
                        }
                } else {
                    symbol("Lyrics", "quote.bubble") { openTracks(.subtitles) }
                }
                Spacer()
                symbol(context.activeSidebar == .tracks ? "Hide Tracks" : "Show Tracks", "slider.horizontal.3") {
                    context.toggleSidebar(.tracks)
                }
                Spacer()
                AirPlayRouteButton(
                    controller: model.airPlay,
                    symbol: "airplayaudio",
                    size: 32,
                    activeStyle: AnyShapeStyle(Color.accentColor),
                    idleStyle: AnyShapeStyle(.white)
                )
                Spacer()
                symbol("Playlist", "list.bullet") { context.toggleSidebar(.playlist) }
            }
            .font(.system(size: 17, weight: .medium))
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 8)
    }

    private func openTracks(_ tab: TrackSidebarTab) {
        if context.activeSidebar == .tracks && trackTab == tab {
            context.closeSidebar()
        } else {
            trackTab = tab
            if context.activeSidebar != .tracks { context.toggleSidebar(.tracks) }
        }
    }

    private var transport: some View {
        let beside = navigationButtons == .besideSkip
        // Previous and Next take the skip buttons' places, so play stays the same distance away.
        let replaces = navigationButtons == .replaceSkip
        return HStack(spacing: 0) {
            if beside { previousButton }
            Spacer(minLength: 0)
            if replaces {
                previousButton
            } else {
                symbol("Back \(SkipInterval.label(skipBack))", "gobackward.\(skipBack)") { model.skip(by: -Double(skipBack)) }
                    .disabled(!model.player.canSeek)
            }
            Spacer(minLength: 0)
            symbol(model.isPlaying ? "Pause" : "Play", model.isPlaying ? "pause.fill" : "play.fill") {
                model.togglePlayPause()
            }
            .font(.system(size: 34, weight: .bold)).frame(width: 56, height: 56)
            Spacer(minLength: 0)
            if replaces {
                nextButton
            } else {
                symbol("Forward \(SkipInterval.label(skipForward))", "goforward.\(skipForward)") { model.skip(by: Double(skipForward)) }
                    .disabled(!model.player.canSeek)
            }
            Spacer(minLength: 0)
            if beside { nextButton }
        }
        .font(.system(size: 20, weight: .semibold))
    }

    private var previousButton: some View {
        symbol("Previous track", "backward.fill") { model.previousItem() }
            .disabled(!model.player.canSeek && !context.playlist.hasPrevious)
    }

    private var nextButton: some View {
        symbol("Next track", "forward.fill") { _ = context.playlist.advance(.user) }
            .disabled(!context.playlist.hasNext)
    }

    private func symbol(_ title: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
                .contentTransition(.identity)
                .transaction { $0.animation = nil }
        }
        .help(title)
        .accessibilityLabel(title)
    }
}

// Keep time updates local to the timeline while menus and artwork stay still.
private struct AudioTimeline: View {
    let model: PlayerViewModel
    let format: String
    @Binding var position: Double?

    var body: some View {
        let time = position ?? model.displayedTime
        let duration = model.duration
        let seekable = model.player.canSeek && duration.isFinite && duration > 0
        VStack(spacing: 2) {
            if seekable {
                Slider(value: Binding(get: { min(duration, max(0, time)) }, set: { position = $0 }),
                       in: 0...duration) { editing in
                    if !editing, let target = position {
                        position = nil
                        model.skip(by: target - model.displayedTime)
                    }
                }
                .controlSize(.small)
                .accessibilityLabel("Playback position")
            }
            HStack {
                Text(TimelineAnchor.formatTime(time, duration: seekable ? duration : 0))
                Spacer()
                if seekable { Text("−" + TimelineAnchor.formatTime(max(0, duration - time), duration: duration)) }
                else { Text("Streaming") }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.76))
            .overlay {
                Text(format).font(.caption2.weight(.semibold)).lineLimit(1)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.white.opacity(0.12), in: .rect(cornerRadius: 5))
                    .foregroundStyle(.white.opacity(0.76))
            }
        }
    }
}
