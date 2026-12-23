import AVKit
import SwiftUI
import VidCoreEngine

struct PhoneAudioPlayer: View {
    let session: PhoneSession
    /// Opens the track picker, on a given tab or on the last one used for audio files.
    let openTracks: (PhoneTrackTab?) -> Void
    let openSettings: () -> Void
    private var lyrics: PlaybackLyrics { session.lyrics }
    @State private var showsInformation = false
    @State private var position: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(NowPlaying.Key.showsSpeed) private var showsSpeed = false
    @NavigationButtons(for: .music) private var navigationButtons
    @SkipSeconds(.back, for: .music) private var skipBack
    @SkipSeconds(.forward, for: .music) private var skipForward

    private var tags: [String: String] { session.player.decoder?.audioTags ?? [:] }
    private var track: AudioTrackInfo? { NowPlaying.track(in: session) }
    private var format: String { NowPlaying.format(of: track, url: session.url) }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height && proxy.size.width >= 580
            let margin: CGFloat = proxy.size.width < 370 ? 20 : 28
            let width = min(960, proxy.size.width - 2 * margin)
            let height = max(0, proxy.size.height - 60)
            VStack(spacing: 8) {
                header
                ScrollView {
                    Group {
                        if wide {
                            HStack(spacing: 32) {
                                presentation
                                    .frame(width: width * 0.44, height: max(160, height - 12))
                                controls(compact: height < 410)
                            }
                            .frame(minHeight: height)
                        } else {
                            VStack(spacing: 0) {
                                // Only the space above the controls flexes; lyrics/artwork share it without
                                // intrinsic height.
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
                    .nowPlayingMovingCover(model: session)
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.46), value: lyrics.visible)
                // Keep the cover inset, but let its shadow reach the screen edges.
                .contentMargins(.horizontal, margin, for: .scrollContent)
                .padding(.horizontal, -margin)
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(width: max(0, width))
            .frame(maxWidth: .infinity)
            .padding(.top, 8)
        }
        .background { NowPlayingBackground(cover: session.albumCover).ignoresSafeArea() }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .modifier(LyricsLookup(model: session, lyrics: lyrics))
        .stemExportSheet(model: session)
        .sheet(isPresented: $showsInformation) {
            PhoneAudioInformation(session: session, tags: tags, track: track, format: format)
                .playerSheet(session: session)
        }
        .task {
            // Usually read already, before this screen first appears; see `prepareNowPlaying`.
            guard session.albumCover == nil, let decoder = session.player.decoder else { return }
            let cover = await NowPlayingManager.cover(from: decoder)
            guard !Task.isCancelled, session.player.decoder === decoder, !session.didCleanup else { return }
            session.albumCover = cover
            session.publishPlayback()
        }
    }

    private var presentation: some View {
        NowPlayingStage(model: session, position: $position)
    }

    private var header: some View {
        HStack {
            symbol("Back", "chevron.backward") { session.requestClose() }
                .nowPlayingGlass(in: Circle())
            Spacer(minLength: 8)
            PlayerFileTitle(session: session).nowPlayingGlass(in: Capsule())
            Spacer(minLength: 8)
            Menu {
                if !showsSpeed {
                    Picker(selection: Binding(get: { session.playbackRate }, set: { session.playbackRate = $0 })) {
                        ForEach(PlaybackSpeed.nowPlaying, id: \.self) { speed in
                            Text(PlaybackSpeed.label(speed)).tag(speed)
                        }
                    } label: {
                        Label("Playback Speed", systemImage: "gauge.with.dots.needle.67percent")
                        Text(PlaybackSpeed.label(session.playbackRate))
                    }
                    .pickerStyle(.menu)
                }
                Button("Open Lyrics File…", systemImage: "quote.bubble") { lyrics.picking = true }
                Menu("Export", systemImage: "square.and.arrow.up") {
                    StemExportButtons(model: session)
                }
                Button("Information", systemImage: "info.circle") { showsInformation = true }
                Button("Settings", systemImage: "gearshape", action: openSettings)
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Circle())
            }
            .nowPlayingGlass(in: Circle())
            .accessibilityLabel("More")
        }
        .font(.title3.weight(.medium))
    }

    private func controls(compact: Bool) -> some View {
        VStack(spacing: compact ? 6 : 18) {
            NowPlayingTitle(model: session) {
                NowPlayingTitleButton(player: session.player, lyricsVisible: lyrics.visible) {
                    Menu {
                        ForEach(PlaybackSpeed.nowPlaying, id: \.self) { speed in
                            Button {
                                session.playbackRate = speed
                            } label: {
                                let title = PlaybackSpeed.label(speed)
                                if speed == session.playbackRate { Label(title, systemImage: "checkmark") }
                                else { Text(title) }
                            }
                        }
                    } label: {
                        NowPlayingSpeedLabel(rate: session.playbackRate)
                    }
                    .nowPlayingGlass(in: Circle())
                    .accessibilityLabel("Playback speed")
                    .accessibilityValue(PlaybackSpeed.label(session.playbackRate))
                }
            }
            PhoneAudioTimeline(session: session, format: format, position: $position)
            transport
            RelativeSlider(value: session.volumeSlider, range: 0...1, scrubbing: false, label: "Volume",
                           valueText: { $0.formatted(.percent.precision(.fractionLength(0))) },
                           step: 0.1, change: { session.volumeSlider = $0 }, showsSpeakers: true)
                .id(session.volumeControl.appOnly)
                .padding(.leading, RelativeSlider.speakerAlignedPadding.leading)
                .padding(.trailing, RelativeSlider.speakerAlignedPadding.trailing)
                .frame(height: 44)
                .overlay(alignment: .leading) {
                    // Keep the mute target stationary while the slider animates its speakers.
                    Button(action: session.toggleMute) {
                        Color.clear.frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(session.volumeSlider == 0 ? "Unmute" : "Mute")
                }
            HStack {
                if lyrics.song != nil {
                    symbol(lyrics.hidden ? "Show lyrics" : "Show artwork",
                           lyrics.hidden ? "quote.bubble" : "quote.bubble.fill") { lyrics.hidden.toggle() }
                        .contextMenu {
                            Button("Lyrics Sources…", systemImage: "list.bullet") { openTracks(.subtitles) }
                        }
                } else {
                    symbol("Lyrics", "quote.bubble") { openTracks(.subtitles) }
                }
                Spacer()
                symbol("Show Tracks", "slider.horizontal.3") { openTracks(nil) }
                Spacer()
                AudioRoutePicker().frame(width: 44, height: 44)
                Spacer()
                symbol("Playlist", "list.bullet") { session.showsPlaylist = true }
            }
            .font(.title2.weight(.medium))
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 8)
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
                symbol("Back \(SkipInterval.label(skipBack))", "gobackward.\(skipBack)") { session.skip(by: -Double(skipBack)) }
                    .disabled(!session.player.canSeek)
            }
            Spacer(minLength: 0)
            symbol(session.isPlaying ? "Pause" : "Play", session.isPlaying ? "pause.fill" : "play.fill") {
                session.togglePlayPause()
            }
            .font(.system(size: 42, weight: .bold)).frame(width: 64, height: 64)
            Spacer(minLength: 0)
            if replaces {
                nextButton
            } else {
                symbol("Forward \(SkipInterval.label(skipForward))", "goforward.\(skipForward)") { session.skip(by: Double(skipForward)) }
                    .disabled(!session.player.canSeek)
            }
            Spacer(minLength: 0)
            if beside { nextButton }
        }
        .font(.title2.weight(.semibold))
    }

    private var previousButton: some View {
        symbol("Previous track", "backward.fill") { session.previousItem() }
            .disabled(!session.player.canSeek && !(session.hasQueue && session.playlist.hasPrevious))
    }

    private var nextButton: some View {
        symbol("Next track", "forward.fill") { _ = session.playlist.advance(.user) }
            .disabled(!session.hasQueue || !session.playlist.hasNext)
    }

    private func symbol(_ title: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .contentTransition(.identity)
                .transaction { $0.animation = nil }
        }
        .accessibilityLabel(title)
    }
}

private struct PhoneAudioInformation: View {
    let session: PhoneSession
    let tags: [String: String]
    let track: AudioTrackInfo?
    let format: String
    @Environment(\.dismiss) private var dismiss

    private struct Detail: Identifiable {
        let id: String
        let value: String

        init(_ label: String, _ value: String) {
            id = label
            self.value = value
        }
    }

    private var details: [Detail] {
        var rows = [Detail("File", session.url.lastPathComponent)]
        for (key, label) in [("TITLE", "Title"), ("ARTIST", "Artist"), ("ALBUM", "Album"),
                             ("TRACK", "Track"), ("DATE", "Date"), ("GENRE", "Genre")] {
            if let value = tags[key], !value.isEmpty { rows.append(Detail(label, value)) }
        }
        if session.duration.isFinite, session.duration > 0 {
            rows.append(Detail("Duration", TimelineAnchor.formatTime(session.duration, duration: session.duration)))
        }
        if !format.isEmpty { rows.append(Detail("Format", format)) }
        if let track, track.channels > 0 {
            rows.append(Detail("Channels", NowPlaying.channels(track.channels)))
        }
        if session.audioTracks.count == 1, let rate = session.videoInfo?.nominalAudioBitRate, rate > 0 {
            rows.append(Detail("Bit rate", "\((Double(rate) / 1000).formatted(.number.precision(.fractionLength(0)))) kb/s"))
        }
        rows.append(Detail("Playback speed", PlaybackSpeed.label(session.playbackRate)))
        if session.airPlay.isActive {
            rows.append(Detail("Output", session.airPlay.receiverName ?? "AirPlay"))
        }
        return rows
    }

    var body: some View {
        let rows = details
        let report = rows.map { "\($0.id): \($0.value)" }.joined(separator: "\n")
        NavigationStack {
            List(rows) { row in
                LabeledContent(row.id) {
                    Text(verbatim: row.value)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Information")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    CopyButton { report }
                    ShareLink(item: report)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// Keep time updates local to the timeline while menus and artwork stay still.
private struct PhoneAudioTimeline: View {
    let session: PhoneSession
    let format: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var position: Double?
    @State private var touching = false
    @State private var barActive = false

    var body: some View {
        let time = position ?? session.displayedTime
        let duration = session.duration
        let seekable = session.player.canSeek && duration.isFinite && duration > 0
        let labels = HStack {
            Text(TimelineAnchor.formatTime(time, duration: seekable ? duration : 0))
            Spacer()
            if seekable { Text("−" + TimelineAnchor.formatTime(max(0, duration - time), duration: duration)) }
            else { Text("Streaming") }
        }
        .font(.caption.monospacedDigit().weight(touching ? .semibold : .regular))
        .foregroundStyle(.white)
        .opacity(touching ? 1 : 0.76)
        .animation(RelativeSlider.brightnessAnimation(isActive: touching, reduceMotion: reduceMotion), value: touching)
        .overlay {
            Text(format).font(.caption2.weight(.semibold)).lineLimit(1)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(.white.opacity(0.12), in: .rect(cornerRadius: 5))
                .foregroundStyle(.white.opacity(0.76))
        }
        return VStack(spacing: 0) {
            if seekable {
                RelativeSlider(value: time, range: 0...duration, chapters: session.chapters.map(\.startTime),
                               label: "Playback position", valueText: { TimelineAnchor.formatTime($0, duration: duration) },
                               step: 5, begin: { touching = true }, change: { position = $0 }, end: {
                    touching = false
                    guard let position else { return }
                    self.position = nil
                    session.skip(by: position - session.displayedTime)
                }, adjust: { session.skip(by: $0) }, activeChanged: { barActive = $0 },
                   advancing: session.isPlaying && position == nil ? session.playbackRate : 0)
                RelativeSliderAlignedRow(active: touching || barActive) { labels }
            } else {
                labels
            }
        }
    }
}

private struct AudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemBlue
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
