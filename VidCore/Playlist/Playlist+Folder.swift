import AppKit
import VidCoreEngine

/// "Play next in folder" on the Mac: the files beside a lone item, and asking for its folder.
extension Playlist {
    // MARK: - Folder siblings

    /// Adds the files beside `url` that follow it, once per folder, when it is the only item.
    func fillFromFolder(around url: URL) async {
        guard Preferences.playlistEndAction == .playNextInFolder, userItemCount <= 1 else { return }
        let folder = url.deletingLastPathComponent().standardizedFileURL
        guard scannedFolders.insert(folder).inserted else { return }
        if let bookmarked = BookmarkManager.shared.resolveBookmark(for: folder, logMissing: false) {
            holdAccess(to: bookmarked)
        }
        let target = url.standardizedFileURL
        let original = currentID
        let siblings = await PlaylistLoader.siblingsOff(target)
        guard !Task.isCancelled, currentID == original, current?.url == target, userItemCount <= 1 else {
            if currentID == original { scannedFolders.remove(folder) }
            return
        }
        guard let siblings else {
            folderNeedingAccess = folder
            scannedFolders.remove(folder)
            return
        }
        folderNeedingAccess = nil
        if name == nil, !siblings.isEmpty { name = folder.lastPathComponent }
        appendFolderItems(siblings)
    }

    /// Asks for read access to the folder of the current item, then adds its other files.
    func requestFolderAccess(in window: NSWindow?) {
        guard let folder = folderNeedingAccess, let current else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = folder
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        panel.message = "Allow VidCore to play the other files in “\(folder.lastPathComponent)”."
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let chosen = panel.url else { return }
            BookmarkManager.shared.saveBookmark(for: chosen)
            self.holdAccess(to: chosen)
            self.folderNeedingAccess = nil
            Task { await self.fillFromFolder(around: current.url) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { panel.begin(completionHandler: handler) }
    }
}
