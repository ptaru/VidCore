import AppKit
import MediaCore
import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

/// File menu items for playlists, after Open File.
struct PlaylistFileCommands: View {
    let appDelegate: AppDelegate

    private var playlist: Playlist? { PlayerWindows.shared.activePlaylist }

    var body: some View {
        Button("New Playlist") { PlaylistActions.newPlaylist() }
            .keyboardShortcut("n", modifiers: [.option, .command])
        Button("Add to Playlist…") {
            if let playlist { appDelegate.showAddToPlaylistPanel(for: playlist, in: NSApp.mainWindow) }
        }
        .keyboardShortcut("o", modifiers: [.shift, .command])
        .disabled(playlist == nil)
        Button("Save Playlist…") {
            if let playlist { PlaylistActions.save(playlist, in: NSApp.mainWindow) }
        }
        .keyboardShortcut("s", modifiers: [.option, .command])
        .disabled((playlist?.count ?? 0) < 2)
    }
}

struct PlaylistMenuItems: View {
    let viewModel: PlayerViewModel?

    private var playlist: Playlist? { viewModel?.playlist }
    private var isMusic: Bool { viewModel?.isAudioOnly == true }

    var body: some View {
        Button(playlist?.isSidebarVisible == true ? "Hide Playlist" : "Show Playlist") {
            playlist?.isSidebarVisible.toggle()
        }
        .keyboardShortcut("l", modifiers: .command)
        .disabled(playlist == nil)

        Button(isMusic ? "Next Track" : "Next Item") { viewModel?.nextItem() }
            .keyboardShortcut(.rightArrow, modifiers: [.shift, .command])
            .disabled(playlist?.hasNext != true)
        Button(isMusic ? "Previous Track" : "Previous Item") { viewModel?.previousItem() }
            .keyboardShortcut(.leftArrow, modifiers: [.shift, .command])
            .disabled(playlist?.isActive != true)

        Toggle("Shuffle", isOn: Binding(
            get: { playlist?.isShuffled ?? false },
            set: { playlist?.setShuffled($0) }
        ))
        .keyboardShortcut("x", modifiers: [.option, .command])
        .disabled((playlist?.count ?? 0) < 2)

        Menu("Repeat") {
            Picker("Repeat", selection: Binding(
                get: { playlist?.repeatMode ?? .off },
                set: { playlist?.repeatMode = $0 }
            )) {
                Text("Off").tag(Playlist.RepeatMode.off)
                Text("All").tag(Playlist.RepeatMode.all)
                Text("One").tag(Playlist.RepeatMode.one)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button("Cycle Repeat") { playlist?.cycleRepeat() }
                .keyboardShortcut("l", modifiers: [.option, .command])
        }
        .disabled(playlist == nil)
    }
}

@MainActor
enum PlaylistActions {
    /// Opens playlist chooser, showing sidebar even for one file.
    static func newPlaylist() {
        PlayerWindows.shared.openEmptyPlaylist()
    }

    /// Saves extended M3U8 with VidCore bookmark lines.
    static func save(_ playlist: Playlist, in window: NSWindow?) {
        let panel = NSSavePanel()
        panel.title = "Save Playlist"
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8") ?? .plainText]
        panel.nameFieldStringValue = (playlist.name ?? "Untitled Playlist") + ".m3u8"
        if let folder = playlist.fileURL?.deletingLastPathComponent() ?? playlist.current?.url.deletingLastPathComponent() {
            panel.directoryURL = folder
        }
        let document = playlist.document()
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try PlaylistLoader.write(document, to: url)
                playlist.fileURL = url
                if playlist.name == nil { playlist.name = url.deletingPathExtension().lastPathComponent }
                RecentDocuments.shared.noteOpened(url)
                BookmarkManager.shared.saveBookmark(for: url)
                playlist.show("checkmark.circle", "Playlist saved", detail: url.lastPathComponent)
            } catch {
                playlist.show("exclamationmark.triangle.fill", "Couldn’t save the playlist", detail: error.localizedDescription)
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { panel.begin(completionHandler: handler) }
    }
}
