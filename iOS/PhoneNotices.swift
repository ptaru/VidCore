import SwiftUI
import VidCoreEngine

/// Glass capsule shared by the phone player's notices.
struct PhoneNoticePill<Content: View>: View {
    var maxWidth: CGFloat = 360
    private let content: Content

    init(maxWidth: CGFloat = 360, @ViewBuilder content: () -> Content) {
        self.maxWidth = maxWidth
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .playbackControlBackground(in: Capsule())
            .frame(maxWidth: maxWidth)
    }
}

private struct PhoneNoticeDismissButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .frame(width: 32, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

struct PhoneWatermarkProgressNotice: View {
    let player: MediaPlayer
    let progress: Double

    var body: some View {
        let fraction = min(max(progress, 0), 1)
        PhoneNoticePill {
            HStack(spacing: 8) {
                ProgressView(value: fraction)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                Text("Removing watermark… \(Int((fraction * 100).rounded()))%")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                Button {
                    player.cancelWatermarkEstimation()
                } label: {
                    Text("Cancel")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 4)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel watermark removal")
            }
        }
    }
}

struct PhoneWatermarkErrorNotice: View {
    let player: MediaPlayer
    let message: String

    var body: some View {
        PhoneNoticePill(maxWidth: 380) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Couldn't remove the watermark")
                        .font(.caption.weight(.semibold))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Button {
                    player.watermarkError = nil
                    player.isSelectingWatermarkRegion = true
                } label: {
                    Text("Try Again")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 4)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityHint("Choose the watermark region again")
                PhoneNoticeDismissButton(systemImage: "xmark", label: "Dismiss") {
                    player.watermarkError = nil
                }
            }
        }
    }
}

/// Reports dropped frames from picture processing without changing it.
struct PhoneProcessingLagNotice: View {
    let lag: ProcessingLag
    let dismiss: () -> Void

    var body: some View {
        PhoneNoticePill(maxWidth: 380) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Video processing isn't keeping up")
                        .font(.caption.weight(.semibold))
                    Text("\(lag.dropPercent)% of frames dropped · \(lag.processing)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                PhoneNoticeDismissButton(
                    systemImage: "xmark",
                    label: "Hide until the processing changes",
                    action: dismiss
                )
            }
        }
    }
}

/// Phone watermark/processing notices and bypass badge, mirroring the Mac stack. Keep mounted
/// while the player is open so a dismissed lag notice stays hidden until processing/file changes.
struct PhoneNoticeStack: View {
    let session: PhoneSession
    /// Top inset inside the player's safe-area frame; nil embeds the stack without positioning.
    var topInset: CGFloat? = 54
    var showsBypassBadge: Bool = true

    @State private var dismissedLagProcessing: String?

    private var player: MediaPlayer { session.player }

    var body: some View {
        notices
    }

    @ViewBuilder
    private var notices: some View {
        let stack = VStack(spacing: 8) {
            if let progress = player.watermarkEstimationProgress {
                PhoneWatermarkProgressNotice(player: player, progress: progress)
                    .transition(.opacity)
            } else if let error = player.watermarkError {
                PhoneWatermarkErrorNotice(player: player, message: error)
                    .transition(.opacity)
            }
            if showsBypassBadge {
                PhoneBypassBadge(player: player)
            }
            if let lag = player.processingLag, lag.processing != dismissedLagProcessing {
                PhoneProcessingLagNotice(lag: lag) {
                    dismissedLagProcessing = lag.processing
                }
                .transition(.opacity)
            }
        }
        .animation(.default, value: player.processingLag)
        .animation(.default, value: player.watermarkError)
        .animation(.default, value: player.watermarkEstimationProgress == nil)
        .animation(.default, value: player.pictureAdjustments.comparison)
        .onChange(of: player.sourceURL) { _, _ in
            dismissedLagProcessing = nil
        }
        if let topInset {
            stack
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, topInset)
        } else {
            stack
        }
    }
}
