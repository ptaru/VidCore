import SwiftUI
import VidCoreEngine

extension PlayerView {
    /// The glass capsule every player message uses.
    func playerNotice(
        symbol: String, tint: Color, title: String, detail: String?, detailLines: Int = 2,
        progress: Double? = nil, action: (title: String, perform: () -> Void)? = nil,
        closeHelp: String, close: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.semibold))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(detailLines)
                        .truncationMode(.middle)
                }
                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .padding(.top, 3)
                }
            }
            // The text shares the bar's width; fixing the bar alone let the row squeeze the text.
            .frame(minWidth: progress == nil ? nil : 260, alignment: .leading)
            if let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
            }
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help(closeHelp)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .playbackControlBackground(in: Capsule())
        .frame(maxWidth: 420)
    }
}
