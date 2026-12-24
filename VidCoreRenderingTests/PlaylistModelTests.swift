@testable import VidCore
import MediaCore
import SwiftUI
import XCTest

@MainActor
final class PlaylistModelTests: XCTestCase {
    private func makePlaylist(_ count: Int) -> (Playlist, [URL]) {
        let urls = (1...count).map { URL(fileURLWithPath: "/tmp/playlist-tests/E\($0).mkv") }
        let playlist = Playlist()
        playlist.reset(urls.map { Playlist.Item(url: $0) })
        return (playlist, urls)
    }

    func testAdvanceStopsAtTheEndUnlessRepeatingAll() {
        let (playlist, urls) = makePlaylist(3)
        var loaded: [URL] = []
        playlist.onSelect = { loaded.append($0.url) }
        XCTAssertTrue(playlist.advance(.finished))
        XCTAssertTrue(playlist.advance(.finished))
        XCTAssertFalse(playlist.advance(.finished))
        XCTAssertEqual(loaded, [urls[1], urls[2]])
        playlist.repeatMode = .all
        XCTAssertTrue(playlist.advance(.finished))
        XCTAssertEqual(loaded.last, urls[0])
    }

    func testRepeatOneSurvivesLoading() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepeatOne-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await FixtureClip.write(to: url, seconds: 1)
        let playlist = Playlist()
        playlist.reset([Playlist.Item(url: url)])
        playlist.repeatMode = .one
        let viewModel = PlayerViewModel(url: url)
        viewModel.playlist = playlist
        await viewModel.loadVideo()
        XCTAssertTrue(viewModel.player.isLooping)
        await viewModel.player.close()
        viewModel.cleanup()
    }

    func testExtremeDurationsFormatWithoutTrapping() {
        for value in [Double.infinity, -.infinity, .nan, 1e300, -5] {
            XCTAssertFalse(PlaylistFormat.time(value).isEmpty)
            _ = PlaylistFormat.duration(value)
        }
        XCTAssertEqual(PlaylistFormat.time(3725), "1:02:05")
    }

    func testReplacingWithAFolderKeepsTheListWhenItsFirstFileOpens() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["E10.mkv", "E2.mkv", "notes.txt", "E1.mp4"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        let playlist = Playlist()
        let expanded = await PlaylistLoader.expanding([folder])
        let first = try XCTUnwrap(playlist.replace(with: expanded))
        playlist.noteOpened(first.url)
        XCTAssertEqual(playlist.items.map(\.url.lastPathComponent), ["E1.mp4", "E2.mkv", "E10.mkv"])
        XCTAssertEqual(playlist.currentID, first.id)
        XCTAssertEqual(playlist.name, folder.lastPathComponent)

        // Continue Watching rebuilds the list at the last file played.
        let last = folder.appendingPathComponent("E2.mkv")
        playlist.replace(with: expanded, startingAt: last)
        XCTAssertEqual(playlist.current?.url, last.standardizedFileURL)
        XCTAssertEqual(playlist.nextItem?.url.lastPathComponent, "E10.mkv")

        // iOS opens a folder that expands to itself as a disc.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("BDMV"), withIntermediateDirectories: true)
        let disc = await PlaylistLoader.expanding([folder])
        XCTAssertEqual(disc.entries.map(\.location), [folder])
    }

    func testPinnedDividerRefitsHeightInBothDirections() async throws {
        let defaults = UserDefaults.standard
        let key = Preferences.Key.lockAspectRatio
        let previous = defaults.object(forKey: key)
        defaults.set(true, forKey: key)
        defer { defaults.set(previous, forKey: key) }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.center()
        let view = PlaybackWindowSizing.SizingView(
            minimumSize: NSSize(width: 400, height: 150),
            sidebarTransition: PinnedSidebarTransition(), windowMinimumSize: .constant(.zero),
            onSidebarTransitionEnd: { _ in }, onFullScreenChange: { _ in }, onFillsBounds: { _ in }
        )
        window.contentView = view
        view.updateTrailingInset(300)
        view.updateAspectRatio(2)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        window.setContentSize(NSSize(width: 800, height: 250))
        window.center()
        let original = window.frame
        for inset: CGFloat in [380, 300] {
            view.updateTrailingInset(inset)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            XCTAssertEqual(window.frame.maxX, original.maxX, accuracy: 1)
            XCTAssertEqual(window.frame.width, original.width, accuracy: 1)
            XCTAssertEqual(window.frame.height, (original.width - inset) / 2, accuracy: 1)
        }
    }

    func testPinningLaysOutSidebarBeforeExpandingWindow() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: Preferences.Key.playlistSidebarPinned)
        defaults.set(280.0, forKey: Preferences.Key.playlistSidebarWidth)
        let context = PlayerWindowContext(url: nil)
        context.showSidebar(.playlist)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 400),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PlayerWindowView(context: context).defaultAppStorage(defaults))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        func hasPinnedBackdrop(_ view: NSView) -> Bool {
            if let effect = view as? NSVisualEffectView, effect.material == .sidebar,
               effect.blendingMode == .behindWindow, effect.bounds.width > 0 { return true }
            return view.subviews.contains { hasPinnedBackdrop($0) }
        }

        try await Task.sleep(for: .milliseconds(600))
        let width = window.frame.width
        XCTAssertFalse(hasPinnedBackdrop(host))
        defaults.set(true, forKey: Preferences.Key.playlistSidebarPinned)
        for _ in 0..<150 {
            if hasPinnedBackdrop(host) || window.frame.width > width { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(hasPinnedBackdrop(host))
        XCTAssertEqual(window.frame.width, width, accuracy: 1)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertGreaterThan(window.frame.width, width)
    }

    func testPinnedTracksWarmUpAndAnimateInBothDirections() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: Preferences.Key.playlistSidebarPinned)
        defaults.set(280.0, forKey: Preferences.Key.playlistSidebarWidth)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        try await FixtureClip.write(to: url, seconds: 5)
        defer { try? FileManager.default.removeItem(at: url) }
        let context = PlayerWindowContext(url: url)
        context.playlist.reset([Playlist.Item(url: url)])
        context.showSidebar(.tracks)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 450),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PlayerWindowView(context: context).defaultAppStorage(defaults))
        host.sizingOptions = [.minSize]
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }

        func backdrop(_ view: NSView) -> NSView? {
            if let effect = view as? NSVisualEffectView, effect.material == .sidebar,
               effect.blendingMode == .behindWindow, effect.bounds.width > 0 { return view }
            for child in view.subviews { if let match = backdrop(child) { return match } }
            return nil
        }

        for _ in 0..<200 {
            if context.viewModel?.isPlaying == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(800))
        let width = window.frame.width
        XCTAssertNil(backdrop(host))
        defaults.set(true, forKey: Preferences.Key.playlistSidebarPinned)
        for _ in 0..<150 {
            if backdrop(host) != nil || window.frame.width > width { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(backdrop(host))
        XCTAssertEqual(window.frame.width, width, accuracy: 1)

        // A final-size assertion alone misses a jump straight to the target.
        func sampleTransition(closing: Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            var intermediate = Set<CGFloat>()
            while ContinuousClock.now < deadline {
                let current = window.frame.width
                if current > width + 1 && current < width + 279 {
                    intermediate.insert(current)
                    XCTAssertNotNil(backdrop(host))
                }
                if closing ? backdrop(host) == nil : current >= width + 280 { break }
                try await Task.sleep(for: .milliseconds(8))
            }
            XCTAssertGreaterThan(intermediate.count, 4)
        }

        try await sampleTransition(closing: false)
        XCTAssertEqual(window.frame.width, width + 280, accuracy: 1)
        context.closeSidebar()
        try await sampleTransition(closing: true)
        XCTAssertEqual(window.frame.width, width, accuracy: 1)
        XCTAssertNil(backdrop(host))
    }

    func testFloatingSidebarIgnoresInterruptedHide() async throws {
        let host = FloatingSidebarHost<Text>.ContainerView(rootView: Text("Playlist"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        var hides = 0
        host.onHideComplete = { hides += 1 }
        host.setVisible(true, useOpacityOnly: false)
        try await Task.sleep(for: .milliseconds(100))
        host.setVisible(false, useOpacityOnly: false)
        host.setVisible(true, useOpacityOnly: false)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(hides, 0)
        XCTAssertFalse(host.host.isHidden)
        XCTAssertEqual(host.host.layer?.opacity, 1)
        host.setVisible(false, useOpacityOnly: false)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(hides, 1)
        XCTAssertTrue(host.host.isHidden)
    }

    func testReloadingCurrentItemRequiresPermission() {
        let (playlist, _) = makePlaylist(2)
        playlist.mayLeaveCurrent = { _ in false }
        playlist.onSelect = { _ in XCTFail("Cancelled reload reached the window") }
        XCTAssertFalse(playlist.play(playlist.items[0].id))
    }

    func testCachedNeighboursFollowChanges() async {
        let (playlist, urls) = makePlaylist(3)
        XCTAssertEqual(playlist.nextItem?.url, urls[1])
        XCTAssertNil(playlist.previousItem)
        playlist.repeatMode = .all
        XCTAssertEqual(playlist.previousItem?.url, urls[2])
        playlist.update(playlist.items[1].id, isMissing: true)
        XCTAssertEqual(playlist.nextItem?.url, urls[2])
        playlist.update(playlist.items[1].id, isMissing: false)
        playlist.move(fromOffsets: IndexSet(integer: 2), toOffset: 1)
        XCTAssertEqual(playlist.nextItem?.url, urls[2])
        await playlist.sort(by: .name)
        XCTAssertEqual(playlist.nextItem?.url, urls[1])
        playlist.clear()
        XCTAssertNil(playlist.nextItem)
        playlist.appendFolderItems([urls[2]])
        XCTAssertEqual(playlist.nextItem?.url, urls[2])
    }

    func testMissingItemsAreSkipped() {
        let (playlist, urls) = makePlaylist(3)
        playlist.update(playlist.items[1].id, isMissing: true)
        XCTAssertEqual(playlist.nextItem?.url, urls[2])
    }

    func testShuffleKeepsTheCurrentItemAndVisitsEveryOther() {
        let (playlist, _) = makePlaylist(8)
        let first = playlist.currentID
        playlist.setShuffled(true)
        XCTAssertEqual(playlist.currentID, first)
        var seen = Set([first])
        while playlist.advance(.finished) { seen.insert(playlist.currentID) }
        XCTAssertEqual(seen.count, 8)
        XCTAssertEqual(playlist.items.count, 8, "Shuffle never reorders the visible list")
    }

    func testShuffledRepeatAllPlaysEveryItemInEachPass() {
        for _ in 0..<50 {
            let (playlist, _) = makePlaylist(6)
            playlist.restoreModes(repeat: .all, shuffled: true)
            for pass in 0..<3 {
                var seen = [playlist.currentID]
                for _ in 1..<6 {
                    XCTAssertTrue(playlist.advance(.finished))
                    seen.append(playlist.currentID)
                }
                XCTAssertEqual(Set(seen).count, 6, "Pass \(pass) skipped an item")
                let promised = playlist.nextItem?.id
                XCTAssertNotEqual(promised, playlist.currentID)
                XCTAssertTrue(playlist.advance(.finished))
                XCTAssertEqual(playlist.currentID, promised, "Up Next names the item that plays")
            }
        }
    }

    func testPlayNextIsNextWhileShuffled() {
        for _ in 0..<50 {
            let (playlist, _) = makePlaylist(8)
            playlist.setShuffled(true)
            playlist.advance(.user)
            let added = ["X", "Y"].map { Playlist.Item(url: URL(fileURLWithPath: "/tmp/playlist-tests/\($0).mkv")) }
            playlist.playNext(added)
            playlist.advance(.finished)
            XCTAssertEqual(playlist.currentID, added[0].id)
            playlist.advance(.finished)
            XCTAssertEqual(playlist.currentID, added[1].id)
        }
    }

    func testRemovingThePlayingItemContinuesFromItsPlace() {
        let (playlist, urls) = makePlaylist(5)
        playlist.play(playlist.items[2].id)
        playlist.remove([playlist.items[2].id])
        XCTAssertEqual(playlist.nextItem?.url, urls[3])
        XCTAssertEqual(playlist.previousItem?.url, urls[1])
        // Its neighbours going too still leaves the same place.
        playlist.remove([playlist.items[1].id, playlist.items[2].id])
        XCTAssertEqual(playlist.nextItem?.url, urls[4])
        XCTAssertEqual(playlist.previousItem?.url, urls[0])
        playlist.remove([playlist.items[1].id])
        XCTAssertNil(playlist.nextItem, "Nothing followed it")
        playlist.repeatMode = .all
        XCTAssertFalse(playlist.loopsCurrentItem)
        XCTAssertEqual(playlist.nextItem?.url, urls[0])
    }

    func testRemovingTheFirstItemWhilePlayingContinuesWithTheSecond() {
        let (playlist, urls) = makePlaylist(3)
        playlist.remove([playlist.items[0].id])
        XCTAssertEqual(playlist.nextItem?.url, urls[1])
        XCTAssertNil(playlist.previousItem)
    }

    func testAFileListedTwiceDoesNotSendTheListBack() {
        let playlist = Playlist()
        playlist.reset(["a", "b", "a", "c"].map { Playlist.Item(url: URL(fileURLWithPath: "/tmp/\($0).mkv")) })
        // iOS reports each opened file by URL.
        playlist.onSelect = { [weak playlist] in playlist?.noteOpened($0.url) }
        var played = ["a"]
        while playlist.advance(.finished), played.count < 10 { played.append(playlist.current?.title ?? "") }
        XCTAssertEqual(played, ["a", "b", "a", "c"])
    }

    func testGrantingAFolderBringsBackSkippedItemsAndStarts() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("grant-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["1.mkv", "2.mkv"].map { folder.appendingPathComponent($0) }
        for file in files { try Data([0]).write(to: file) }
        let gone = folder.appendingPathComponent("gone.mkv")
        let elsewhere = URL(fileURLWithPath: "/tmp/playlist-tests-elsewhere/3.mkv")
        let playlist = Playlist()
        playlist.reset(([gone] + files + [elsewhere]).map { Playlist.Item(url: $0) })
        for item in playlist.items { playlist.update(item.id, isMissing: true) }
        var played: [URL] = []
        playlist.onSelect = { played.append($0.url) }
        playlist.recoverMissing(in: folder)
        XCTAssertEqual(playlist.items.map(\.isMissing), [true, false, false, true])
        XCTAssertEqual(played.map(\.lastPathComponent), ["1.mkv"])
        XCTAssertEqual(playlist.folderNeedingAccess?.lastPathComponent, "playlist-tests-elsewhere")
    }

    func testReplacingTheListDropsWhatBelongedToTheOldOne() {
        let (playlist, urls) = makePlaylist(3)
        let undo = UndoManager()
        undo.groupsByEvent = false
        playlist.undoManager = undo
        undo.beginUndoGrouping()
        playlist.remove([playlist.items[2].id])
        undo.endUndoGrouping()
        XCTAssertTrue(undo.canUndo)
        playlist.fileURL = URL(fileURLWithPath: "/tmp/old.m3u8")
        playlist.folderNeedingAccess = URL(fileURLWithPath: "/tmp/old")
        playlist.carriedTracks.audio = .init(language: "eng", title: nil)
        playlist.reset([Playlist.Item(url: urls[0])])
        if undo.canUndo { undo.undo() }
        XCTAssertEqual(playlist.items.map(\.url), [urls[0]], "Undo must not bring the old list back")
        XCTAssertNil(playlist.fileURL)
        XCTAssertNil(playlist.folderNeedingAccess)
        XCTAssertNil(playlist.carriedTracks.audio)
    }

    func testLeavingAHeldItemForgetsTheHold() {
        let (playlist, _) = makePlaylist(3)
        playlist.holdsAtEnd = playlist.currentID
        playlist.advance(.user)
        playlist.goBack()
        XCTAssertTrue(playlist.advance(.finished))
    }

    func testKeepingEditsReturnsToTheOpenItem() {
        let (playlist, urls) = makePlaylist(3)
        playlist.noteOpened(urls[0])
        // iOS asks about unsaved edits after the choice, possibly while a first question is up.
        playlist.play(playlist.items[1].id)
        playlist.play(playlist.items[2].id)
        playlist.selectionCancelled()
        XCTAssertEqual(playlist.current?.url, urls[0])
        XCTAssertEqual(playlist.nextItem?.url, urls[1])
    }

    func testEditsUndoAndRedo() {
        let (playlist, urls) = makePlaylist(3)
        let undo = UndoManager()
        undo.groupsByEvent = false
        playlist.undoManager = undo
        undo.beginUndoGrouping()
        playlist.remove([playlist.items[2].id])
        undo.endUndoGrouping()
        XCTAssertEqual(playlist.items.map(\.url), Array(urls[0...1]))
        undo.undo()
        XCTAssertEqual(playlist.items.map(\.url), urls)
        undo.redo()
        XCTAssertEqual(playlist.items.count, 2)
    }

    func testPlayNextInsertsAfterTheCurrentItem() {
        let (playlist, urls) = makePlaylist(3)
        let extra = URL(fileURLWithPath: "/tmp/playlist-tests/X.mkv")
        playlist.playNext([Playlist.Item(url: extra)])
        XCTAssertEqual(playlist.items.map(\.url), [urls[0], extra, urls[1], urls[2]])
        XCTAssertEqual(playlist.nextItem?.url, extra)
    }

    func testAnEditedItemWaitsAtItsEnd() {
        let (playlist, _) = makePlaylist(2)
        playlist.mayLeaveCurrent = { $0 == .user }
        XCTAssertFalse(playlist.advance(.finished))
        XCTAssertTrue(playlist.advance(.user))
    }

    func testDismissedUpNextHoldsOnlyThatItem() {
        let (playlist, _) = makePlaylist(3)
        playlist.holdsAtEnd = playlist.currentID
        XCTAssertFalse(playlist.advance(.finished))
        XCTAssertTrue(playlist.advance(.finished))
    }

    func testCarriedTracksMatchLanguageThenTitle() {
        struct Track { var language: String?; var title: String? }
        let tracks = [Track(language: "eng", title: nil), Track(language: "eng", title: "Commentary"), Track(language: "fre", title: nil)]
        let commentary = CarriedTracks.Choice(language: "ENG", title: "Commentary")
        XCTAssertEqual(CarriedTracks.match(commentary, in: tracks, language: \.language, title: \.title), 1)
        let french = CarriedTracks.Choice(language: "fre", title: "Director")
        XCTAssertEqual(CarriedTracks.match(french, in: tracks, language: \.language, title: \.title), 2)
        let none = CarriedTracks.Choice(language: nil, title: "Other")
        XCTAssertNil(CarriedTracks.match(none, in: tracks, language: \.language, title: \.title))
    }

    func testSavedPlaylistReopensWithTitles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("playlist-\(UUID().uuidString)")
        let media = folder.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["Episode 1.mkv", "Episode 2.mkv"].map { media.appendingPathComponent($0) }
        for file in files { try Data([0]).write(to: file) }

        let playlist = Playlist()
        playlist.reset(files.map { Playlist.Item(url: $0, title: "Title " + $0.deletingPathExtension().lastPathComponent) }, name: "Weekend")
        let saved = folder.appendingPathComponent("Weekend.m3u8")
        try PlaylistLoader.write(playlist.document(), to: saved)

        let text = try String(contentsOf: saved, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("#EXTM3U"))
        XCTAssertTrue(text.contains("Media/Episode%201.mkv") || text.contains("Media/Episode 1.mkv"))
        // No #VIDCORE-BOOKMARK lines: the sandbox refuses document-scoped bookmarks in the app container, so
        // relative paths are used.

        let expanded = PlaylistLoader.expand([saved])
        XCTAssertEqual(expanded.name, "Weekend")
        XCTAssertEqual(expanded.entries.map(\.location.standardizedFileURL.path), files.map(\.standardizedFileURL.path))
        XCTAssertEqual(expanded.entries.map(\.title), ["Title Episode 1", "Title Episode 2"])
        XCTAssertEqual(expanded.playlistFile, saved)
    }

    func testOpeningAListedFileSelectsItAndAnOtherFileStartsANewList() {
        let (playlist, urls) = makePlaylist(3)
        playlist.noteOpened(urls[2])
        XCTAssertEqual(playlist.current?.url, urls[2])
        XCTAssertEqual(playlist.count, 3)
        let other = URL(fileURLWithPath: "/tmp/playlist-tests/Other.mkv")
        playlist.noteOpened(other)
        XCTAssertEqual(playlist.items.map(\.url), [other])
    }

    func testRestoredWindowKeepsOrderCurrentItemAndModes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = (1...3).map { folder.appendingPathComponent("E\($0).mkv") }
        for file in files { try Data([0]).write(to: file) }

        let playlist = Playlist()
        playlist.reset(files.map { Playlist.Item(url: $0) }, name: "Show")
        _ = playlist.play(playlist.items[1].id)
        playlist.repeatMode = .all
        playlist.isSidebarVisible = true
        let data = try JSONEncoder().encode(PlaylistSnapshot(playlist))

        let restored = Playlist()
        let start = restored.restore(try JSONDecoder().decode(PlaylistSnapshot.self, from: data))
        XCTAssertEqual(start?.url.standardizedFileURL.path, files[1].standardizedFileURL.path)
        XCTAssertEqual(restored.items.map(\.url.lastPathComponent), ["E1.mkv", "E2.mkv", "E3.mkv"])
        XCTAssertEqual(restored.name, "Show")
        XCTAssertEqual(restored.repeatMode, .all)
        XCTAssertTrue(restored.isSidebarVisible)
    }

    func testAddingToAnEmptyPlaylistPlaysTheFirstItem() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["A.mkv", "B.mkv"].map { folder.appendingPathComponent($0) }
        for file in files { try Data([0]).write(to: file) }

        let playlist = Playlist()
        var played: [URL] = []
        playlist.onSelect = { played.append($0.url) }
        await playlist.add(files)
        XCTAssertEqual(playlist.count, 2)
        XCTAssertEqual(played.map(\.lastPathComponent), ["A.mkv"])
        XCTAssertEqual(playlist.current?.url.lastPathComponent, "A.mkv")
    }

    func testBadgesNameResolutionAndDynamicRange() {
        XCTAssertEqual(PlaylistThumbnails.badges(for: .fixture(width: 3840, height: 1600, transfer: 16)), ["4K", "HDR10"])
        XCTAssertEqual(PlaylistThumbnails.badges(for: .fixture(width: 1920, height: 1080, transfer: 18)), ["HLG"])
        XCTAssertEqual(PlaylistThumbnails.badges(for: .fixture(width: 1920, height: 1080, transfer: 1)), [])
    }
}

import VidCoreEngine

private extension VideoInfo {
    static func fixture(width: Int, height: Int, transfer: Int) -> VideoInfo {
        VideoInfo(width: width, height: height, frameRate: 24, duration: 60, containerName: "matroska",
                  codecName: "hevc", isHardwareAccelerated: true, isHDR: transfer == 16 || transfer == 18,
                  colorTransfer: transfer)
    }
}
