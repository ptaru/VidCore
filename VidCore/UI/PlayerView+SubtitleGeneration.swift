import SwiftUI
import VidCoreEngine

extension PlayerView {
    /// Progress of subtitles being generated from speech, or why generation stopped.
    @ViewBuilder
    var subtitleGenerationNotices: some View {
        if let error = viewModel.player.speechSubtitleError {
            playerNotice(
                symbol: "exclamationmark.triangle.fill", tint: .yellow,
                title: "Subtitles couldn’t be generated", detail: error,
                closeHelp: "Dismiss"
            ) { viewModel.player.dismissSubtitleGenerationError() }
            .transition(.opacity)
        } else if let progress = viewModel.player.speechSubtitleProgress, progress.showsNotice,
            !hidesSubtitleGenerationNotice
        {
            subtitleGenerationNotice(progress)
                .transition(.opacity)
        }
    }

    private func subtitleGenerationNotice(_ progress: SpeechSubtitleProgress) -> some View {
        let (title, detail, fraction) = progress.notice
        return playerNotice(
            symbol: "waveform", tint: .accentColor, title: title, detail: detail, detailLines: 1,
            progress: fraction,
            action: ("Stop", { viewModel.player.cancelSubtitleGeneration() }),
            closeHelp: "Hide; subtitles keep generating"
        ) {
            hidesSubtitleGenerationNotice = true
        }
    }
}
