import SwiftUI
import VidCoreEngine

extension PlayerView {
    var airPlayOverlay: some View {
        VStack(spacing: 12) {
            Image(systemName: "airplayvideo")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("Streaming via AirPlay")
                .font(.headline)
            Button("Disconnect") {
                viewModel.airPlay.disconnect()
            }
            .buttonStyle(.bordered)
        }
        .padding(24)
        .playbackControlBackground(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func playerNotice(
        symbol: String, tint: Color, title: String, detail: String?, detailLines: Int = 2,
        progress: Double? = nil, action: (title: String, perform: () -> Void)? = nil,
        closeHelp: String, close: @escaping () -> Void
    ) -> some View {
        PlayerNoticePill {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                PlayerNoticeText(
                    title: title,
                    detail: detail,
                    detailLines: detailLines,
                    progress: progress
                )
                // The text shares the bar's width; fixing the bar alone let the row squeeze the text.
                .frame(minWidth: progress == nil ? nil : 260, alignment: .leading)
                if let action {
                    PlayerNoticeActionButton(action.title, action: action.perform)
                }
                PlayerNoticeDismissButton(label: "Close", help: closeHelp, action: close)
            }
        }
    }
}
