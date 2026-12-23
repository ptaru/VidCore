import SwiftUI
import VidCoreEngine

struct PlayerNoticePill<Content: View>: View {
    var maxWidth: CGFloat = PlayerNoticeMetrics.defaultMaxWidth
    var minHeight: CGFloat? = PlayerNoticeMetrics.minHeight
    private let content: Content

    init(
        maxWidth: CGFloat = PlayerNoticeMetrics.defaultMaxWidth,
        minHeight: CGFloat? = PlayerNoticeMetrics.minHeight,
        @ViewBuilder content: () -> Content
    ) {
        self.maxWidth = maxWidth
        self.minHeight = minHeight
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, minHeight == nil ? 7 : 0)
            .frame(minHeight: minHeight)
            .playbackControlBackground(in: Capsule())
            .frame(maxWidth: maxWidth)
    }
}

enum PlayerNoticeMetrics {
    #if os(iOS)
    static let defaultMaxWidth: CGFloat = 360
    static let minHeight: CGFloat? = 44
    #else
    static let defaultMaxWidth: CGFloat = 420
    static let minHeight: CGFloat? = nil
    #endif
}

struct PlayerNoticeText: View {
    let title: String
    var detail: String? = nil
    var detailLines: Int = 2
    var titleLines: Int? = nil
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(titleLines)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(detailLines)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
            }
            if let progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .padding(.top, 3)
            }
        }
    }
}

/// A text action in a notice capsule; iOS keeps a 44-point touch target.
struct PlayerNoticeActionButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                #if os(iOS)
                .padding(.horizontal, 4)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.borderless)
    }
}

struct PlayerBypassBadge: View {
    var body: some View {
        Text("Original")
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .playbackControlBackground(in: Capsule())
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}

/// Dismiss button for a notice capsule, with a 44-point touch target on iOS and a tooltip on macOS.
struct PlayerNoticeDismissButton: View {
    var systemImage: String = "xmark"
    let label: String
    var help: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                #if os(iOS)
                .frame(width: 32, height: 44)
                .contentShape(Rectangle())
                #else
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.borderless)
        #if os(macOS)
        .help(help ?? label)
        #endif
        .accessibilityLabel(label)
    }
}
