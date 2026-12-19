import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

/// The playlist beside the video: header with shuffle and repeat, the items, and a filter.
struct PlaylistSidebar: View {
    @AppStorage(Preferences.Key.playlistSidebarPinned) private var isSidebarPinned = false
    @Bindable var playlist: Playlist
    /// Floating over the video (narrow windows) rather than beside it.
    let isFloating: Bool
    @Binding var width: Double
    let onClose: () -> Void
    @Environment(\.undoManager) private var undoManager

    @State private var selection = Set<Playlist.Item.ID>()
    @State private var filter = ""
    @State private var previewURL: URL?
    @State private var nameDraft = ""
    @FocusState private var isNameFocused: Bool
    @FocusState private var isFilterFocused: Bool

    private var visibleItems: [Playlist.Item] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return playlist.items }
        return playlist.items.filter {
            $0.title.localizedStandardContains(query) || $0.url.lastPathComponent.localizedStandardContains(query)
        }
    }

    var body: some View {
        PlayerSidebarContainer(isFloating: isFloating, width: $width) {
            header
        } content: {
            if let folder = playlist.folderNeedingAccess {
                folderAccessRow(folder)
                Divider().opacity(0.5)
            }
            if playlist.items.isEmpty {
                emptyState
            } else {
                list
            }
            Divider().opacity(0.5)
            filterField
        }
        .quickLookPreview($previewURL, in: playlist.items.map(\.url))
        .onAppear { nameDraft = playlist.name ?? "" }
        .onChange(of: playlist.name) { _, name in if !isNameFocused { nameDraft = name ?? "" } }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Untitled Playlist", text: $nameDraft)
                    .textFieldStyle(.plain)
                    .font(.headline)
                    .focused($isNameFocused)
                    .onSubmit { playlist.rename(nameDraft); isNameFocused = false }
                    .onChange(of: isNameFocused) { _, focused in if !focused { playlist.rename(nameDraft) } }
                Spacer(minLength: 4)
                SidebarHeaderButton(playlist.isShuffled ? "Shuffle On" : "Shuffle Off", symbol: "shuffle",
                                    isOn: playlist.isShuffled) { playlist.setShuffled(!playlist.isShuffled) }
                    .disabled(playlist.count < 2)
                SidebarHeaderButton(repeatHelp, symbol: playlist.repeatMode == .one ? "repeat.1" : "repeat",
                                    isOn: playlist.repeatMode != .off) { playlist.cycleRepeat() }
                moreMenu
                SidebarPinButton()
                SidebarCloseButton(action: onClose)
            }
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var repeatHelp: String {
        switch playlist.repeatMode {
        case .off: "Repeat Off"
        case .all: "Repeat All"
        case .one: "Repeat One"
        }
    }

    private var summary: String {
        let count = playlist.count == 1 ? "1 item" : "\(playlist.count) items"
        let remaining = playlist.remainingDuration
        guard remaining > 0 else { return count }
        return "\(count) · \(PlaylistFormat.duration(remaining)) left"
    }

    private var moreMenu: some View {
        Menu {
            Button("Add Files…") {
                (NSApp.delegate as? AppDelegate)?.showAddToPlaylistPanel(for: playlist, in: NSApp.mainWindow)
            }
            Button("Save Playlist…") { PlaylistActions.save(playlist, in: NSApp.mainWindow) }
                .disabled(playlist.count < 2)
            Divider()
            Menu("Sort By") {
                ForEach(Playlist.SortKey.allCases, id: \.self) { key in
                    Button(key.title) { Task { await playlist.sort(by: key) } }
                }
            }
            Divider()
            Button("Remove Watched") { playlist.removeWatched { PlaybackHistoryManager.shared.isWatched($0) } }
            Button("Remove Missing") { playlist.removeMissing() }
                .disabled(!playlist.items.contains { $0.isMissing })
            Button("Clear Playlist") { playlist.clear() }
                .disabled(playlist.count < 2)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }

    // MARK: - List

    private enum ListEntry: Identifiable {
        case folderHeader
        case item(Playlist.Item)

        enum ID: Hashable {
            case folderHeader
            case item(Playlist.Item.ID)
        }

        var id: ID {
            switch self {
            case .folderHeader: .folderHeader
            case .item(let item): .item(item.id)
            }
        }
    }

    private var listEntries: [ListEntry] {
        let visibleItems = self.visibleItems
        var entries: [ListEntry] = []
        entries.reserveCapacity(visibleItems.count + 1)
        var insertedFolderHeader = false
        for item in visibleItems {
            if item.isFromFolder && !insertedFolderHeader {
                entries.append(.folderHeader)
                insertedFolderHeader = true
            }
            entries.append(.item(item))
        }
        return entries
    }

    private func itemOffset(forEntryOffset offset: Int, headerIndex: Int?) -> Int {
        guard let headerIndex, offset > headerIndex else { return offset }
        return offset - 1
    }

    private var list: some View {
        let entries = listEntries
        let nextID = playlist.nextItem?.id
        let headerIndex = entries.firstIndex {
            if case .folderHeader = $0 { return true }
            return false
        }
        return List(selection: $selection) {
            ForEach(entries) { entry in
                switch entry {
                case .folderHeader:
                    Text("Up next from folder")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                        .listRowSeparator(.hidden)
                        .selectionDisabled(true)
                        .moveDisabled(true)
                        .accessibilityAddTraits(.isHeader)
                case .item(let item):
                    PlaylistRow(
                        playlist: playlist,
                        item: item,
                        isCurrent: item.id == playlist.currentID,
                        isPlaying: item.id == playlist.currentID && playlist.isCurrentPlaying,
                        isUpNext: item.id == nextID && item.id != playlist.currentID,
                        historyRevision: playlist.historyRevision
                    )
                    .tag(item.id)
                    .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                    .listRowSeparator(.hidden)
                }
            }
            .onMove(perform: filter.isEmpty ? { source, destination in
                let itemSource = IndexSet(source.compactMap {
                    $0 == headerIndex ? nil : itemOffset(forEntryOffset: $0, headerIndex: headerIndex)
                })
                guard !itemSource.isEmpty else { return }
                let itemDestination = itemOffset(forEntryOffset: destination, headerIndex: headerIndex)
                playlist.move(fromOffsets: itemSource, toOffset: itemDestination)
            } : nil)
            .onInsert(of: [.fileURL]) { index, providers in
                let insertIndex = itemOffset(forEntryOffset: index, headerIndex: headerIndex)
                Task {
                    let urls = await PlaylistDrop.urls(from: providers)
                    for url in urls { BookmarkManager.shared.saveBookmark(for: url) }
                    await playlist.add(urls, at: insertIndex)
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: Playlist.Item.ID.self) { ids in
            contextMenu(for: ids)
        } primaryAction: { ids in
            if let id = ids.first { playlist.play(id) }
        }
        .onDeleteCommand { removeSelection() }
        .onKeyPress(.space) {
            guard let id = selection.first, let item = playlist.itemByID(id) else { return .ignored }
            previewURL = previewURL == nil ? item.url : nil
            return .handled
        }
        .onKeyPress(.return) {
            guard let id = selection.first else { return .ignored }
            playlist.play(id)
            return .handled
        }
        .onChange(of: playlist.currentID) { _, id in
            if let id, selection.count <= 1 { selection = [id] }
        }
        .onAppear { if let id = playlist.currentID { selection = [id] } }
    }

    @ViewBuilder
    private func contextMenu(for ids: Set<Playlist.Item.ID>) -> some View {
        let items = playlist.items.filter { ids.contains($0.id) }
        if items.count == 1, let item = items.first {
            Button("Play") { playlist.play(item.id) }
            Button("Play Next") {
                playlist.remove([item.id])
                playlist.playNext([Playlist.Item(url: item.url, title: item.title, duration: item.duration)])
            }
            .disabled(item.id == playlist.currentID)
            Divider()
        }
        if !items.isEmpty {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url)) }
            Button("Quick Look") { previewURL = items.first?.url }
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects(items.map { $0.url as NSURL })
            }
            Divider()
            let watched = items.allSatisfy { PlaybackHistoryManager.shared.isWatched($0.url) }
            Button(watched ? "Mark as Unwatched" : "Mark as Watched") {
                for item in items { PlaybackHistoryManager.shared.setWatched(!watched, for: item.url) }
                playlist.historyChanged()
            }
            Divider()
            Button(items.count == 1 ? "Remove" : "Remove \(items.count) Items", role: .destructive) {
                playlist.remove(Set(items.map(\.id).filter { $0 != playlist.currentID }))
            }
            .disabled(items.allSatisfy { $0.id == playlist.currentID })
        }
    }

    private func removeSelection() {
        // The playing item stays; remove the rest of the selection.
        playlist.remove(selection.subtracting([playlist.currentID].compactMap { $0 }))
    }

    // MARK: - Other parts

    private func folderAccessRow(_ folder: URL) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "folder.badge.questionmark")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text("Allow VidCore to play other files in “\(folder.lastPathComponent)”")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Allow…") { playlist.requestFolderAccess(in: NSApp.mainWindow) }
                    .controlSize(.small)
            }
            Spacer(minLength: 0)
            Button {
                playlist.folderNeedingAccess = nil
            } label: {
                Image(systemName: "xmark").font(.caption2.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss")
        }
        .padding(10)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("Drop videos here")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .foregroundStyle(.secondary)
            TextField("Filter", text: $filter)
                .textFieldStyle(.plain)
                .focused($isFilterFocused)
            if !filter.isEmpty {
                Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            if playlist.isSidebarVisible && (isFloating != isSidebarPinned) {
                Button("") { isFilterFocused = true }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                    .hidden()
            }
        }
    }
}

/// One playlist row: thumbnail, title, duration and how much has been watched.
private struct PlaylistRow: View {
    let playlist: Playlist
    let item: Playlist.Item
    let isCurrent: Bool
    let isPlaying: Bool
    let isUpNext: Bool
    /// Changes when watched marks change, which history does not publish.
    let historyRevision: Int

    var body: some View {
        HStack(spacing: 8) {
            PlaylistThumbnail(url: item.url, playlist: playlist, itemID: item.id)
                .frame(width: 64, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.45))
                        Image(systemName: isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.callout.weight(isCurrent ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if isUpNext {
                        Spacer(minLength: 0)
                        Text("Up Next")
                            .font(.caption)
                            .foregroundStyle(.tint)
                            .fixedSize()
                    }
                }
                HStack(spacing: 6) {
                    if item.isMissing {
                        Label("Missing", systemImage: "exclamationmark.triangle.fill")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(.yellow)
                    } else if let duration = item.duration {
                        Text(PlaylistFormat.time(duration))
                            .monospacedDigit()
                            .fixedSize()
                    }
                    // Whole badges drop off the end rather than truncate.
                    ViewThatFits(in: .horizontal) {
                        ForEach((0...item.badges.count).reversed(), id: \.self) { shown in
                            PlaylistBadges(badges: Array(item.badges.prefix(shown)))
                        }
                    }
                    Spacer(minLength: 0)
                    WatchedIndicator(url: item.url, duration: item.duration, revision: historyRevision)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .opacity(item.isMissing ? 0.5 : (item.isFromFolder && !isCurrent ? 0.75 : 1))
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .help(item.url.path)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = [item.title]
        if let duration = item.duration { parts.append(PlaylistFormat.duration(duration)) }
        if item.isMissing { parts.append("missing") }
        if isCurrent { parts.append(isPlaying ? "playing" : "paused") }
        return parts.joined(separator: ", ")
    }
}

/// A tick once watched, or a thin bar of how far playback got.
private struct WatchedIndicator: View {
    let url: URL
    let duration: Double?
    let revision: Int

    var body: some View {
        let history = PlaybackHistoryManager.shared
        if history.isWatched(url) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
                .help("Watched")
        } else if let position = history.savedPosition(for: url), let duration, duration > 0 {
            Capsule()
                .fill(.quaternary)
                .frame(width: 36, height: 3)
                .overlay(alignment: .leading) {
                    Capsule().fill(.tint).frame(width: 36 * min(max(position / duration, 0), 1))
                }
                .help("\(PlaylistFormat.time(position)) watched")
        }
    }
}

/// A picture from 10% into the item, made with the app's own decoder so every format works.
private struct PlaylistThumbnail: View {
    let url: URL
    var playlist: Playlist? = nil
    var itemID: Playlist.Item.ID?
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.4))
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: PlaylistLoader.kind(of: url) == .audio ? "music.note" : "film")
                    .foregroundStyle(.tertiary)
            }
        }
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: url) {
            let result = await PlaylistThumbnails.shared.thumbnail(for: url)
            guard !Task.isCancelled else { return }
            image = result.image
            if let playlist, let itemID, let item = playlist.itemByID(itemID) {
                playlist.update(itemID, duration: item.duration == nil ? result.duration : nil, badges: result.badges)
            }
        }
    }
}

/// Makes playlist thumbnails one at a time, so a long list never competes with playback.
@MainActor
final class PlaylistThumbnails {
    struct Result: Sendable {
        var image: CGImage?
        var duration: Double?
        var badges: [String] = []
    }

    static let shared = PlaylistThumbnails()
    private final class Entry {
        let result: Result
        init(_ result: Result) { self.result = result }
    }

    private let cache = NSCache<NSURL, Entry>()
    private var queue: Task<Void, Never>?

    private init() {
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.countLimit = 512
    }

    func thumbnail(for url: URL) async -> Result {
        if let cached = cache.object(forKey: url as NSURL) { return cached.result }
        let previous = queue
        let task = Task<Result, Never> {
            await previous?.value
            guard !Task.isCancelled else { return Result() }
            if let cached = cache.object(forKey: url as NSURL) { return cached.result }
            let result = await Self.make(url)
            if !Task.isCancelled, let image = result.image {
                cache.setObject(Entry(result), forKey: url as NSURL, cost: image.bytesPerRow * image.height)
            }
            return result
        }
        queue = Task { _ = await task.value }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// FFmpeg transfer characteristics: SMPTE ST 2084 (PQ) and ARIB STD-B67 (HLG).
    private nonisolated static let transferPQ = 16, transferHLG = 18

    nonisolated static func badges(for info: VideoInfo) -> [String] {
        var badges: [String] = []
        if max(info.width, info.height) >= 3200 || min(info.width, info.height) >= 2000 { badges.append("4K") }
        if info.isDolbyVision {
            badges.append("Dolby Vision")
        } else if info.colorTransfer == transferPQ {
            badges.append("HDR10")
        } else if info.colorTransfer == transferHLG {
            badges.append("HLG")
        } else if info.isHDR {
            badges.append("HDR")
        }
        if info.audioTracks.contains(where: \.hasJointObjectCoding) { badges.append("Atmos") }
        return badges
    }

    @concurrent private nonisolated static func make(_ url: URL) async -> Result {
        guard PlaylistLoader.kind(of: url) == .video else { return Result() }
        var result = Result()
        await TimelineThumbnails.withThumbnailDecoder(url: url, streamIndex: -1, titleID: nil) { decoder, capture in
            let info = decoder.videoInfo
            result.badges = Self.badges(for: info)
            let duration = info.duration
            result.duration = duration.isFinite && duration > 0 ? duration : nil
            let time = result.duration.map { min($0 * 0.1, 300) } ?? 10
            if let frame = await TimelineThumbnails.thumbnailFrame(decoder, at: time) {
                result.image = capture(frame)
            }
        }
        return result
    }
}

enum PlaylistFormat {
    /// 43:12 or 1:02:05.
    static func time(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0).rounded())
        let hours = total / 3600, minutes = total / 60 % 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }

    /// 4 h 31 min.
    static func duration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
        formatter.unitsStyle = .short
        return formatter.string(from: max(seconds, 60)) ?? ""
    }
}

// MARK: - Drop

enum PlaylistDropZone: Equatable {
    case playNow, add
}

enum PlaylistDrop {
    static func urls(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let url: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
            }
            if let url { urls.append(url) }
        }
        return urls
    }
}

/// Top of the window plays the drop now; the band along the bottom adds it to the playlist.
/// Option-drop always adds.
struct PlaylistWindowDropDelegate: DropDelegate {
    @Binding var zone: PlaylistDropZone?
    let perform: ([URL], PlaylistDropZone) -> Void

    private func zone(for info: DropInfo) -> PlaylistDropZone {
        if NSEvent.modifierFlags.contains(.option) { return .add }
        let height = NSApp.keyWindow?.contentLayoutRect.height ?? 600
        return info.location.y > height * 0.65 ? .add : .playNow
    }

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }

    func dropEntered(info: DropInfo) { zone = zone(for: info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let current = zone(for: info)
        if zone != current { zone = current }
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) { zone = nil }

    func performDrop(info: DropInfo) -> Bool {
        let target = zone(for: info)
        zone = nil
        let providers = info.itemProviders(for: [.fileURL])
        Task { @MainActor in
            let urls = await PlaylistDrop.urls(from: providers)
            if !urls.isEmpty { perform(urls, target) }
        }
        return true
    }
}

/// Shows which drop zone is armed while dragging over the window.
struct PlaylistDropOverlay: View {
    let zone: PlaylistDropZone
    let hasPlaylist: Bool

    var body: some View {
        VStack(spacing: 0) {
            zoneView(.playNow, "Play Now", "play.fill")
                .frame(maxHeight: .infinity)
            zoneView(.add, "Add to Playlist", "text.badge.plus")
                .frame(height: 140)
        }
        .padding(12)
        .allowsHitTesting(false)
        .animation(.snappy, value: zone)
    }

    private func zoneView(_ kind: PlaylistDropZone, _ title: String, _ symbol: String) -> some View {
        let active = zone == kind
        return Label(title, systemImage: symbol)
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .playbackControlBackground(in: Capsule())
            .opacity(active ? 1 : 0.45)
            .scaleEffect(active ? 1 : 0.94)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                    .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear))
            }
    }
}

/// In the last seconds of an item, offers the next one with a countdown.
struct UpNextCard: View {
    let viewModel: PlayerViewModel
    let playlist: Playlist
    @AppStorage(Preferences.Key.showUpNext) private var showUpNext = true
    @State private var dismissedItem: Playlist.Item.ID?

    private static let lead = 10.0
    private static let preparationLead = 20.0

    var body: some View {
        let remaining = viewModel.duration - viewModel.currentTime
        let preparing = remaining > 0 && remaining <= Self.preparationLead && viewModel.duration > 30
        let next = preparing && playlist.repeatMode != .one ? playlist.nextItem : nil
        let shows = showUpNext && next != nil && viewModel.isPlaying && viewModel.duration > 30
            && remaining > 0 && remaining <= Self.lead && dismissedItem != playlist.currentID
            && !viewModel.isTrimming && !viewModel.discMenuActive
        ZStack(alignment: .bottomTrailing) {
            Color.clear
            if shows, let next {
                card(next, progress: remaining / Self.lead)
                    .padding(.trailing, 20)
                    // Sits in the corner, and moves up above the controls while they show.
                    .padding(.bottom, 20 + viewModel.controlsClearance)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: shows)
        .animation(.easeInOut(duration: 0.2), value: viewModel.controlsClearance)
        .onChange(of: playlist.currentID) { dismissedItem = nil }
        // Twenty seconds out, ready the next item (see `PlaylistPreparation`).
        .task(id: next?.id) {
            guard let next, remaining <= Self.preparationLead else { return }
            let start = PlaybackHistoryManager.shared.savedPosition(for: next.url) ?? 0
            if await !PlaylistPreparation.prepare(next.url, at: start), !Task.isCancelled {
                playlist.update(next.id, isMissing: true)
            }
        }
    }

    private func card(_ next: Playlist.Item, progress: Double) -> some View {
        HStack(spacing: 10) {
            PlaylistThumbnail(url: next.url)
                .frame(width: 96, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text("Up Next").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(next.title).font(.callout.weight(.semibold)).lineLimit(2)
                if let duration = next.duration {
                    Text(PlaylistFormat.duration(duration)).font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button {
                        viewModel.nextItem()
                    } label: {
                        Label("Play Now", systemImage: "play.fill")
                            .overlay(alignment: .trailing) { EmptyView() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    ZStack {
                        Circle().stroke(.quaternary, lineWidth: 2)
                        Circle().trim(from: 0, to: progress)
                            .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 14, height: 14)
                }
                .padding(.top, 2)
            }
            Button {
                dismissedItem = playlist.currentID
                playlist.holdsAtEnd = playlist.currentID
            } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Don’t play next")
        }
        .padding(10)
        .frame(width: 320, alignment: .leading)
        .playbackControlBackground(in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct PlaylistBadges: View {
    let badges: [String]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(badges, id: \.self) { badge in
                Text(badge)
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary.opacity(0.6), lineWidth: 0.5))
                    .fixedSize()
            }
        }
    }
}
