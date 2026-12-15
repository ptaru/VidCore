import AVFoundation
import os
import VidCoreEngine

extension AirPlayController {
    /// Mirrors the receiver's subtitle choice into the player, mapping the forced
    /// "off" track back to off.
    func followReceiverSubtitleSelection(of item: AVPlayerItem) async {
        guard isActive, item === avPlayer.currentItem, let player = viewModel?.player,
              let info = active?.info, !info.subtitleRenditions.isEmpty,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              item === avPlayer.currentItem
        else { return }
        let name = await item.currentMediaSelection.selectedMediaOption(in: group)?.loadPlaylistName()
        let rendition = name.flatMap { name in info.subtitleRenditions.first { $0.name == name } }
        let index = AirPlaySubtitleMapping.subtitleIndex(
            forPlaylistName: name, tracks: player.subtitleTracks,
            currentIndex: player.selectedSubtitleTrackIndex, info: info)
        guard index != player.selectedSubtitleTrackIndex else { return }
        Self.logger.info("AirPlay receiver chose subtitles \(rendition?.id ?? "off", privacy: .public)")
        // Recorded first, so the player's change isn't sent back to the receiver.
        lastSubtitleTrackIndex = index
        await player.selectSubtitleTrack(at: index)
    }

    /// Shows the player's subtitle track on the receiver by switching renditions only.
    /// With subtitles off, a forced track in the audio's language still shows.
    func applySubtitleSelection() async {
        guard let player = viewModel?.player else { return }
        let index = player.selectedSubtitleTrackIndex
        lastSubtitleTrackIndex = index
        guard let item = avPlayer.currentItem, let info = active?.info,
              !info.subtitleRenditions.isEmpty,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              item === avPlayer.currentItem
        else { return }
        let rendition = AirPlaySubtitleMapping.rendition(
            forPlayerIndex: index, tracks: player.subtitleTracks, info: info)
        // displayName is the language; the playlist's NAME, unique in the group, comes as metadata.
        let option = await AirPlaySubtitleMapping.option(for: rendition, in: group)
        guard item === avPlayer.currentItem, index == player.selectedSubtitleTrackIndex else { return }
        item.select(option, in: group)
        Self.logger.info("AirPlay subtitles: \(rendition?.id ?? "off", privacy: .public)")
    }
}
