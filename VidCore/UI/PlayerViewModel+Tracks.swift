import AppKit
import Foundation
import UniformTypeIdentifiers
import VidCoreEngine

extension PlayerViewModel {
    // MARK: - Video Track Selection

    var videoTracks: [VideoTrackInfo] {
        player.videoTracks
    }

    var selectedVideoTrackIndex: Int {
        player.selectedVideoTrackIndex
    }

    var dolbyVisionFallback: DolbyVisionFallbackReason? {
        guard playbackState != .seeking, !isScrubbing, !isSwitchingVideoTrack else { return nil }
        return (player.renderer as? VideoPresentationTarget)?.dolbyVisionFallback
    }

    var isPresentingNativeDolbyVision: Bool {
        (player.renderer as? VideoPresentationTarget)?.isPresentingNativeDolbyVision ?? false
    }

    var isSwitchingVideoTrack: Bool {
        player.isSwitchingVideoTrack
    }

    func selectVideoTrack(at index: Int) async {
        await player.selectVideoTrack(at: index)
    }

    // MARK: - Audio Track Selection

    var audioTracks: [AudioTrackInfo] {
        player.audioTracks
    }

    var selectedAudioTrackIndex: Int {
        player.selectedAudioTrackIndex
    }

    func selectAudioTrack(at index: Int) async {
        let stream = player.audioTracks.indices.contains(index) ? player.audioTracks[index].streamIndex : nil
        guard await discMenu.approveTrack(streamIndex: stream, audio: true, viewModel: self) else { return }
        await player.selectAudioTrack(at: index)
        if player.audioTracks.indices.contains(index) {
            let track = player.audioTracks[index]
            playlist?.carriedTracks.audio = .init(language: track.language, title: track.title)
        }
    }

    /// Selects a subtitle track, telling the disc's navigation about primary choices.
    func selectSubtitleTrack(at index: Int, secondary: Bool = false) async {
        if !secondary {
            let stream = player.subtitleTracks.indices.contains(index) ? player.subtitleTracks[index].streamIndex : nil
            guard await discMenu.approveTrack(streamIndex: stream, audio: false, viewModel: self) else { return }
        }
        await player.selectSubtitleTrack(at: index, secondary: secondary)
        if !secondary {
            let track = player.subtitleTracks.indices.contains(index) ? player.subtitleTracks[index] : nil
            playlist?.carriedTracks.subtitle = .some(track.map { .init(language: $0.language, title: $0.title) })
        }
    }

    /// Applies the audio and subtitle choices carried from the previous playlist item.
    func applyCarriedTracks(_ carried: CarriedTracks) async {
        if let audio = carried.audio,
           let index = CarriedTracks.match(audio, in: player.audioTracks, language: \.language, title: \.title),
           index != player.selectedAudioTrackIndex {
            await player.selectAudioTrack(at: index)
        }
        switch carried.subtitle {
        case .none:
            break
        case .some(.none):
            if player.selectedSubtitleTrackIndex != -1 { await player.selectSubtitleTrack(at: -1) }
        case .some(.some(let choice)):
            if let index = CarriedTracks.match(choice, in: player.subtitleTracks, language: \.language, title: \.title),
               index != player.selectedSubtitleTrackIndex {
                await player.selectSubtitleTrack(at: index)
            }
        }
    }

    func openExternalAudioFiles() async {
        guard player.decoder != nil, player.canSwitchTracks else { return }
        let panel = NSOpenPanel()
        panel.title = "Add Audio Files"
        panel.prompt = "Add"
        panel.message = "Choose an alternate mix, dub, or commentary to play with this video."
        panel.directoryURL = url.deletingLastPathComponent()
        panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = true
        guard await panel.begin() == .OK else { return }
        // Access stays open: the files are read for as long as they play.
        let failures = await player.loadExternalAudio(panel.urls)
        guard !failures.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Some Audio Files Couldn’t Be Opened"
        alert.informativeText = failures.joined(separator: "\n")
        alert.runModal()
    }

    func openExternalSubtitleFiles(secondary: Bool = false) async {
        guard let decoder = player.decoder, player.canSwitchTracks else { return }
        let panel = NSOpenPanel()
        panel.title = "Add Subtitle Files"
        panel.prompt = "Add"
        panel.message = "For VobSub, select the matching .idx and .sub files together."
        panel.directoryURL = url.deletingLastPathComponent()
        panel.allowedContentTypes = ExternalSubtitles.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        guard await panel.begin() == .OK else { return }
        let urls = panel.urls
        defer { for url in urls { url.stopAccessingSecurityScopedResource() } }
        let failures = await player.loadExternalSubtitles(urls, for: decoder, activate: true, secondary: secondary)
        showSubtitleLoadingFailures(failures)
    }

    func openExternalSubtitleFolder(secondary: Bool = false) async {
        guard let decoder = player.decoder, player.canSwitchTracks else { return }
        let panel = NSOpenPanel()
        panel.title = "Find Sidecar Subtitles"
        panel.prompt = "Search Folder"
        panel.message = "Choose the video’s folder to find matching subtitle files automatically."
        panel.directoryURL = url.deletingLastPathComponent()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard await panel.begin() == .OK, let directory = panel.url else { return }
        defer { directory.stopAccessingSecurityScopedResource() }
        BookmarkManager.shared.saveBookmark(for: directory)
        let failures = await player.loadExternalSubtitles(
            from: directory, for: decoder, activate: false, secondary: secondary)
        showSubtitleLoadingFailures(failures)
    }

    private func showSubtitleLoadingFailures(_ failures: [String]) {
        guard !failures.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Some Subtitle Files Couldn’t Be Opened"
        alert.informativeText = failures.joined(separator: "\n")
        alert.runModal()
    }

    // MARK: - Subtitle Track Selection

    var selectedSubtitleTrackIndex: Int {
        player.selectedSubtitleTrackIndex
    }
}
