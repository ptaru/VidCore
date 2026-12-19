import SwiftUI

extension PlayerView {
    /// The playlist's message (end of list, item skipped, shuffle or repeat changed).
    @ViewBuilder var playlistNotice: some View {
        if let notice = viewModel.playlist?.notice, !viewModel.isHandingOver {
            playerNotice(symbol: notice.symbol, tint: .secondary, title: notice.title, detail: notice.detail,
                         closeHelp: "Dismiss") { viewModel.playlist?.dismissNotice() }
                .transition(.opacity)
        }
    }
}

extension EnvironmentValues {
    /// Width of a panel floating over the video's trailing side, which the player's controls keep clear of.
    @Entry var playerOverlayTrailingInset: CGFloat = 0
}
