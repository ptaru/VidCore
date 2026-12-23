import AppKit
import Foundation
import VidCoreEngine

/// `--playlist-test <n>`: lets `n` items end naturally and reports hand-over latency and blank polls between.
@MainActor
enum PlaylistTest {
    struct Transition: Encodable {
        var from: String
        var to: String?
        /// Outgoing end to incoming first picture.
        var secondsToFirstFrame: Double?
        /// 4 ms polls where neither player had a picture.
        var blankPolls: Int
        var upNextShown: Bool
        /// With `--airplay`: next item also cast.
        var isCasting: Bool
    }

    struct Report: Encodable {
        var transitions: [Transition]
    }

    static func run(_ context: PlayerWindowContext, transitions count: Int, airPlay: Bool = false, output: URL?) async {
        let playlist = context.playlist
        if airPlay {
            do {
                try await context.viewModel?.airPlay.startLocalSession(showWindow: false, loopbackOnly: true)
            } catch {
                print("playlist test: AirPlay failed to start: \(error.localizedDescription)")
            }
        }
        var results: [Transition] = []
        for _ in 0..<count {
            guard let viewModel = context.viewModel, let fromID = playlist.currentID,
                  let from = playlist.current?.title else { break }
            await waitUntil(timeout: 10) { viewModel.player.hasCurrentFrame && viewModel.duration > 0 }
            // Seek to 12 s before end so Up Next card gets full lead.
            await viewModel.seek(to: max(0, viewModel.duration - 12))
            viewModel.play()
            var upNextShown = false
            await waitUntil(timeout: 20) {
                let remaining = viewModel.duration - viewModel.currentTime
                if remaining <= 10, remaining > 0, playlist.nextItem != nil { upNextShown = true }
                return viewModel.playbackState == .finished || viewModel.airPlay.isFinished || playlist.currentID != fromID
            }
            let ended = ContinuousClock.now
            var blank = 0
            await waitUntil(timeout: 20) {
                let incoming = context.viewModel
                let showsPicture = context.isHandingOver
                    || (incoming.map { $0 !== viewModel && $0.player.hasCurrentFrame } ?? false)
                if !showsPicture, incoming !== viewModel { blank += 1 }
                return playlist.currentID != fromID && !context.isHandingOver
                    && incoming.map { $0 !== viewModel && $0.player.hasCurrentFrame } == true
            }
            if airPlay { await waitUntil(timeout: 10) { context.viewModel?.isPlaying == true } }
            let elapsed = ContinuousClock.now - ended
            let arrived = playlist.currentID != fromID
            results.append(Transition(
                from: from, to: arrived ? playlist.current?.title : nil,
                secondsToFirstFrame: arrived ? Double(elapsed.components.attoseconds) / 1e18 + Double(elapsed.components.seconds) : nil,
                blankPolls: blank, upNextShown: upNextShown,
                isCasting: context.viewModel?.airPlay.isActive == true && context.viewModel?.isPlaying == true))
            guard arrived else { break }
        }
        let line = "playlist test: " + results.map {
            String(format: "%@ → %@ %.2fs blank %d", $0.from, $0.to ?? "—", $0.secondsToFirstFrame ?? -1, $0.blankPolls)
        }.joined(separator: "; ")
        PlaybackStatsRecorder.write(Report(transitions: results), line: line, what: "playlist test", to: output)
        NSApp.terminate(nil)
    }

    private static func waitUntil(timeout: Double, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(4))
        }
    }
}
