import SwiftUI
import VidCoreEngine

struct LyricsMenuItems: View {
    let viewModel: PlayerViewModel
    @AppStorage(LyricsSettingsSection.romaniseKey) private var romanises = false

    private var lyrics: PlaybackLyrics { viewModel.lyrics }
    private var canFetch: Bool {
        viewModel.lyricsTrack != nil && !lyrics.loading && !lyrics.fetching
            && !lyrics.sources.contains { $0.id == .online }
    }

    var body: some View {
        Button(viewModel.showsLyrics ? "Hide Lyrics" : "Show Lyrics") { viewModel.toggleLyrics() }
            .disabled(lyrics.song == nil)
        Toggle("Show Romanised Lyrics", isOn: $romanises)
            .disabled(lyrics.song?.canRomanise != true)

        Divider()

        if lyrics.sources.isEmpty {
            Button("No Lyrics Loaded") {}
                .disabled(true)
        } else {
            ForEach(lyrics.sources) { source in
                Toggle(isOn: Binding(
                    get: { lyrics.selected == source.id },
                    set: { _ in lyrics.show(source.id) }
                )) {
                    Text(verbatim: source.title)
                }
            }
        }

        Divider()

        Button("Open Lyrics File…") { lyrics.picking = true }
        Button("Fetch from LRCLIB") {
            lyrics.manualLookup = UUID()
            // The panel shows the lookup's progress, and other ways to search if it fails.
            showSources()
        }
        .disabled(!canFetch)
        Button("Lyrics Sources…", action: showSources)

        Divider()

        // The same shortcuts adjust subtitles in videos.
        Menu("Lyrics Delay") {
            Button("Delay: \(formatPlaybackDelay(lyrics.delay))") {}
                .disabled(true)
            Divider()
            Button("Delay Lyrics +100 ms") { lyrics.setDelay(lyrics.delay + 0.1) }
                .keyboardShortcut("=", modifiers: [.option, .shift])
                .disabled(!lyrics.canDelay)
            Button("Advance Lyrics -100 ms") { lyrics.setDelay(lyrics.delay - 0.1) }
                .keyboardShortcut("-", modifiers: [.option, .shift])
                .disabled(!lyrics.canDelay)
            Button("Reset Lyrics Delay") { lyrics.setDelay(0) }
                .keyboardShortcut("0", modifiers: [.option, .shift])
                .disabled(lyrics.delay == 0)
        }
    }

    private func showSources() {
        UserDefaults.standard.set(TrackSidebarTab.subtitles.rawValue, forKey: Preferences.Key.audioTrackSidebarTab)
        PlayerWindows.shared.activeContext?.showSidebar(.tracks)
    }
}

extension PlayerViewModel {
    /// Whether lyrics are on screen; a window too short for them shows them as off.
    var showsLyrics: Bool { lyrics.visible && lyrics.heightNeeded == nil }

    func toggleLyrics() {
        if let height = lyrics.heightNeeded {
            lyrics.hidden = false
            growWindow(toContentHeight: height)
        } else {
            lyrics.hidden.toggle()
        }
    }
}
