import MediaCore
import Observation
import SwiftUI
import VidCoreEngine

/// Player window's file list (order/current/shuffle/repeat); main-actor, selects via `onSelect`, undoable via
/// window undo manager.
@MainActor
@Observable
final class Playlist {
    struct Item: Identifiable, Hashable {
        let id = UUID()
        var url: URL
        var title: String
        /// Added by "play next file in folder" rather than by the user.
        var isFromFolder = false
        var duration: Double?
        var isMissing = false
        /// Format labels (4K, Dolby Vision, HDR10, HLG, Atmos) from thumbnail.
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

    enum Advance {
        /// Current item ended by itself.
        case finished
        /// Next/Previous commands, media keys or Up Next card.
        case user
    }

    var name: String?
    private(set) var items: [Item] = []
    private(set) var currentID: Item.ID? {
        didSet {
            neighbours = nil
            // "Don't play next" lasts for one playing of an item.
            if currentID != oldValue { holdsAtEnd = nil }
        }
    }
    var repeatMode: RepeatMode = .off {
        didSet { neighbours = nil; onRepeatChange?(repeatMode) }
    }
    private(set) var isShuffled = false {
        didSet { neighbours = nil; onShuffleChange?(isShuffled) }
    }
    /// The folder the list was made from, so iOS can rebuild it for Continue Watching.
    @ObservationIgnored var sourceFolder: URL?
    /// Where the list was last saved, for Save without a panel.
    var fileURL: URL?
    var isSidebarVisible = false {
        didSet {
            if isSidebarVisible != oldValue {
                onSidebarVisibleChange?(isSidebarVisible)
            }
        }
    }
    /// Folder whose siblings join once user grants access.
    var folderNeedingAccess: URL?
    var isCurrentPlaying = false
    /// An item whose end should not move on (its Up Next card was dismissed).
    var holdsAtEnd: Item.ID?
    /// Bumped when watched marks or resume positions change.
    private(set) var historyRevision = 0
    private(set) var notice: Notice?

    struct Notice: Equatable {
        let id = UUID()
        var symbol: String
        var title: String
        var detail: String?
    }

    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored var onSelect: ((Item) -> Void)?
    /// Asked before leaving current item (e.g. keep unsaved edits).
    @ObservationIgnored var mayLeaveCurrent: ((Advance) -> Bool)?
    /// Hand-picked audio/subtitle choices applied to following items.
    @ObservationIgnored var carriedTracks = CarriedTracks()
    @ObservationIgnored var onRepeatChange: ((RepeatMode) -> Void)?
    @ObservationIgnored var onShuffleChange: ((Bool) -> Void)?
    @ObservationIgnored var onSidebarVisibleChange: ((Bool) -> Void)?
    /// Security-scoped folders/playlist files held while items may play.
    @ObservationIgnored private var accessedScopes: [URL] = []
    @ObservationIgnored private var shuffleOrder: [Item.ID] = []
    /// Item last reported by `noteOpened`, playing until another opens (iOS).
    @ObservationIgnored private var openedID: Item.ID?
    /// Item chosen early to start shuffled Repeat All's next pass (so Up Next can name it).
    @ObservationIgnored private var nextPassStart: Item.ID?
    /// Predecessor when current item is removed as it plays, so playback continues from its old place.
    @ObservationIgnored private var removedCurrentPredecessor: Item.ID?
    @ObservationIgnored var scannedFolders = Set<URL>()

    init() {}

    deinit {
        for url in accessedScopes { url.stopAccessingSecurityScopedResource() }
    }

    // MARK: - State

    var current: Item? { items.first { $0.id == currentID } }
    var currentIndex: Int? { items.firstIndex { $0.id == currentID } }
    var count: Int { items.count }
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

    func item(after id: Item.ID?, wrapping: Bool) -> Item? {
        let order = playOrder.filter { id == $0 || !(itemByID($0)?.isMissing ?? true) }
        guard let first = order.first else { return nil }
        guard let id else { return itemByID(first) }
        let isListed = order.contains(id)
        guard let place = isListed ? id : removedCurrentPredecessor else { return itemByID(first) }
        // The predecessor itself may be missing, so look for it in the full order.
        let following = playOrder.drop { $0 != place }.dropFirst()
        if let next = following.first(where: { !(itemByID($0)?.isMissing ?? true) }) { return itemByID(next) }
        guard wrapping, !isListed || order.count > 1 else { return nil }
        return itemByID(isShuffled ? startOfNextPass(in: order, after: id) : first)
    }

    /// Random next-pass starter other than `id`; stable until order changes.
    private func startOfNextPass(in order: [Item.ID], after id: Item.ID) -> Item.ID {
        if let nextPassStart, nextPassStart != id, order.contains(nextPassStart) { return nextPassStart }
        let start = order.filter { $0 != id }.randomElement() ?? order[0]
        nextPassStart = start
        return start
    }

    func item(before id: Item.ID?, wrapping: Bool) -> Item? {
        let order = playOrder.filter { id == $0 || !(itemByID($0)?.isMissing ?? true) }
        guard let id else { return nil }
        guard let index = order.firstIndex(of: id) else {
            guard let place = removedCurrentPredecessor.flatMap({ playOrder.firstIndex(of: $0) }) else { return nil }
            return playOrder[...place].last { !(itemByID($0)?.isMissing ?? true) }.flatMap(itemByID)
        }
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

    /// Remaining duration of current/later items with known duration (total when no current).
    var remainingDuration: Double {
        guard let index = currentIndex else { return items.compactMap(\.duration).reduce(0, +) }
        return items[index...].compactMap(\.duration).reduce(0, +)
    }

    func contains(_ url: URL) -> Bool {
        let url = url.standardizedFileURL
        return items.contains { $0.url == url }
    }

    func itemByID(_ id: Item.ID) -> Item? { indices[id].map { items[$0] } }

    // MARK: - Playing

    /// Loads `id`; false if current item refuses leaving.
    @discardableResult
    func play(_ id: Item.ID, reason: Advance = .user) -> Bool {
        guard let item = itemByID(id) else { return false }
        if !(mayLeaveCurrent?(reason) ?? true) { return false }
        currentID = id
        onSelect?(item)
        return true
    }

    /// Moves to next item; false at list end.
    @discardableResult
    func advance(_ reason: Advance) -> Bool {
        if reason == .finished, holdsAtEnd == currentID, currentID != nil {
            holdsAtEnd = nil
            return false
        }
        let startsNewPass = isShuffled && item(after: currentID, wrapping: false) == nil
        guard let next = item(after: currentID, wrapping: repeatMode == .all),
              play(next.id, reason: reason) else { return false }
        // Each pass has its own order, beginning with the item now playing so none is skipped.
        if startsNewPass { reshuffle(keeping: currentID) }
        return true
    }

    /// Goes back an item; caller restarts current instead when well under way.
    @discardableResult
    func goBack() -> Bool {
        guard let previous = previousItem else { return false }
        play(previous.id)
        return true
    }

    func update(_ id: Item.ID, duration: Double? = nil, isMissing: Bool? = nil, badges: [String]? = nil) {
        guard let index = indices[id] else { return }
        if let badges, badges != items[index].badges { items[index].badges = badges }
        if let duration, duration.isFinite, duration > 0 { items[index].duration = duration }
        if let isMissing { neighbours = nil; items[index].isMissing = isMissing }
    }

    func historyChanged() { historyRevision += 1 }

    /// Follows externally opened file (iOS documents): selects existing item or resets to it; duplicate keeps
    /// chosen copy.
    func noteOpened(_ url: URL) {
        let url = url.standardizedFileURL
        defer { openedID = currentID }
        guard current?.url != url else { return }
        if let item = items.first(where: { $0.url == url }) {
            currentID = item.id
        } else {
            reset([Item(url: url)])
        }
    }

    /// Returns to still-open item after cancelled selection (iOS asks once choice is made).
    func selectionCancelled() {
        if let openedID { currentID = openedID }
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

    var loopsCurrentItem: Bool {
        repeatMode == .one || (repeatMode == .all && count <= 1 && (items.isEmpty || current != nil))
    }

    /// Sets repeat/shuffle without notice, for restored or newly opened lists.
    func restoreModes(repeat mode: RepeatMode, shuffled: Bool) {
        repeatMode = mode
        isShuffled = shuffled
        if shuffled { reshuffle(keeping: currentID) }
    }

    private func reshuffle(keeping first: Item.ID?) {
        let ids = items.map(\.id)
        let order = PlaylistOrder.shuffled(count: ids.count, startingWith: first.flatMap { ids.firstIndex(of: $0) })
        shuffleOrder = order.map { ids[$0] }
        nextPassStart = nil
        neighbours = nil
    }

    // MARK: - Editing

    /// Replaces the list without an undo step (opening files, restoring a window).
    func reset(_ newItems: [Item], current: Item.ID? = nil, name: String? = nil) {
        items = newItems
        reindex()
        self.name = name
        sourceFolder = nil
        fileURL = nil
        folderNeedingAccess = nil
        openedID = nil
        carriedTracks = CarriedTracks()
        // Undoing an edit of the old list would bring it back.
        undoManager?.removeAllActions(withTarget: self)
        currentID = current ?? newItems.first?.id
        scannedFolders.removeAll()
        if isShuffled { reshuffle(keeping: currentID) }
    }

    /// Replaces list with opened playlist; returns item at `start` if listed else first, without loading.
    @discardableResult
    func replace(with expanded: PlaylistLoader.Expanded, startingAt start: URL? = nil) -> Item? {
        let items = expanded.entries.map { Item(url: $0.location, title: $0.title, duration: $0.duration) }
        let start = start?.standardizedFileURL
        guard let item = items.first(where: { $0.url == start }) ?? items.first else { return nil }
        for url in expanded.scopedURLs { holdAccess(to: url) }
        reset(items, current: item.id, name: expanded.name)
        fileURL = expanded.playlistFile
        return item
    }

    /// Inserts items at `index` as one undoable edit; nil appends.
    func insert(_ newItems: [Item], at index: Int? = nil, actionName: String = "Add to Playlist") {
        guard !newItems.isEmpty else { return }
        edit(actionName) { items in
            let position = min(max(index ?? items.count, 0), items.count)
            items.insert(contentsOf: newItems, at: position)
        }
    }

    func playNext(_ newItems: [Item]) {
        let index = currentIndex ?? removedCurrentPredecessor.flatMap { indices[$0] } ?? -1
        insert(newItems, at: index + 1, actionName: "Play Next")
        guard isShuffled else { return }
        // Shuffle places new items at random; these were asked for next.
        let ids = newItems.map(\.id)
        shuffleOrder.removeAll { ids.contains($0) }
        let place = current?.id ?? removedCurrentPredecessor
        let position = place.flatMap { shuffleOrder.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        shuffleOrder.insert(contentsOf: ids, at: position)
        neighbours = nil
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

    /// Applies undoable edit; touched folder-added items become ordinary, so reordered folder lists stick.
    private func edit(_ actionName: String, _ change: (inout [Item]) -> Void) {
        let before = items
        var after = items
        change(&after)
        for index in after.indices { after[index].isFromFolder = false }
        apply(after, previous: before, actionName: actionName)
    }

    private func apply(_ newItems: [Item], previous: [Item], actionName: String) {
        let oldOrder = playOrder
        items = newItems
        reindex()
        if let currentID, indices[currentID] == nil {
            let place = oldOrder.contains(currentID) ? currentID : removedCurrentPredecessor
            let before = place.flatMap { oldOrder.firstIndex(of: $0) }.map { oldOrder[...$0] } ?? []
            removedCurrentPredecessor = before.last { indices[$0] != nil }
        }
        if isShuffled {
            let ids = Set(newItems.map(\.id))
            shuffleOrder = shuffleOrder.filter { ids.contains($0) }
            // New items join the rest of the shuffle at random places after the current one.
            let place = current?.id ?? removedCurrentPredecessor
            let start = (place.flatMap { shuffleOrder.firstIndex(of: $0) } ?? -1) + 1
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

    /// Adds folder siblings after current item without undo.
    func appendFolderItems(_ urls: [URL]) {
        let known = Set(items.map(\.url))
        let fresh = urls.filter { !known.contains($0.standardizedFileURL) }
        guard !fresh.isEmpty else { return }
        items.append(contentsOf: fresh.map { Item(url: $0, isFromFolder: true) })
        reindex()
        if isShuffled { reshuffle(keeping: currentID) }
    }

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

    @MainActor
    func apply(to player: MediaPlayer) async {
        if let audio,
           let index = Self.match(audio, in: player.audioTracks, language: \.language, title: \.title),
           index != player.selectedAudioTrackIndex {
            await player.selectAudioTrack(at: index)
        }
        switch subtitle {
        case .none:
            break
        case .some(.none):
            if player.selectedSubtitleTrackIndex != -1 { await player.selectSubtitleTrack(at: -1) }
        case .some(.some(let choice)):
            if let index = Self.match(choice, in: player.subtitleTracks, language: \.language, title: \.title),
               index != player.selectedSubtitleTrackIndex {
                await player.selectSubtitleTrack(at: index)
            }
        }
    }

    /// Matching track index: same language/title, else same language.
    static func match<T>(_ choice: Choice, in tracks: [T], language: (T) -> String?, title: (T) -> String?) -> Int? {
        let lang = choice.language?.lowercased()
        if let exact = tracks.firstIndex(where: { language($0)?.lowercased() == lang && title($0) == choice.title }) {
            return exact
        }
        guard lang != nil else { return nil }
        return tracks.firstIndex { language($0)?.lowercased() == lang }
    }
}
