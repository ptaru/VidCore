import AppKit
import VidCoreEngine

/// "Play next in folder" on Mac: sibling files beside a lone item and folder access.
extension Playlist {
    // MARK: - Folder siblings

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

    /// Restores skipped items once `folder` is granted; if current was missing, starts first recovered item.
    func recoverMissing(in folder: URL) {
        let missing = items.filter(\.isMissing)
        let wasStopped = current?.isMissing == true
        let recovered = missing.filter { FileManager.default.isReadableFile(atPath: $0.url.path) }
        for item in recovered { update(item.id, isMissing: false) }
        // Anything still unreadable under this folder is gone; elsewhere, another folder may help.
        let root = folder.standardizedFileURL.path + "/"
        folderNeedingAccess = missing.first { item in
            !item.url.path.hasPrefix(root) && !recovered.contains { $0.id == item.id }
        }?.url.deletingLastPathComponent()
        if wasStopped, let first = recovered.first { play(first.id) }
    }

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
            self.recoverMissing(in: chosen)
            Task { await self.fillFromFolder(around: current.url) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { panel.begin(completionHandler: handler) }
    }
}
