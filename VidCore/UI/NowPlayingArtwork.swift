import SwiftUI
import VidCoreEngine

// Shared by Mac `AudioPlayerView` and iOS `PhoneAudioPlayer`; on iOS `PlayerViewModel` is `PhoneSession`.

enum NowPlaying {
    #if os(macOS)
    static let buttonDiameter: CGFloat = 36
    #else
    static let buttonDiameter: CGFloat = 44
    #endif

    enum Key {
        /// `KaraokeButtonVisibility` raw value; Not Now in its download prompt sets it to never.
        static let karaokeButton = "nowPlayingKaraokeButton"
        /// Whether the speed button shows; otherwise speed is in the ••• menu (iOS) or Playback menu (macOS).
        static let showsSpeed = "nowPlayingShowsSpeed"
    }

    static let thumbnail: CGFloat = 48

    static func format(of track: AudioTrackInfo?, url: URL) -> String {
        guard let track else { return url.pathExtension.uppercased() }
        return codecName(track.codecName) + (track.sampleRate > 0 ? "  ·  \(sampleRate(track.sampleRate))" : "")
    }

    /// A codec as people know it, rather than FFmpeg's decoder name such as "mp3float".
    static func codecName(_ name: String) -> String {
        switch name.lowercased() {
        case "mp3float", "mp3": "MP3"
        case "mp2float", "mp2": "MP2"
        case "aac_fixed", "aac": "AAC"
        case "eac3": "E-AC-3"
        case "ac3": "AC-3"
        case "truehd": "TrueHD"
        case "opus": "Opus"
        case "vorbis": "Vorbis"
        case "alac": "ALAC"
        case "flac": "FLAC"
        case "dca", "dts": "DTS"
        case let other where other.hasPrefix("pcm_"): "PCM"
        default: name.uppercased()
        }
    }

    static func sampleRate(_ hertz: Int) -> String {
        (Double(hertz) / 1000).formatted(.number.precision(.fractionLength(0...2))) + " kHz"
    }

    static func channels(_ count: Int) -> String {
        switch count {
        case 1: "Mono"
        case 2: "Stereo"
        case 6: "5.1"
        case 8: "7.1"
        default: "\(count) channels"
        }
    }

    @MainActor static func track(in model: PlayerViewModel) -> AudioTrackInfo? {
        let tracks = model.audioTracks
        let index = model.selectedAudioTrackIndex
        return tracks.indices.contains(index) ? tracks[index] : tracks.first
    }
}

struct NowPlayingSpeedLabel: View {
    let rate: Double

    var body: some View {
        Text(PlaybackSpeed.label(rate))
            .font(.subheadline.bold().monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .padding(.horizontal, 4)
            .frame(width: NowPlaying.buttonDiameter, height: NowPlaying.buttonDiameter)
            .contentShape(Circle())
    }
}

enum KaraokeButtonVisibility: String, CaseIterable {
    case always, lyrics, never

    var title: String {
        switch self {
        case .always: "Always"
        case .lyrics: "In Lyrics View"
        case .never: "Never"
        }
    }

    func shows(lyricsVisible: Bool) -> Bool {
        self == .always || (self == .lyrics && lyricsVisible)
    }
}

struct NowPlayingTitleButton<Speed: View>: View {
    let player: MediaPlayer
    let lyricsVisible: Bool
    @ViewBuilder var speed: () -> Speed
    @AppStorage(NowPlaying.Key.showsSpeed) private var showsSpeed = false
    @AppStorage(NowPlaying.Key.karaokeButton) private var karaoke = KaraokeButtonVisibility.always

    var body: some View {
        if showsSpeed {
            speed()
        } else if karaoke != .never {
            // Keep the row one button high; the slider grows upwards over the space above.
            Color.clear
                .frame(width: NowPlaying.buttonDiameter, height: NowPlaying.buttonDiameter)
                .overlay(alignment: .bottom) { KaraokeControl(player: player, lyricsVisible: lyricsVisible).fixedSize() }
        }
    }
}

struct NowPlayingButtonsSection: View {
    @AppStorage(NowPlaying.Key.karaokeButton) private var karaoke = KaraokeButtonVisibility.always
    @AppStorage(NowPlaying.Key.showsSpeed) private var showsSpeed = false

    var body: some View {
        Section {
            Picker("Karaoke button", selection: $karaoke) {
                ForEach(KaraokeButtonVisibility.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Show playback speed button", isOn: $showsSpeed)
        } header: {
            Text("Now Playing")
        } footer: {
            #if os(macOS)
            Text("Playback speed is always available from the Playback menu.")
                .foregroundStyle(.secondary)
            #else
            Text("When its button is hidden, playback speed is in the ••• menu.")
                .foregroundStyle(.secondary)
            #endif
        }
    }
}

extension View {
    @ViewBuilder
    func nowPlayingGlass<S: Shape>(in shape: S, interactive: Bool = true) -> some View {
        if #available(macOS 26, iOS 26, *) {
            glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }
}

enum NowPlayingCoverSlot: PreferenceKey {
    case stage, title
    static var defaultValue: [Self: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [Self: Anchor<CGRect>], nextValue: () -> [Self: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct NowPlayingBackground: View {
    let cover: CGImage?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let cover {
                    Image(decorative: cover, scale: 1)
                        .resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped().scaleEffect(1.3).blur(radius: 68)
                } else {
                    LinearGradient(colors: [.indigo, .purple, .teal], startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                LinearGradient(colors: [.black.opacity(0.32), .black.opacity(0.52), .black.opacity(0.76)],
                               startPoint: .top, endPoint: .bottom)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .allowsHitTesting(false)
    }
}

struct NowPlayingArtwork: View {
    let cover: CGImage?
    let isPlaying: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let cover {
                Image(decorative: cover, scale: 1)
                    .resizable().scaledToFit()
                    .clipShape(.rect(cornerRadius: 16))
            } else {
                Circle().fill(AngularGradient(colors: [.black, .gray, .black, .black, .gray, .black],
                                              center: .center, angle: .degrees(-35)))
                ForEach(0..<30) { ring in
                    Circle().stroke(.black.opacity(0.55), lineWidth: 1)
                        .scaleEffect(1 - Double(ring) * 0.02)
                }
                Circle().fill(.linearGradient(colors: [.orange, .pink], startPoint: .top, endPoint: .bottom))
                    .scaleEffect(0.38)
                Image(systemName: "music.note").font(.largeTitle.bold())
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .shadow(color: .black.opacity(0.32), radius: 18, y: 12)
        .scaleEffect(reduceMotion || isPlaying ? 1 : 0.86)
        .animation(reduceMotion ? nil : .spring(duration: 0.45), value: isPlaying)
        .accessibilityHidden(true)
    }
}

struct NowPlayingStage: View {
    let model: PlayerViewModel
    @Binding var position: Double?

    var body: some View {
        let lyrics = model.lyrics
        Color.clear
            .anchorPreference(key: NowPlayingCoverSlot.self, value: .bounds) { [.stage: $0] }
            .overlay {
                if let song = lyrics.song, lyrics.visible {
                    LyricsView(song: song, model: model, position: $position)
                        .id(lyrics.selected)
                        .transition(.opacity.combined(with: .offset(y: 16)))
                }
            }
    }
}

struct NowPlayingTitle<Trailing: View>: View {
    let model: PlayerViewModel
    /// Shows the cover itself in the slot rather than leaving room for the moving one.
    var showsThumbnail = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        let tags = model.player.decoder?.audioTags ?? [:]
        HStack(spacing: 12) {
            if showsThumbnail {
                // Drawn large and scaled down, so it matches the moving cover's small state.
                NowPlayingArtwork(cover: model.albumCover, isPlaying: model.isPlaying)
                    .frame(width: 240, height: 240)
                    .scaleEffect(NowPlaying.thumbnail / 240)
                    .frame(width: NowPlaying.thumbnail, height: NowPlaying.thumbnail)
            } else if model.lyrics.visible {
                Color.clear.frame(width: NowPlaying.thumbnail, height: NowPlaying.thumbnail)
            }
            VStack(alignment: .leading, spacing: 3) {
                NowPlayingLabel(text: tags["TITLE"] ?? model.url.deletingPathExtension().lastPathComponent)
                    .font(.title3.bold())
                let details = [tags["ARTIST"] ?? tags["ALBUM_ARTIST"], tags["ALBUM"]].compactMap { $0 }
                if !details.isEmpty {
                    NowPlayingLabel(text: details.joined(separator: " · "))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .frame(minHeight: NowPlaying.thumbnail)
        .anchorPreference(key: NowPlayingCoverSlot.self, value: .bounds) { [.title: $0] }
    }
}

extension View {
    /// Both anchors stay mounted and only the transform changes, so a tap can reverse mid-flight.
    func nowPlayingMovingCover(model: PlayerViewModel) -> some View {
        modifier(NowPlayingMovingCover(model: model))
    }
}

private struct NowPlayingMovingCover: ViewModifier {
    let model: PlayerViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(NowPlaying.Key.showsSpeed) private var showsSpeed = false
    @AppStorage(NowPlaying.Key.karaokeButton) private var karaoke = KaraokeButtonVisibility.always

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(NowPlayingCoverSlot.self) { slots in
            GeometryReader { proxy in
                if let stage = slots[.stage], let title = slots[.title] {
                    let bounds = proxy[stage]
                    cover(stage: bounds, title: proxy[title])
                        .allowsHitTesting(false)
                    // With only one of speed and karaoke shown, karaoke sits beside the title instead.
                    if showsSpeed, karaoke != .never {
                        Color.clear
                            .frame(width: bounds.width, height: bounds.height)
                            .allowsHitTesting(false)
                            .overlay(alignment: .bottomTrailing) {
                                KaraokeControl(player: model.player, lyricsVisible: model.lyrics.visible)
                                    .padding(.bottom, 6)
                            }
                            .position(x: bounds.midX, y: bounds.midY)
                    }
                }
            }
        }
    }

    private func cover(stage: CGRect, title: CGRect) -> some View {
        let thumbnail = NowPlaying.thumbnail
        let side = max(thumbnail, min(stage.width, stage.height - 24, 430))
        let small = model.lyrics.visible
        return NowPlayingArtwork(cover: model.albumCover, isPlaying: model.isPlaying)
            .frame(width: side, height: side)
            .scaleEffect(small ? thumbnail / side : 1)
            .position(x: small ? title.minX + thumbnail / 2 : stage.midX,
                      y: small ? title.midY : stage.midY)
            .animation(reduceMotion ? nil : .smooth(duration: 0.46), value: small)
    }
}
