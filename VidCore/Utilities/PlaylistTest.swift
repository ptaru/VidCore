import AppKit
import Foundation
import VidCoreEngine

/// `--playlist-test <n>`: lets `n` playlist items end by themselves and reports each hand-over:
/// how long from the end of one item to the next item's first picture, and whether the window
/// ever showed no picture in between.
@MainActor
enum PlaylistTest {
    struct Transition: Encodable {
        var from: String
        var to: String?
        /// From the outgoing item finishing to the incoming item's first picture.
        var secondsToFirstFrame: Double?
        /// Polls (every 4 ms) at which neither player had a picture on screen.
        var blankPolls: Int
        var upNextShown: Bool
    }

    struct Report: Encodable {
        var transitions: [Transition]
    }

    static func run(_ context: PlayerWindowContext, transitions count: Int, output: URL?) async {
        let playlist = context.playlist
        var results: [Transition] = []
        for _ in 0..<count {
            guard let viewModel = context.viewModel, let fromID = playlist.currentID,
                  let from = playlist.current?.title else { break }
            await waitUntil(timeout: 10) { viewModel.player.hasCurrentFrame && viewModel.duration > 0 }
            // Twelve seconds from the end, so the Up Next card has its full lead.
            await viewModel.seek(to: max(0, viewModel.duration - 12))
            viewModel.play()
            var upNextShown = false
            await waitUntil(timeout: 20) {
                let remaining = viewModel.duration - viewModel.currentTime
                if remaining <= 10, remaining > 0, playlist.nextItem != nil { upNextShown = true }
                return viewModel.playbackState == .finished || playlist.currentID != fromID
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
            let elapsed = ContinuousClock.now - ended
            let arrived = playlist.currentID != fromID
            results.append(Transition(
                from: from, to: arrived ? playlist.current?.title : nil,
                secondsToFirstFrame: arrived ? Double(elapsed.components.attoseconds) / 1e18 + Double(elapsed.components.seconds) : nil,
                blankPolls: blank, upNextShown: upNextShown))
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
