import AppIntents
import Foundation
import VidCoreEngine

// Shortcuts and Siri actions for playlists. Saved shortcuts replay these by type name, and
// `PlaylistRepeatAppEnum` by raw value: rename or renumber neither once shipped.

enum PlaylistIntentError: Error, CustomLocalizedStringResourceConvertible {
    case noPlaylist
    case noFiles
    case noNextItem
    case noPreviousItem

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noPlaylist: "No VidCore window is playing anything."
        case .noFiles: "VidCore could not open those files."
        case .noNextItem: "There is no next item in the playlist."
        case .noPreviousItem: "There is no previous item in the playlist."
        }
    }
}

/// The front window's playlist and player.
@MainActor
private func frontPlaylist() throws -> Playlist {
    guard let playlist = PlayerWindows.shared.activePlaylist else { throw PlaylistIntentError.noPlaylist }
    return playlist
}

/// Security-scoped file URLs for the files Shortcuts passes in.
private func fileURLs(_ files: [IntentFile]) throws -> [URL] {
    let urls = files.compactMap(\.fileURL)
    guard !urls.isEmpty else { throw PlaylistIntentError.noFiles }
    return urls
}

struct PlayInVidCoreIntent: AppIntent {
    static let title: LocalizedStringResource = "Play in VidCore"
    static let description = IntentDescription(
        "Opens videos, folders or playlist files in VidCore. Several files play as one playlist.")
    static let openAppWhenRun = true

    @Parameter(title: "Files")
    var files: [IntentFile]

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$files) in VidCore")
    }

    func perform() async throws -> some IntentResult {
        let urls = try fileURLs(files)
        await MainActor.run {
            for url in urls { BookmarkManager.shared.saveBookmark(for: url) }
            PlayerWindows.shared.open(urls)
        }
        return .result()
    }
}

struct AddToPlaylistIntent: AppIntent {
    static let title: LocalizedStringResource = "Add to VidCore Playlist"
    static let description = IntentDescription(
        "Adds videos, folders or playlist files to the end of the front window's playlist, or plays them if no window is open.")
    static let openAppWhenRun = true

    @Parameter(title: "Files")
    var files: [IntentFile]

    @Parameter(title: "Play Next", default: false)
    var playNext: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$files) to the playlist") { \.$playNext }
    }

    func perform() async throws -> some IntentResult {
        let urls = try fileURLs(files)
        let playlist = await MainActor.run { () -> Playlist? in
            for url in urls { BookmarkManager.shared.saveBookmark(for: url) }
            guard let playlist = PlayerWindows.shared.activePlaylist else {
                PlayerWindows.shared.open(urls)
                return nil
            }
            playlist.isSidebarVisible = true
            return playlist
        }
        if let playlist { await playlist.add(urls, playNext: playNext) }
        return .result()
    }
}

struct NextPlaylistItemIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Next Item"
    static let description = IntentDescription("Moves the front VidCore window to the next item in its playlist.")

    @MainActor
    func perform() async throws -> some IntentResult {
        guard try frontPlaylist().advance(.user) else { throw PlaylistIntentError.noNextItem }
        return .result()
    }
}

struct PreviousPlaylistItemIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Previous Item"
    static let description = IntentDescription("Moves the front VidCore window to the previous item in its playlist.")

    @MainActor
    func perform() async throws -> some IntentResult {
        guard try frontPlaylist().goBack() else { throw PlaylistIntentError.noPreviousItem }
        return .result()
    }
}

struct SetPlaylistShuffleIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Playlist Shuffle"
    static let description = IntentDescription("Turns shuffle on or off for the front VidCore window's playlist.")

    @Parameter(title: "Shuffle", default: true)
    var isOn: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Turn shuffle \(\.$isOn)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try frontPlaylist().setShuffled(isOn)
        return .result()
    }
}

enum PlaylistRepeatAppEnum: String, AppEnum {
    case off, all, one

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Repeat"
    static let caseDisplayRepresentations: [PlaylistRepeatAppEnum: DisplayRepresentation] = [
        .off: "Off",
        .all: "All",
        .one: "One",
    ]
}

struct SetPlaylistRepeatIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Playlist Repeat"
    static let description = IntentDescription("Sets whether the front VidCore window repeats its playlist or the current item.")

    @Parameter(title: "Repeat")
    var mode: PlaylistRepeatAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Set repeat to \(\.$mode)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try frontPlaylist().repeatMode = Playlist.RepeatMode(rawValue: mode.rawValue) ?? .off
        return .result()
    }
}

struct VidCoreShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: NextPlaylistItemIntent(),
            phrases: ["Play the next item in \(.applicationName)", "Next item in \(.applicationName)"],
            shortTitle: "Next Item",
            systemImageName: "forward.end.fill")
        AppShortcut(
            intent: PreviousPlaylistItemIntent(),
            phrases: ["Play the previous item in \(.applicationName)", "Previous item in \(.applicationName)"],
            shortTitle: "Previous Item",
            systemImageName: "backward.end.fill")
    }
}
