import SwiftUI
import VidCoreEngine

extension ExportSettings {
    func makesText(_ source: ExportTextSubtitle.Source) -> Bool {
        textSubtitles.contains { $0.source == source }
    }

    mutating func setMakesText(_ makes: Bool, _ source: ExportTextSubtitle.Source) {
        textSubtitles.removeAll { $0.source == source }
        if makes { textSubtitles.append(ExportTextSubtitle(source)) }
    }

    @MainActor mutating func prepareTextSubtitles(from player: MediaPlayer, file: URL) {
        var speech = SpeechSubtitleSettings.options(for: file)
        speech.schedule = .wholeFile
        self.speech = speech
        if player.generatedSubtitleTrackID != nil,
            player.audioTracks.indices.contains(player.selectedAudioTrackIndex)
        {
            let audio = player.audioTracks[player.selectedAudioTrackIndex]
            if audio.sourceURL == nil { setMakesText(true, .speech(audioStreamIndex: audio.streamIndex)) }
        }
    }
}

struct ExportTextSubtitleSection: View {
    @Binding var settings: ExportSettings
    let audioTracks: [AudioTrackInfo]
    let subtitleTracks: [SubtitleTrackInfo]

    private var bitmapTracks: [SubtitleTrackInfo] { subtitleTracks.filter(\.isBitmap) }
    private var speechTracks: [AudioTrackInfo] { SpeechSubtitleSettings.isSupported ? audioTracks : [] }

    var body: some View {
        if !speechTracks.isEmpty || !bitmapTracks.isEmpty {
            Section {
                ForEach(speechTracks, id: \.streamIndex) { track in
                    toggle("From speech: \(track.displayName)", .speech(audioStreamIndex: track.streamIndex))
                }
                ForEach(bitmapTracks, id: \.streamIndex) { track in
                    toggle("Recognise text: \(track.displayName)", .recognised(subtitleStreamIndex: track.streamIndex))
                }
            } header: {
                Text("Text Subtitles")
            } footer: {
                Text("Added as text tracks that any player can show or search. Only the exported range is transcribed or recognised, and subtitles already made during playback are reused.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func toggle(_ title: String, _ source: ExportTextSubtitle.Source) -> some View {
        Toggle(title, isOn: Binding(
            get: { settings.makesText(source) },
            set: { settings.setMakesText($0, source) }))
    }
}
