import AppKit
import UniformTypeIdentifiers

enum OpenFileHelper {
    @MainActor
    static func makeVideoOpenPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = "Open Video or Disc"
        panel.message = "Choose videos, a folder of videos or a playlist, a Blu-ray or DVD ISO image, or a BDMV, AVCHD or VIDEO_TS folder."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = true
        panel.allowsMultipleSelection = false

        var types: [UTType] = [.movie, .video, .audiovisualContent, .folder]
        for identifier in ["public.iso-image", "public.avchd-collection"] {
            if let type = UTType(identifier) { types.append(type) }
        }
        let extraExtensions = ["mkv", "webm", "avi", "flv", "wmv", "ts", "m2ts", "mts", "ogv", "ogg", "vob", "iso", "img"]
        for ext in extraExtensions {
            if let ut = UTType(filenameExtension: ext) {
                types.append(ut)
            }
        }
        panel.allowedContentTypes = types

        return panel
    }

    /// Lets an open panel choose M3U, PLS, XSPF and CUE playlists as well.
    @MainActor
    static func allowPlaylistFiles(in panel: NSOpenPanel) {
        let extra = ["m3u", "m3u8", "pls", "xspf", "cue"].compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes += extra
    }
}
