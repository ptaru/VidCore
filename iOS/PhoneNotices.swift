import SwiftUI
import VidCoreEngine

struct PhoneWatermarkProgressNotice: View {
    let player: MediaPlayer
    let progress: Double

    var body: some View {
        let fraction = min(max(progress, 0), 1)
        PlayerNoticePill {
            HStack(spacing: 8) {
                ProgressView(value: fraction)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                Text("Removing watermark… \(Int((fraction * 100).rounded()))%")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                PlayerNoticeActionButton("Cancel") {
                    player.cancelWatermarkEstimation()
                }
                .accessibilityLabel("Cancel watermark removal")
            }
        }
    }
}

struct PhoneWatermarkErrorNotice: View {
    let player: MediaPlayer
    let message: String

    var body: some View {
        PlayerNoticePill(maxWidth: 380) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                PlayerNoticeText(title: "Couldn't remove the watermark", detail: message)
                PlayerNoticeActionButton("Try Again") {
                    player.watermarkError = nil
                    player.isSelectingWatermarkRegion = true
                }
                .accessibilityHint("Choose the watermark region again")
                PlayerNoticeDismissButton(label: "Dismiss") {
                    player.watermarkError = nil
                }
            }
        }
    }
}

struct PhoneProcessingLagNotice: View {
    let lag: ProcessingLag
    let dismiss: () -> Void

    var body: some View {
        PlayerNoticePill(maxWidth: 380) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                PlayerNoticeText(
                    title: "Video processing isn't keeping up",
                    detail: "\(lag.dropPercent)% of frames dropped · \(lag.processing)"
                )
                PlayerNoticeDismissButton(label: "Hide", action: dismiss)
            }
        }
    }
}

struct PhoneSubtitleGenerationNotice: View {
    let player: MediaPlayer
    let progress: SpeechSubtitleProgress
    let hide: () -> Void

    var body: some View {
        let notice = progress.notice
        PlayerNoticePill(maxWidth: 380) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(notice.title)
                        .font(.caption.weight(.semibold))
                    Text(notice.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                    ProgressView(value: notice.fraction ?? 0)
                        .opacity(notice.fraction == nil ? 0 : 1)
                }
                .frame(minWidth: 180, alignment: .leading)
                .padding(.vertical, 6)
                PlayerNoticeActionButton("Stop") {
                    player.cancelSubtitleGeneration()
                }
                .accessibilityLabel("Stop generating subtitles")
                PlayerNoticeDismissButton(label: "Hide", action: hide)
                    .accessibilityHint("Subtitles keep generating")
            }
        }
    }
}

struct PhoneSubtitleGenerationErrorNotice: View {
    let player: MediaPlayer
    let message: String

    var body: some View {
        PlayerNoticePill(maxWidth: 380) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                PlayerNoticeText(title: "Subtitles couldn’t be generated", detail: message)
                PlayerNoticeDismissButton(label: "Dismiss") {
                    player.dismissSubtitleGenerationError()
                }
            }
        }
    }
}

struct PhoneUpNextNotice: View {
    let session: PhoneSession
    @AppStorage(Self.key) private var showUpNext = true
    @State private var dismissedItem: Playlist.Item.ID?

    static let key = "playlistShowUpNext"
    private static let lead = 10.0
    private static let preparationLead = 20.0

    var body: some View {
        let playlist = session.playlist
        let remaining = session.duration - session.currentTime
        let nearEnd = session.file?.isFileURL == true && session.duration > 30
            && remaining > 0 && remaining <= Self.preparationLead
        let next = nearEnd && !playlist.loopsCurrentItem ? playlist.nextItem : nil
        let shows = showUpNext && next != nil && session.isPlaying && remaining <= Self.lead
            && dismissedItem != playlist.currentID
            && !session.isTrimming && !session.discMenuActive && !session.warnsAboutEdits
        VStack(spacing: 0) {
            if shows, let next {
                notice(next, progress: remaining / Self.lead)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: shows)
        .onChange(of: playlist.currentID) { dismissedItem = nil }
        // Twenty seconds out, ready the next item (see `PlaylistPreparation`).
        .task(id: next?.id) {
            guard let next else { return }
            let start = PhonePlaybackHistory.shared.savedPosition(for: next.url) ?? 0
            if await !PlaylistPreparation.prepare(next.url, at: start), !Task.isCancelled {
                playlist.update(next.id, isMissing: true)
            }
        }
    }

    private func notice(_ next: Playlist.Item, progress: Double) -> some View {
        PlayerNoticePill {
            HStack(spacing: 10) {
                PlaylistThumbnail(url: next.url)
                    .frame(width: PlaylistLoader.kind(of: next.url) == .audio ? 32 : 57, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Up Next").font(.caption).foregroundStyle(.secondary)
                    Text(next.title).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
                Button {
                    _ = session.playlist.advance(.user)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.caption)
                        .frame(width: 26, height: 26)
                        .overlay {
                            Circle().stroke(.quaternary, lineWidth: 2)
                            Circle().trim(from: 0, to: progress)
                                .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Play now")
                PlayerNoticeDismissButton(label: "Don’t play next") {
                    dismissedItem = session.playlist.currentID
                    session.playlist.holdsAtEnd = session.playlist.currentID
                }
            }
            .padding(.vertical, 4)
        }
    }
}

struct PhoneNoticeStack: View {
    let session: PhoneSession
    /// Top inset inside the player's safe-area frame; nil embeds the stack without positioning.
    var topInset: CGFloat? = PlayerControlsMetrics.topOverlayInset
    var showsBypassBadge: Bool = true

    @State private var dismissedLagProcessing: String?
    @State private var hidesSubtitleGeneration = false

    private var player: MediaPlayer { session.player }

    var body: some View {
        notices
    }

    @ViewBuilder
    private var notices: some View {
        let stack = VStack(spacing: 8) {
            PhoneUpNextNotice(session: session)
            if let notice = session.playlist.notice {
                PlayerNoticePill(maxWidth: 380) {
                    HStack(spacing: 8) {
                        Image(systemName: notice.symbol).foregroundStyle(.secondary)
                        PlayerNoticeText(title: notice.title, detail: notice.detail)
                        PlayerNoticeDismissButton(label: "Dismiss") { session.playlist.dismissNotice() }
                    }
                }
                .transition(.opacity)
            }
            if let progress = player.watermarkEstimationProgress {
                PhoneWatermarkProgressNotice(player: player, progress: progress)
                    .transition(.opacity)
            } else if let error = player.watermarkError {
                PhoneWatermarkErrorNotice(player: player, message: error)
                    .transition(.opacity)
            }
            if let error = player.speechSubtitleError {
                PhoneSubtitleGenerationErrorNotice(player: player, message: error)
                    .transition(.opacity)
            } else if let progress = player.speechSubtitleProgress, progress.showsNotice, !hidesSubtitleGeneration {
                PhoneSubtitleGenerationNotice(player: player, progress: progress) {
                    hidesSubtitleGeneration = true
                }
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
        .animation(.default, value: session.playlist.notice)
        .animation(.default, value: player.processingLag)
        .animation(.default, value: player.watermarkError)
        .animation(.default, value: player.speechSubtitleError)
        .animation(.default, value: player.isGeneratingSubtitles)
        .onChange(of: player.isGeneratingSubtitles) { _, _ in
            hidesSubtitleGeneration = false
        }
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
