import Foundation
import MediaPlayer
import VidCoreEngine

@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var activeViewModel: PlayerViewModel?

    private init() {
        configureRemoteCommands()
    }

    func activate(_ viewModel: PlayerViewModel) {
        guard !viewModel.didCleanup else { return }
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
        #if os(macOS)
        let playlist = viewModel.playlist.flatMap { $0.count > 1 ? $0 : nil }
        if let item = playlist?.current, item.url == viewModel.url.standardizedFileURL { title = item.title }
        #endif
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: viewModel.isPlaying ? rate : 0.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: viewModel.currentTime.isFinite ? max(0, viewModel.currentTime) : 0.0,
        ]
        // A looping disc menu clip has no meaningful timeline; show the menu instead.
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
        #if os(macOS)
        if let playlist, let index = playlist.currentIndex {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = playlist.count
        }
        #endif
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
        #if os(macOS)
        commands.nextTrackCommand.isEnabled = hasChapters || (!inDiscMenu && playlist?.hasNext == true)
        commands.previousTrackCommand.isEnabled = hasChapters || (!inDiscMenu && playlist != nil)
        #else
        commands.nextTrackCommand.isEnabled = hasChapters
        commands.previousTrackCommand.isEnabled = hasChapters
        #endif
        commands.skipForwardCommand.isEnabled = !inDiscMenu
        commands.skipBackwardCommand.isEnabled = !inDiscMenu
        commands.changePlaybackPositionCommand.isEnabled = !inDiscMenu
    }

    func deactivate(_ viewModel: PlayerViewModel) {
        guard activeViewModel === viewModel else { return }
        activeViewModel = nil
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        #if os(macOS)
        center.playbackState = .stopped
        #endif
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
        commands.skipForwardCommand.preferredIntervals = [5]
        commands.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 5
            Task { @MainActor [weak self] in
                await self?.activeViewModel?.seek(by: interval)
            }
            return .success
        }

        commands.skipBackwardCommand.isEnabled = true
        commands.skipBackwardCommand.preferredIntervals = [5]
        commands.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 5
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
                #if os(macOS)
                // A playlist's items take the track buttons; chapters are for single files.
                if let playlist = vm.playlist, playlist.count > 1 {
                    vm.nextItem()
                    return
                }
                #endif
                guard let chapter = vm.nextChapter else { return }
                await vm.seek(to: chapter)
            }
            return .success
        }

        commands.previousTrackCommand.isEnabled = false
        commands.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let vm = self?.activeViewModel else { return }
                #if os(macOS)
                if let playlist = vm.playlist, playlist.count > 1 {
                    vm.previousItem()
                    return
                }
                #endif
                guard let chapter = vm.previousChapter else { return }
                await vm.seek(to: chapter)
            }
            return .success
        }
    }
}
