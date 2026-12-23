import MediaCore
import SwiftUI
import VidCoreEngine

enum PhoneTrackTab: String, CaseIterable, Hashable {
    static let audioFileKey = "audioTrackSidebarTab"

    case video = "Video"
    case audio = "Audio"
    case subtitles = "Subtitles"
}

/// Three-tab track selector: sheet on portrait iPhone/tabletop, floating sidebar on iPad/landscape iPhone.
struct PhoneTrackPanel: View {
    @Bindable var session: PhoneSession
    let isSidebar: Bool
    let onClose: () -> Void
    @AppStorage("trackSidebarTab") private var lastVideoTab = PhoneTrackTab.video
    /// Audio-only files remember their own tab, starting on Audio.
    @AppStorage(PhoneTrackTab.audioFileKey) private var lastAudioTab = PhoneTrackTab.audio

    private var selectedTab: Binding<PhoneTrackTab> {
        session.isAudioOnly ? $lastAudioTab : $lastVideoTab
    }

    var body: some View {
        let content = VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            switch selectedTab.wrappedValue {
            case .video:
                if session.isAudioOnly {
                    ContentUnavailableView("No Video Tracks", systemImage: "film")
                } else {
                    PhoneVideoTab(session: session)
                }
            case .audio:
                PhoneAudioTab(session: session, isSidebar: isSidebar)
            case .subtitles:
                if session.isAudioOnly {
                    LyricsSourcesForm(lyrics: session.lyrics, track: session.lyricsTrack, duration: session.duration)
                } else {
                    PhoneSubtitleTab(session: session, isSidebar: isSidebar, onSearch: openSubtitleSearch)
                }
            }
        }
        .tint(.accentColor)

        if isSidebar {
            content
                .frame(maxHeight: .infinity)
                .scrollContentBackground(.hidden)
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
            Picker("Track Category", selection: selectedTab) {
                ForEach(PhoneTrackTab.allCases, id: \.self) { tab in
                    Text(tab == .subtitles && session.isAudioOnly ? "Lyrics" : tab.rawValue).tag(tab)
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
    let session: PhoneSession

    var body: some View {
        NavigationStack {
            Form {
                VideoTrackFormSections(viewModel: session)
            }
            .containerBackground(.clear, for: .navigation)
            .toolbar(.hidden, for: .navigationBar)
        }
    }
}

private struct PhoneAudioTab: View {
    let session: PhoneSession
    let isSidebar: Bool

    var body: some View {
        Form {
            AudioTrackFormSections(viewModel: session)
        }
    }
}

private struct PhoneSubtitleTab: View {
    let session: PhoneSession
    let isSidebar: Bool
    let onSearch: () -> Void
    @State private var secondary = false

    var body: some View {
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
                SubtitleTrackFormSections(
                    viewModel: session,
                    secondary: secondary,
                    filesFooter: "Files may grant access to only one subtitle file at a time. Use Find Subtitles in Video Folder to load matching subtitles from the video’s folder."
                )
            }
        }
    }
}
