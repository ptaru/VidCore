import VidCoreEngine
import AVFoundation
import UIKit

#if DEBUG
extension PhoneSession {
    func checkNetworkPlayback(_ url: URL) async {
        try? await Task.sleep(for: .seconds(3))
        guard file == url, !Task.isCancelled else { return }
        let stats = player.videoPresentationStatistics
        print("NetworkCheck playback", player.currentTime, stats.presentedFrames,
              stats.nativeSubmittedFrames, player.canSeek)
        if player.canSeek && player.duration > 12 {
            await player.seek(to: 9)
            try? await Task.sleep(for: .seconds(1))
            guard file == url, !Task.isCancelled else { return }
            print("NetworkCheck seek", player.currentTime, player.videoPresentationStatistics.displayedPresentationTime ?? -1)
        }
        requestClose()
    }

    func checkPlayback() async {
        defer { UIApplication.shared.isIdleTimerDisabled = player.isPlaying }
        UIApplication.shared.isIdleTimerDisabled = true
        try? await Task.sleep(for: .milliseconds(1400))
        let initial = player.videoPresentationStatistics
        print("PhoneCheck", player.videoInfo?.demuxer?.name ?? "?", player.currentTime, initial.nativeSubmittedFrames,
              player.subtitleTracks.count, player.selectedSubtitleTrackIndex, player.currentSubtitle != nil)
        player.pictureAdjustments.brightness = 0.08
        player.pictureAdjustments.processing.sharpen = .low
        await player.seek(to: 0.5)
        for _ in 0..<3 {
            try? await Task.sleep(for: .milliseconds(850))
            let stats = player.videoPresentationStatistics
            print("PhoneCheck processed", player.currentTime, stats.renderMode, stats.metalSubmittedFrames,
                  stats.presentedFrames, stats.displayedPresentationTime ?? -1, stats.droppedFrames)
        }
        player.pause()
        try? await Task.sleep(for: .milliseconds(200))
        await player.seek(to: 2)
        let before = player.currentTime
        await player.stepFrame(.forward)
        print("PhoneCheck step", before, player.currentTime, await player.captureScreenshot(includeSubtitles: true) != nil)
        player.startScrub()
        player.scrub(to: 4.2)
        await player.endScrub()
        print("PhoneCheck scrub", player.currentTime)
        if let file {
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mkv")
            defer { try? FileManager.default.removeItem(at: output) }
            var settings = ExportSettings()
            settings.container = .mkv
            settings.videoCodec = .copy
            settings.range = 0...2
            do {
                _ = try await MediaExporter(source: file, output: output, settings: settings).run { _ in }
                print("PhoneCheck export", await MediaExporter.source(of: output)?.duration ?? -1)
            } catch { print("PhoneCheck export failed", error) }
            settings.videoCodec = .h264
            settings.audio = .none
            settings.picture = player.pictureAdjustments
            settings.range = 0...1
            do {
                _ = try await MediaExporter(source: file, output: output, settings: settings).run { _ in }
                print("PhoneCheck encode", await MediaExporter.source(of: output)?.videoCodecName ?? "?")
            } catch { print("PhoneCheck encode failed", error) }
        }
        player.pictureAdjustments = .init()
        guard let file else { return }
        await testStream(file)
        await testASS()
        for name in ["hevc-main10-hdr10.mkv", "av1-hierarchical.mkv", "vp9-profile2-hlg.webm",
                     "mpeg2-interlaced.mkv", "watermark-overlay.mp4", "hevc-srt.mkv"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: nil) else { continue }
            await player.close()
            do {
                try await player.load(url: url, titleID: nil, discoverSidecarSubtitles: false)
                if name == "watermark-overlay.mp4" {
                    UserShaderLibrary.prepareDirectory()
                    player.pictureAdjustments.processing.userShaders = ["Sharpen.metal"]
                } else {
                    player.pictureAdjustments = .init()
                }
                player.play()
                try await Task.sleep(for: .milliseconds(1000))
                let stats = player.videoPresentationStatistics
                print("PhoneCheck", name, player.videoInfo?.demuxer?.name ?? "?",
                      stats.decodedFrames, stats.nativeSubmittedFrames, stats.metalSubmittedFrames,
                      stats.displayedPresentationTime ?? -1, stats.processingChain)
            } catch { print("PhoneCheck failed", name, error) }
        }
    }
    private func testASS() async {
        guard let decoder = player.decoder else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ass")
        defer { try? FileManager.default.removeItem(at: url) }
        let script = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica,18,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,8,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:05.80,Default,,0,0,0,,VidCore subtitle check

        """
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            let failures = await player.loadExternalSubtitles([url], for: decoder, activate: true, secondary: true)
            await player.seek(to: 1)
            try await Task.sleep(for: .milliseconds(400))
            print("PhoneCheck dual subtitles", failures, player.currentSubtitle != nil, player.currentSecondarySubtitle?.isASS == true)
        } catch { print("PhoneCheck subtitles failed", error) }
    }

    private func testStream(_ url: URL) async {
        let config = AirPlayStreamConfiguration(sourceURL: url, duration: player.duration,
            subtitleTracks: player.airPlaySubtitleTracks, warmsEncodedFallback: false)
        let server = AirPlaySession(configuration: config)
        do {
            let local = try await server.start(loopbackOnly: true)
            let (playlist, _) = try await URLSession.shared.data(from: local)
            let receiver = AVPlayer(url: local)
            receiver.isMuted = true
            receiver.allowsExternalPlayback = false
            receiver.play()
            let deadline = ContinuousClock.now + .seconds(8)
            while receiver.currentTime().seconds < 0.25, receiver.currentItem?.status != .failed, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            print("PhoneCheck HLS", String(decoding: playlist.prefix(7), as: UTF8.self), receiver.currentTime().seconds,
                  receiver.currentItem?.error?.localizedDescription ?? "no error")
            receiver.pause()
            receiver.replaceCurrentItem(with: nil)
        } catch { print("PhoneCheck HLS failed", error) }
        await server.stop()
    }
}
#endif
