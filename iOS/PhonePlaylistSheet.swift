import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

/// The play queue on iPhone and iPad: tap to play, swipe to remove, Edit to reorder, add files
/// or folders, shuffle and repeat. Same `Playlist` model as the Mac sidebar.
struct PhonePlaylistSheet: View {
    @Bindable var playlist: Playlist
    @State private var isImporting = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if playlist.items.isEmpty {
                    ContentUnavailableView {
                        Label("Empty Playlist", systemImage: "list.bullet")
                    } description: {
                        Text("Add videos or folders to play them one after another.")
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
                        .disabled(item.isMissing)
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
        return HStack(spacing: 10) {
            Image(systemName: isCurrent ? "speaker.wave.2.fill" : "film")
                .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    if item.isMissing {
                        Text("Missing").foregroundStyle(.yellow)
                    } else if let duration = item.duration {
                        Text(Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                            .monospacedDigit()
                    }
                    if item.id == playlist.nextItem?.id { Text("Up Next").foregroundStyle(.tint) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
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
