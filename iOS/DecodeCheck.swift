#if DEBUG
import VidCoreEngine
import Foundation
import VideoToolbox

extension PhoneSession {
    func checkDecoding() async {
        print("DecodeCheck AV1 supported", VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1))
        let folder = URL.cachesDirectory.appendingPathComponent("VidCoreDecodeCheck")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let samples = ["av1-hierarchical.mkv", "hevc-srt.mkv"].compactMap { Bundle.main.url(forResource: $0, withExtension: nil) }
        for url in samples + files {
            for enabled in [true, false] {
                var hardware = HardwareCodecs()
                hardware.decodeAV1 = enabled
                hardware.decodeH264 = enabled
                hardware.decodeHEVC = enabled
                do {
                    let decoder = try MediaDecoder(url: url, hardware: hardware)
                    defer { decoder.close() }
                    let frame = try await decoder.seek(to: 0.25)
                    print("DecodeCheck", url.lastPathComponent, enabled, decoder.videoInfo.decoderName ?? "?",
                          frame == nil ? "no-frame" : await decoder.activeDecodePath(), frame?.presentationTime ?? -1)
                } catch {
                    print("DecodeCheck", url.lastPathComponent, enabled, error)
                }
            }
            do {
                try await player.load(url: url, playlistID: nil, discoverSidecarSubtitles: false)
                player.play()
                try await Task.sleep(for: .milliseconds(650))
                await player.seek(to: 0.25)
                try await Task.sleep(for: .milliseconds(700))
                let stats = player.videoPresentationStatistics
                print("DecodeCheck playback", url.lastPathComponent, player.videoInfo?.demuxer?.name ?? "?",
                      await player.decoder?.activeDecodePath() ?? "none", player.currentTime,
                      stats.decodedFrames, stats.nativeSubmittedFrames, stats.metalSubmittedFrames, stats.droppedFrames)
            } catch {
                print("DecodeCheck playback", url.lastPathComponent, error)
            }
            await player.close()
        }
        print("DecodeCheck done")
    }
}
#endif
