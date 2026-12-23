import MediaCore
import Foundation
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import MediaPlayer
import VidCoreEngine

@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var activeViewModel: PlayerViewModel?

    private weak var artworkDecoder: MediaDecoder?
    private var artworkURL: URL?
    private var artworkTask: Task<Void, Never>?
    private var artwork: MPMediaItemArtwork?

    private init() {
        configureRemoteCommands()
    }

    func activate(_ viewModel: PlayerViewModel) {
        guard !viewModel.didCleanup else { return }
        if activeViewModel !== viewModel { resetArtwork() }
        activeViewModel = viewModel
        update(from: viewModel)
    }

    func update(from viewModel: PlayerViewModel) {
        guard !viewModel.didCleanup else { return }
        if activeViewModel == nil {
            activeViewModel = viewModel
        }
        guard activeViewModel === viewModel else { return }

        let center = MPNowPlayingInfoCenter.default()
        let rate = viewModel.player.playbackDirection == .backward ? -viewModel.playbackRate : viewModel.playbackRate
        var title = viewModel.url.deletingPathExtension().lastPathComponent
        let playlist = Self.queue(of: viewModel)
        if let item = playlist?.current, item.url == viewModel.url.standardizedFileURL { title = item.title }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: viewModel.isPlaying ? rate : 0.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: viewModel.currentTime.isFinite ? max(0, viewModel.currentTime) : 0.0,
        ]
        // Looping disc menu clip has no real timeline; show menu instead.
        let inDiscMenu = viewModel.discMenuOverlay != nil
        if inDiscMenu {
            info[MPMediaItemPropertyArtist] = "Disc Menu"
        } else if let state = viewModel.discMenu.state, state.titleNumber > 0 {
            info[MPMediaItemPropertyArtist] = state.chapterNumber > 0
                ? "Title \(state.titleNumber) · Chapter \(state.chapterNumber)"
                : "Title \(state.titleNumber)"
        }
        if !inDiscMenu, viewModel.duration.isFinite, viewModel.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = viewModel.duration
        }
        if let playlist, let index = playlist.currentIndex {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = playlist.count
        }
        if let decoder = viewModel.player.decoder, decoder.selectedVideoStreamIndex < 0 {
            info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
            info[MPMediaItemPropertyTitle] = decoder.audioTags["TITLE"] ?? title
            info[MPMediaItemPropertyArtist] = decoder.audioTags["ARTIST"] ?? decoder.audioTags["ALBUM_ARTIST"]
            info[MPMediaItemPropertyAlbumTitle] = decoder.audioTags["ALBUM"]
        }
        prepareArtwork(for: viewModel)
        info[MPMediaItemPropertyArtwork] = artwork
        center.nowPlayingInfo = info

        #if os(macOS)
        switch viewModel.playbackState {
        case .playing:
            center.playbackState = .playing
        case .paused, .ready, .seeking, .scrubbing:
            center.playbackState = .paused
        case .idle, .loading, .finished, .error:
            center.playbackState = .stopped
        }

        #endif

        let commands = MPRemoteCommandCenter.shared()
        let hasChapters = !viewModel.chapters.isEmpty && !inDiscMenu
        let kind = PlayerKind(isAudioOnly: viewModel.isAudioOnly)
        updateSkipIntervals(for: kind)
        if let playlist {
            commands.nextTrackCommand.isEnabled = !inDiscMenu && playlist.hasNext
            commands.previousTrackCommand.isEnabled = !inDiscMenu
        } else {
            commands.nextTrackCommand.isEnabled = hasChapters
            commands.previousTrackCommand.isEnabled = hasChapters
        }
        #if os(iOS)
        // Lock Screen has one button pair and prefers skips; playlists use track buttons unless hidden
        // (music) or replacing skips (video).
        let navigation = PlaylistNavigationButtons.current(for: kind)
        let movesByTrack = playlist != nil && (kind == .music ? navigation != .hidden : navigation == .replaceSkip)
        let allowsSkips = !inDiscMenu && !movesByTrack
        #else
        let allowsSkips = !inDiscMenu
        #endif
        commands.skipForwardCommand.isEnabled = allowsSkips
        commands.skipBackwardCommand.isEnabled = allowsSkips
        commands.changePlaybackPositionCommand.isEnabled = !inDiscMenu
    }

    /// Playlist for track buttons: >1 item and local file (iOS reuses scene playlist).
    private static func queue(of viewModel: PlayerViewModel) -> Playlist? {
        let playlist: Playlist? = viewModel.playlist
        return playlist.flatMap { $0.count > 1 && viewModel.url.isFileURL ? $0 : nil }
    }

    func deactivate(_ viewModel: PlayerViewModel) {
        guard activeViewModel === viewModel else { return }
        resetArtwork()
        activeViewModel = nil
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        #if os(macOS)
        center.playbackState = .stopped
        #endif
    }

    private func resetArtwork() {
        artworkTask?.cancel()
        artworkTask = nil
        artwork = nil
        artworkDecoder = nil
        artworkURL = nil
    }

    private func prepareArtwork(for model: PlayerViewModel) {
        let decoder = model.player.decoder
        if artworkDecoder !== decoder || artworkURL != model.url || decoder == nil {
            resetArtwork()
        }
        guard let decoder, artworkTask == nil, artwork == nil else { return }
        let url = model.url
        artworkDecoder = decoder
        artworkURL = url
        // Audio player shares decoded cover with system.
        if model.isAudioOnly {
            artwork = model.albumCover.map(Self.makeArtwork)
            return
        }
        artworkTask = Task(priority: .utility) { [weak model] in
            guard !Task.isCancelled else { return }
            var image = await Self.cover(from: decoder)
            if image == nil {
                // Let playback pass opening frame; paused items can use still.
                if model?.isPlaying == true { try? await Task.sleep(for: .milliseconds(800)) }
                for _ in 0..<20 {
                    guard !Task.isCancelled, let model, model.player.decoder === decoder,
                          model.url == url else { return }
                    if let frame = model.player.renderer?.thumbnailFrame ?? model.player.currentFrame {
                        image = await Self.thumbnail(frame, info: decoder.videoInfo)
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            guard !Task.isCancelled, let model, activeViewModel === model,
                  model.player.decoder === decoder, model.url == url, let image else { return }
            artwork = Self.makeArtwork(image)
            artworkTask = nil
            update(from: model)
        }
    }

    @concurrent
    static func cover(from decoder: MediaDecoder) async -> CGImage? {
        guard let data = await decoder.extractCoverImage(), !Task.isCancelled,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 768,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    @concurrent
    private static func thumbnail(_ frame: VideoFrame, info: VideoInfo) async -> CGImage? {
        RenderingEngine()?.captureThumbnail(
            frame, geometry: info.displayGeometry, hints: VideoColorHints(info),
            isHDR: false, maximumSize: CGSize(width: 768, height: 768)
        )
    }

    // MediaPlayer can request artwork sizes on any thread.
    nonisolated private static func makeArtwork(_ image: CGImage) -> MPMediaItemArtwork {
        let bounds = CGSize(width: image.width, height: image.height)
        return MPMediaItemArtwork(boundsSize: bounds) { size in
            let scale = min(1, size.width / bounds.width, size.height / bounds.height)
            let width = max(1, Int((bounds.width * scale).rounded()))
            let height = max(1, Int((bounds.height * scale).rounded()))
            var result = image
            if scale < 1, let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                result = context.makeImage() ?? image
            }
            #if os(macOS)
            return NSImage(cgImage: result, size: .zero)
            #else
            return UIImage(cgImage: result)
            #endif
        }
    }

    func refresh() {
        if let activeViewModel { update(from: activeViewModel) }
    }

    private func updateSkipIntervals(for kind: PlayerKind) {
        let commands = MPRemoteCommandCenter.shared()
        commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: SkipInterval.back.seconds(for: kind))]
        commands.skipForwardCommand.preferredIntervals = [NSNumber(value: SkipInterval.forward.seconds(for: kind))]
    }

    private func configureRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()

        commands.playCommand.isEnabled = true
        commands.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.activeViewModel?.play(manually: true)
            }
            return .success
        }

        commands.pauseCommand.isEnabled = true
        commands.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.activeViewModel?.pause(manually: true)
            }
            return .success
        }

        commands.togglePlayPauseCommand.isEnabled = true
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.activeViewModel?.togglePlayPause()
            }
            return .success
        }

        commands.skipForwardCommand.isEnabled = true
        commands.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? Double(SkipInterval.forward.defaultSeconds)
            Task { @MainActor [weak self] in
                await self?.activeViewModel?.seek(by: interval)
            }
            return .success
        }

        commands.skipBackwardCommand.isEnabled = true
        updateSkipIntervals(for: .video)
        commands.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? Double(SkipInterval.back.defaultSeconds)
            Task { @MainActor [weak self] in
                await self?.activeViewModel?.seek(by: -interval)
            }
            return .success
        }

        commands.changePlaybackPositionCommand.isEnabled = true
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let targetTime = positionEvent.positionTime
            Task { @MainActor [weak self] in
                await self?.activeViewModel?.seek(to: targetTime)
                if let vm = self?.activeViewModel {
                    NowPlayingManager.shared.update(from: vm)
                }
            }
            return .success
        }

        commands.nextTrackCommand.isEnabled = false
        commands.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let vm = self?.activeViewModel else { return }
                // Playlist items use track buttons; chapters are for single files.
                if Self.queue(of: vm) != nil {
                    vm.nextItem()
                    return
                }
                guard let chapter = vm.nextChapter else { return }
                await vm.seek(to: chapter)
            }
            return .success
        }

        commands.previousTrackCommand.isEnabled = false
        commands.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let vm = self?.activeViewModel else { return }
                if Self.queue(of: vm) != nil {
                    vm.previousItem()
                    return
                }
                guard let chapter = vm.previousChapter else { return }
                await vm.seek(to: chapter)
            }
            return .success
        }
    }
}

/// Shared across windows so server back-off applies globally; only validated lyrics persist.
actor LyricsClient {
    static let shared = LyricsClient()
    private let session = URLSession(configuration: .ephemeral)
    private let directory = URL.cachesDirectory.appending(path: "SynchronisedLyrics", directoryHint: .isDirectory)
    private var retryAfter = Date.distantPast
    private var busy = false
    private var cacheGeneration = 0

    func clearCache() throws {
        cacheGeneration &+= 1
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func lookup(_ track: LyricsTrack) async -> SynchronisedLyrics? {
        guard !Task.isCancelled else { return nil }
        let generation = cacheGeneration
        if let cached = track.cachedLyrics(in: directory) { return cached }
        if busy {
            while busy {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
            }
            // Another window may have fetched this song.
            if let cached = track.cachedLyrics(in: directory) { return cached }
        }
        guard !Task.isCancelled, let url = track.lookupURL else { return nil }
        if let data = await fetch(url),
           let lyrics = track.lyrics(from: data, cachingIn: generation == cacheGeneration ? directory : nil) {
            return lyrics
        }
        // Credits/album names often differ slightly; search before giving up.
        var responses: [Data] = []
        for url in track.searchURLs {
            guard !Task.isCancelled else { return nil }
            guard let data = await fetch(url) else { break }
            responses.append(data)
            if track.bestMatch(from: responses)?.isExpectedScript == true { break }
        }
        guard !Task.isCancelled else { return nil }
        return track.bestMatch(from: responses, cachingIn: generation == cacheGeneration ? directory : nil)?.lyrics
    }

    /// Other synchronised matches by title/artist; not cached.
    func search(_ track: LyricsTrack) async -> [LyricsCandidate]? {
        var responses: [Data] = []
        for url in track.searchURLs {
            guard !Task.isCancelled else { return nil }
            // Failed broader search still leaves narrower results.
            guard let data = await fetch(url) else { break }
            responses.append(data)
            if track.isSatisfied(by: track.candidates(from: responses)) { break }
        }
        return responses.isEmpty ? nil : track.candidates(from: responses)
    }

    /// Typed-text results; nil if LRCLIB unreachable.
    func search(text: String, duration: Double) async -> [LyricsCandidate]? {
        guard let url = LyricsCandidate.searchURL(for: text), let data = await fetch(url) else { return nil }
        return LyricsCandidate.results(from: data, closestTo: duration)
    }

    /// One request at a time, honouring server back-off.
    private func fetch(_ url: URL) async -> Data? {
        while busy {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
        }
        guard !Task.isCancelled, Date() >= retryAfter else { return nil }
        busy = true
        defer { busy = false }
        var request = URLRequest(url: url, timeoutInterval: 12)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        request.setValue("VidCore/\(version)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 429 || http.statusCode == 503 {
                let delay = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
                retryAfter = Date().addingTimeInterval(max(1, delay))
                return nil
            }
            guard !Task.isCancelled, http.statusCode == 200, http.mimeType == "application/json",
                  data.count <= 2_000_000 else { return nil }
            return data
        } catch {
            // Lyrics optional; never interrupt playback or log requests containing song tags.
            return nil
        }
    }
}
