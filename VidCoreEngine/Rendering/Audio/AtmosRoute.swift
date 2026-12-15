import AVFoundation
import os

/// The APAC feed carries sound; a looping silent JOC programme requests the system Atmos
/// route, which APAC alone does not select. Playback state can arrive before the first
/// packet or concurrently with a flush.
final class AtmosRoute: Sendable {
    private struct State {
        var playing = false
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func setPlaying(_ playing: Bool) {
        state.withLock {
            $0.playing = playing
            $0.player?.rate = playing ? 1 : 0
        }
    }

    #if os(macOS)
    func start(device: String?) {
        guard let url = Bundle(for: AtmosRoute.self).url(forResource: "AtmosSilence", withExtension: "mp4")
        else { return }
        let player = AVQueuePlayer()
        player.audioOutputDeviceUniqueID = device
        let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        state.withLock {
            $0.player = player
            $0.looper = looper
            if $0.playing { player.play() }
        }
    }

    func route(to uid: String) {
        state.withLock { $0.player?.audioOutputDeviceUniqueID = uid }
    }

    #endif

    func stop() {
        state.withLock {
            $0.player?.pause()
            $0.looper?.disableLooping()
            $0.player?.removeAllItems()
            $0.looper = nil
            $0.player = nil
        }
    }
}
