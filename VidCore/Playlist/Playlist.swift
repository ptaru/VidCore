import MediaCore
import Observation
import SwiftUI
import VidCoreEngine

/// A player window's list of files: order, current item, shuffle and repeat.
///
/// Main-actor isolated. It decides what plays next; the window loads the item it selects
/// through `onSelect`. List edits register undo steps on the window's undo manager.
@MainActor
@Observable
final class Playlist {
    struct Item: Identifiable, Hashable {
        let id = UUID()
        var url: URL
        var title: String
        /// Added by "play next file in folder" rather than by the user.
        var isFromFolder = false
        /// Duration once known (from a playlist file or from playing it).
        var duration: Double?
        /// Set when the file could not be opened.
        var isMissing = false
        /// Short format labels (4K, Dolby Vision, HDR10, HLG, Atmos), read with the thumbnail.
        var badges: [String] = []
        let added = Date()

        init(url: URL, title: String? = nil, duration: Double? = nil, isFromFolder: Bool = false) {
            self.url = url.standardizedFileURL
            self.title = title ?? PlaylistOrder.displayTitle(forFileName: url.lastPathComponent)
            self.duration = duration
            self.isFromFolder = isFromFolder
        }
    }

    enum RepeatMode: String, CaseIterable {
        case off, all, one

        var next: RepeatMode {
            switch self {
            case .off: .all
            case .all: .one
            case .one: .off
            }
        }
    }

    enum SortKey: CaseIterable {
        case name, dateAdded, dateModified, duration, size

        var title: String {
            switch self {
            case .name: "Name"
            case .dateAdded: "Date Added"
            case .dateModified: "Date Modified"
            case .duration: "Duration"
            case .size: "Size"
            }
        }
    }

    /// Why the window is moving to another item.
    enum Advance {
        /// The current item ended by itself.
        case finished
        /// Next / Previous commands, media keys or the Up Next card.
        case user
    }

    var name: String?
    private(set) var items: [Item] = []
    private(set) var currentID: Item.ID? { didSet { neighbours = nil } }
    var repeatMode: RepeatMode = .off {
        didSet { neighbours = nil; onRepeatChange?(repeatMode) }
    }
    private(set) var isShuffled = false { didSet { neighbours = nil } }
    /// Where the list was last saved, for Save without a panel.
    var fileURL: URL?
    var isSidebarVisible = false {
        didSet {
            if isSidebarVisible != oldValue {
                onSidebarVisibleChange?(isSidebarVisible)
            }
        }
    }
    /// Folder whose siblings could be added once the user grants access to it.
    var folderNeedingAccess: URL?
    /// Whether the current item is playing, for the sidebar's indicator.
    var isCurrentPlaying = false
    /// An item whose end should not move on (its Up Next card was dismissed).
    var holdsAtEnd: Item.ID?
    /// Bumped when watched marks or resume positions change.
    private(set) var historyRevision = 0
    /// A short message for the window's glass notice stack.
    private(set) var notice: Notice?

    struct Notice: Equatable {
        let id = UUID()
        var symbol: String
        var title: String
        var detail: String?
    }

    @ObservationIgnored weak var undoManager: UndoManager?
    /// Called to load an item in the window.
    @ObservationIgnored var onSelect: ((Item) -> Void)?
    /// Asked before leaving the current item, such as to keep unsaved edits.
    @ObservationIgnored var mayLeaveCurrent: ((Advance) -> Bool)?
    /// Audio and subtitle choices made by hand, applied to the items that follow.
    @ObservationIgnored var carriedTracks = CarriedTracks()
    @ObservationIgnored var onRepeatChange: ((RepeatMode) -> Void)?
    @ObservationIgnored var onSidebarVisibleChange: ((Bool) -> Void)?
    /// Security-scoped folders and playlist files held while their items may play.
    @ObservationIgnored private var accessedScopes: [URL] = []
    @ObservationIgnored private var shuffleOrder: [Item.ID] = []
    @ObservationIgnored private var lastShuffledEnd: Item.ID?
    /// Folders already looked at for siblings.
    @ObservationIgnored var scannedFolders = Set<URL>()

    init() {}

    deinit {
        for url in accessedScopes { url.stopAccessingSecurityScopedResource() }
    }

    // MARK: - State

    var current: Item? { items.first { $0.id == currentID } }
    var currentIndex: Int? { items.firstIndex { $0.id == currentID } }
    var count: Int { items.count }
    /// Whether the window shows playlist controls: more than one item, or the sidebar open.
    var isActive: Bool { items.count > 1 || isSidebarVisible }
    var userItemCount: Int { items.filter { !$0.isFromFolder }.count }

    @ObservationIgnored private var indices: [Item.ID: Int] = [:]
    @ObservationIgnored private var neighbours: (next: Item.ID?, previous: Item.ID?)?

    private func reindex() {
        indices = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
        neighbours = nil
    }

    private var playOrder: [Item.ID] {
        isShuffled ? shuffleOrder : items.map(\.id)
    }

    /// The item that plays after the current one, honouring shuffle and repeat-all.
    func item(after id: Item.ID?, wrapping: Bool) -> Item? {
        let order = playOrder.filter { id == $0 || !(itemByID($0)?.isMissing ?? true) }
        guard !order.isEmpty else { return nil }
        guard let id, let index = order.firstIndex(of: id) else { return itemByID(order[0]) }
        if index + 1 < order.count { return itemByID(order[index + 1]) }
        guard wrapping, order.count > 1 else { return nil }
        return itemByID(order[0])
    }

    func item(before id: Item.ID?, wrapping: Bool) -> Item? {
        let order = playOrder.filter { id == $0 || !(itemByID($0)?.isMissing ?? true) }
        guard let id, let index = order.firstIndex(of: id) else { return nil }
        if index > 0 { return itemByID(order[index - 1]) }
        guard wrapping, order.count > 1 else { return nil }
        return itemByID(order[order.count - 1])
    }

    private func neighbour(forward: Bool) -> Item? {
        // Observe inputs even on a cache hit. Metadata changes retain the same neighbour IDs.
        let id = currentID
        let wrap = repeatMode == .all
        _ = (items, isShuffled)
        if neighbours == nil {
            neighbours = (item(after: id, wrapping: wrap)?.id, item(before: id, wrapping: wrap)?.id)
        }
        return (forward ? neighbours?.next : neighbours?.previous).flatMap(itemByID)
    }

    var nextItem: Item? { neighbour(forward: true) }
    var previousItem: Item? { neighbour(forward: false) }
    var hasNext: Bool { nextItem != nil }
    var hasPrevious: Bool { previousItem != nil }

    /// Total and remaining time of items whose duration is known.
    var remainingDuration: Double {
        guard let index = currentIndex else { return items.compactMap(\.duration).reduce(0, +) }
        return items[index...].compactMap(\.duration).reduce(0, +)
    }

    func itemByID(_ id: Item.ID) -> Item? { indices[id].map { items[$0] } }

    // MARK: - Playing

    /// Makes `id` current and loads it; returns false when the current item may not be left.
    @discardableResult
    func play(_ id: Item.ID, reason: Advance = .user) -> Bool {
        guard let item = itemByID(id) else { return false }
        if !(mayLeaveCurrent?(reason) ?? true) { return false }
        currentID = id
        onSelect?(item)
        return true
    }

    /// Moves on after the current item; returns false at the end of the list.
    @discardableResult
    func advance(_ reason: Advance) -> Bool {
        if reason == .finished, holdsAtEnd == currentID, currentID != nil {
            holdsAtEnd = nil
            return false
        }
        if reason == .finished, repeatMode == .all, isShuffled, item(after: currentID, wrapping: false) == nil {
            reshuffle(keeping: nil)
        }
        guard let next = item(after: currentID, wrapping: repeatMode == .all) else { return false }
        return play(next.id, reason: reason)
    }

    /// Goes back an item; the caller restarts the current item instead when it is well under way.
    @discardableResult
    func goBack() -> Bool {
        guard let previous = previousItem else { return false }
        play(previous.id)
        return true
    }

    /// Notes facts learnt from playing an item.
    func update(_ id: Item.ID, duration: Double? = nil, isMissing: Bool? = nil, badges: [String]? = nil) {
        guard let index = indices[id] else { return }
        if let badges, badges != items[index].badges { items[index].badges = badges }
        if let duration, duration.isFinite, duration > 0 { items[index].duration = duration }
        if let isMissing { neighbours = nil; items[index].isMissing = isMissing }
    }

    func historyChanged() { historyRevision += 1 }

    /// Follows a file opened outside the list (iOS opens each file as its own document): marks
    /// its item current, or starts a new list with it.
    func noteOpened(_ url: URL) {
        let url = url.standardizedFileURL
        if let item = items.first(where: { $0.url == url }) {
            currentID = item.id
        } else {
            reset([Item(url: url)])
        }
    }

    func setShuffled(_ shuffled: Bool) {
        guard shuffled != isShuffled else { return }
        isShuffled = shuffled
        if shuffled { reshuffle(keeping: currentID) }
        show(shuffled ? "shuffle" : "arrow.right", shuffled ? "Shuffle On" : "Shuffle Off")
    }

    func cycleRepeat() {
        repeatMode = repeatMode.next
        switch repeatMode {
        case .off: show("repeat", "Repeat Off")
        case .all: show("repeat", "Repeat All")
        case .one: show("repeat.1", "Repeat One")
        }
    }

    /// Sets repeat and shuffle without a notice, for a restored window.
    func restoreModes(repeat mode: RepeatMode, shuffled: Bool) {
        repeatMode = mode
        isShuffled = shuffled
        if shuffled { reshuffle(keeping: currentID) }
    }

    private func reshuffle(keeping first: Item.ID?) {
        let ids = items.map(\.id)
        let previous = lastShuffledEnd.flatMap { ids.firstIndex(of: $0) }
        let order = PlaylistOrder.shuffled(
            count: ids.count, startingWith: first.flatMap { ids.firstIndex(of: $0) }, avoidingFirst: previous)
        shuffleOrder = order.map { ids[$0] }
        neighbours = nil
        lastShuffledEnd = shuffleOrder.last
    }

    // MARK: - Editing

    /// Replaces the list without an undo step (opening files, restoring a window).
    func reset(_ newItems: [Item], current: Item.ID? = nil, name: String? = nil) {
        items = newItems
        reindex()
        self.name = name
        currentID = current ?? newItems.first?.id
        scannedFolders.removeAll()
        if isShuffled { reshuffle(keeping: currentID) }
    }

    /// Inserts items after the current one ("Play Next") or at `index`; nil appends.
    func insert(_ newItems: [Item], at index: Int? = nil, actionName: String = "Add to Playlist") {
        guard !newItems.isEmpty else { return }
        edit(actionName) { items in
            let position = min(max(index ?? items.count, 0), items.count)
            items.insert(contentsOf: newItems, at: position)
        }
    }

    func playNext(_ newItems: [Item]) {
        insert(newItems, at: (currentIndex ?? -1) + 1, actionName: "Play Next")
    }

    func remove(_ ids: Set<Item.ID>) {
        guard !ids.isEmpty else { return }
        edit(ids.count == 1 ? "Remove Item" : "Remove Items") { items in
            items.removeAll { ids.contains($0.id) }
        }
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        edit("Move") { items in items.move(fromOffsets: source, toOffset: destination) }
    }

    func move(_ ids: [Item.ID], to destination: Int) {
        edit("Move") { items in
            let moving = ids.compactMap(itemByID)
            let before = items[..<min(destination, items.count)].filter { ids.contains($0.id) }.count
            items.removeAll { ids.contains($0.id) }
            items.insert(contentsOf: moving, at: min(max(destination - before, 0), items.count))
        }
    }

    @ObservationIgnored private var sortRequest = UUID()

    func sort(by key: SortKey) async {
        let request = UUID()
        sortRequest = request
        let snapshot = items
        let order = await Self.sortedIDs(snapshot, by: key)
        guard !Task.isCancelled, request == sortRequest, items.map(\.id) == snapshot.map(\.id) else { return }
        let sorted = order.compactMap(itemByID)
        edit("Sort") { $0 = sorted }
    }

    @concurrent private static func sortedIDs(_ items: [Item], by key: SortKey) async -> [Item.ID] {
        let values = items.map { item -> URLResourceValues? in
            switch key {
            case .dateModified: return try? item.url.resourceValues(forKeys: [.contentModificationDateKey])
            case .size: return try? item.url.resourceValues(forKeys: [.fileSizeKey])
            default: return nil
            }
        }
        return zip(items, values).sorted { a, b in
            switch key {
            case .name: return PlaylistOrder.naturalPrecedes(a.0.url, b.0.url)
            case .dateAdded: return a.0.added < b.0.added
            case .dateModified:
                return (a.1?.contentModificationDate ?? .distantPast) < (b.1?.contentModificationDate ?? .distantPast)
            case .duration: return (a.0.duration ?? .infinity) < (b.0.duration ?? .infinity)
            case .size: return (a.1?.fileSize ?? 0) < (b.1?.fileSize ?? 0)
            }
        }.map { $0.0.id }
    }

    func removeWatched(isWatched: (URL) -> Bool) {
        let ids = Set(items.filter { $0.id != currentID && isWatched($0.url) }.map(\.id))
        guard !ids.isEmpty else { return }
        edit("Remove Watched") { items in items.removeAll { ids.contains($0.id) } }
    }

    func removeMissing() {
        let ids = Set(items.filter { $0.isMissing && $0.id != currentID }.map(\.id))
        guard !ids.isEmpty else { return }
        edit("Remove Missing") { items in items.removeAll { ids.contains($0.id) } }
    }

    /// Removes everything but the playing item.
    func clear() {
        edit("Clear Playlist") { [currentID] items in items.removeAll { $0.id != currentID } }
    }

    func rename(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let old = name
        guard trimmed != (old ?? "") else { return }
        name = trimmed.isEmpty ? nil : trimmed
        undoManager?.registerUndo(withTarget: self) { playlist in
            MainActor.assumeIsolated { playlist.rename(old ?? "") }
        }
        undoManager?.setActionName("Rename Playlist")
    }

    /// Applies a list edit as one undoable step. Folder-added items the user has touched become
    /// ordinary items, so a reordered folder list is kept.
    private func edit(_ actionName: String, _ change: (inout [Item]) -> Void) {
        let before = items
        var after = items
        change(&after)
        for index in after.indices { after[index].isFromFolder = false }
        apply(after, previous: before, actionName: actionName)
    }

    private func apply(_ newItems: [Item], previous: [Item], actionName: String) {
        items = newItems
        reindex()
        if isShuffled {
            let ids = Set(newItems.map(\.id))
            shuffleOrder = shuffleOrder.filter { ids.contains($0) }
            // New items join the rest of the shuffle at random places after the current one.
            let start = (currentID.flatMap { shuffleOrder.firstIndex(of: $0) } ?? -1) + 1
            let existing = Set(shuffleOrder)
            for id in newItems.map(\.id) where !existing.contains(id) {
                shuffleOrder.insert(id, at: Int.random(in: start...shuffleOrder.count))
            }
        }
        undoManager?.registerUndo(withTarget: self) { playlist in
            MainActor.assumeIsolated { playlist.apply(previous, previous: newItems, actionName: actionName) }
        }
        undoManager?.setActionName(actionName)
    }

    /// Adds folder siblings after the current item without an undo step.
    func appendFolderItems(_ urls: [URL]) {
        let known = Set(items.map(\.url))
        let fresh = urls.filter { !known.contains($0.standardizedFileURL) }
        guard !fresh.isEmpty else { return }
        items.append(contentsOf: fresh.map { Item(url: $0, isFromFolder: true) })
        reindex()
        if isShuffled { reshuffle(keeping: currentID) }
    }

    /// Expands and adds files, folders or playlist files after the list or at `index`.
    func add(_ urls: [URL], playNext: Bool = false, at index: Int? = nil) async {
        let expanded = await PlaylistLoader.expanding(urls)
        for url in expanded.scopedURLs { holdAccess(to: url) }
        let new = expanded.entries.map { Item(url: $0.location, title: $0.title, duration: $0.duration) }
        guard !new.isEmpty else {
            show("exclamationmark.triangle.fill", "Nothing to add", detail: "No video or audio files VidCore can open.")
            return
        }
        if playNext { self.playNext(new) } else { insert(new, at: index) }
        // An empty window (New Playlist) starts with the first item added.
        if currentID == nil, let first = new.first {
            play(first.id, reason: .user)
            return
        }
        show("text.badge.plus", new.count == 1 ? "Added “\(new[0].title)”" : "Added \(new.count) items")
    }

    /// The list as a playlist file, titles and durations included.
    func document() -> PlaylistDocument {
        PlaylistDocument(name: name, entries: items.map {
            PlaylistEntry(location: $0.url, title: $0.title, duration: $0.duration)
        })
    }

    // MARK: - Notices

    func show(_ symbol: String, _ title: String, detail: String? = nil) {
        let notice = Notice(symbol: symbol, title: title, detail: detail)
        self.notice = notice
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if self?.notice?.id == notice.id { self?.notice = nil }
        }
    }

    func dismissNotice() { notice = nil }

    // MARK: - Access

    /// Keeps a security-scoped URL open for the life of the playlist.
    func holdAccess(to url: URL) {
        guard !accessedScopes.contains(url), url.startAccessingSecurityScopedResource() else { return }
        accessedScopes.append(url)
    }
}

/// Track choices the user made by hand in one item, matched by language and title in the next.
struct CarriedTracks {
    struct Choice: Equatable {
        var language: String?
        var title: String?
    }

    var audio: Choice?
    /// `.some(nil)` turns subtitles off.
    var subtitle: Choice??

    /// The index of the track matching `choice`: same language and title, else same language.
    static func match<T>(_ choice: Choice, in tracks: [T], language: (T) -> String?, title: (T) -> String?) -> Int? {
        let lang = choice.language?.lowercased()
        if let exact = tracks.firstIndex(where: { language($0)?.lowercased() == lang && title($0) == choice.title }) {
            return exact
        }
        guard lang != nil else { return nil }
        return tracks.firstIndex { language($0)?.lowercased() == lang }
    }
}
