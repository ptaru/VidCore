import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

/// Play queue; same `Playlist` model as the Mac sidebar.
struct PhonePlaylistSheet: View {
    @Bindable var playlist: Playlist
    var isPlaying = false
    @State private var isImporting = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if playlist.items.isEmpty {
                    ContentUnavailableView {
                        Label("Empty Playlist", systemImage: "list.bullet")
                    } description: {
                        Text("Add audio files, videos or folders to play them one after another.")
                    } actions: {
                        Button("Add Files…") { isImporting = true }
                    }
                } else {
                    list
                }
            }
            .navigationTitle(playlist.name ?? "Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if playlist.count > 1 { EditButton() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        playlist.setShuffled(!playlist.isShuffled)
                    } label: {
                        Label(playlist.isShuffled ? "Shuffle On" : "Shuffle Off", systemImage: "shuffle")
                            .symbolVariant(playlist.isShuffled ? .circle.fill : .none)
                    }
                    Button {
                        playlist.cycleRepeat()
                    } label: {
                        Label(repeatTitle, systemImage: playlist.repeatMode == .one ? "repeat.1" : "repeat")
                            .symbolVariant(playlist.repeatMode == .off ? .none : .circle.fill)
                    }
                    Button { isImporting = true } label: { Label("Add Files", systemImage: "plus") }
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(isPresented: $isImporting,
                          allowedContentTypes: [.movie, .audio, .folder, .m3uPlaylist],
                          allowsMultipleSelection: true) { result in
                guard let urls = try? result.get(), !urls.isEmpty else { return }
                for url in urls {
                    playlist.holdAccess(to: url)
                    BookmarkManager.shared.saveBookmark(for: url)
                }
                Task { await playlist.add(urls) }
            }
        }
    }

    private var repeatTitle: String {
        switch playlist.repeatMode {
        case .off: "Repeat Off"
        case .all: "Repeat All"
        case .one: "Repeat One"
        }
    }

    private var list: some View {
        List {
            Section {
                ForEach(playlist.items) { item in
                    Button { _ = playlist.play(item.id) } label: { row(item) }
                }
                .onDelete { offsets in
                    playlist.remove(Set(offsets.map { playlist.items[$0].id }))
                }
                .onMove { playlist.move(fromOffsets: $0, toOffset: $1) }
            } footer: {
                Text(summary)
            }
        }
    }

    private func row(_ item: Playlist.Item) -> some View {
        let isCurrent = item.id == playlist.currentID
        return HStack(spacing: 12) {
            PlaylistThumbnail(url: item.url, playlist: playlist, itemID: item.id)
                .frame(width: PlaylistLoader.kind(of: item.url) == .audio ? 44 : 78, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.45))
                        Image(systemName: isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.body.weight(isCurrent ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.id == playlist.nextItem?.id {
                        Spacer(minLength: 0)
                        Text("Up Next").font(.caption).foregroundStyle(.tint).fixedSize()
                    }
                }
                HStack(spacing: 6) {
                    if item.isMissing {
                        Label("Missing", systemImage: "exclamationmark.triangle.fill")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(.yellow)
                    } else if let duration = item.duration {
                        Text(PlaylistFormat.time(duration)).monospacedDigit().fixedSize()
                    }
                    // Whole badges drop off the end rather than truncate.
                    ViewThatFits(in: .horizontal) {
                        ForEach((0...item.badges.count).reversed(), id: \.self) { shown in
                            PlaylistBadges(badges: Array(item.badges.prefix(shown)))
                        }
                    }
                    Spacer(minLength: 0)
                    if let position = PhonePlaybackHistory.shared.savedPosition(for: item.url),
                       let duration = item.duration, duration > 0 {
                        Capsule()
                            .fill(.quaternary)
                            .frame(width: 36, height: 3)
                            .overlay(alignment: .leading) {
                                Capsule().fill(.tint).frame(width: 36 * min(max(position / duration, 0), 1))
                            }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .opacity(item.isMissing ? 0.5 : (item.isFromFolder && !isCurrent ? 0.75 : 1))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private var summary: String {
        let count = playlist.count == 1 ? "1 item" : "\(playlist.count) items"
        let total = playlist.items.compactMap(\.duration).reduce(0, +)
        guard total > 0 else { return count }
        return count + " · " + Duration.seconds(total).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}
