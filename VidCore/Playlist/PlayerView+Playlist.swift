import SwiftUI

extension PlayerView {
    @ViewBuilder var playlistNotice: some View {
        if let notice = viewModel.playlist?.notice, !viewModel.isHandingOver {
            playerNotice(symbol: notice.symbol, tint: .secondary, title: notice.title, detail: notice.detail,
                         closeHelp: "Dismiss") { viewModel.playlist?.dismissNotice() }
                .transition(.opacity)
        }
    }
}

extension PlayerViewModel {
    /// Takes over previous item's cast; previous player gets an idle controller its cleanup closes.
    func takeOverAirPlay(from previous: PlayerViewModel) {
        guard previous.airPlay.isActive else { return }
        let controller = previous.airPlay
        previous.airPlay = AirPlayController(viewModel: previous)
        airPlay.close()
        airPlay = controller
        controller.handOver(to: self)
    }
}

extension EnvironmentValues {
    /// Width of the trailing overlay panel the controls keep clear of.
    @Entry var playerOverlayTrailingInset: CGFloat = 0
}
