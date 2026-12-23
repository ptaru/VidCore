#if DEBUG
import VidCoreEngine
import Foundation
import UIKit
import AVFoundation
import MediaCore
import VideoToolbox

extension PhoneSession {
    /// `--stem-timing`: separates two minutes of synthetic audio per model and prints median step timings.
    @concurrent nonisolated static func checkStemTiming() async {
        // The console is a pipe, so flush or nothing shows until the app exits.
        defer { fflush(stdout) }
        print("StemTiming started")
        fflush(stdout)
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)
            else { return print("StemTiming failed: no audio format") }
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<2 {
                for i in 0..<44_100 {
                    buffer.floatChannelData?[channel][i] = 0.3 * sinf(Float(i) * 0.06) + Float.random(in: -0.1...0.1)
                }
            }
            do {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16
                ]
                let file = try AVAudioFile(forWriting: url, settings: settings)
                for _ in 0..<120 { try file.write(from: buffer) }
            }
            let models = await StemPreferences.scan().filter(\.isUsable)
            guard !models.isEmpty else { return print("StemTiming unavailable: install a separation model") }
            for info in models {
                let separator = try StemSeparator(model: info, url: url, audioStreamIndex: 0)
                let began = ContinuousClock.now
                let result = try await separator.separateFile(from: 0, to: nil) { _, _, _, _, _ in }
                let elapsed = (ContinuousClock.now - began).components
                let timings = await separator.chunkTimings
                guard !timings.isEmpty else { continue }
                func median(_ value: (StemChunkTiming) -> Double) -> String {
                    String(format: "%.1f", timings.map(value).sorted()[timings.count / 2] * 1000)
                }
                print("StemTiming", info.name, result.computeUnits, "chunks", timings.count,
                      "ms: read", median(\.read), "encode", median(\.encode), "predict", median(\.predict),
                      "decode", median(\.decode), "total", median(\.total),
                      "| whole run with model load s", Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18,
                      "thermal", ProcessInfo.processInfo.thermalState.rawValue)
                fflush(stdout)
            }
            print("StemTiming done")
        } catch {
            print("StemTiming failed", error)
        }
    }

    /// `--karaoke-check`: exercises Karaoke/mic during local playback on a physical device.
    static func checkKaraoke() async {
        let player = MediaPlayer()
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            guard let model = await StemPreferences.scan().first(where: { $0.isUsable }),
                  let stem = model.manifest?.stemNames.first(where: { ["vocal", "vocals"].contains($0.lowercased()) }),
                  let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)
            else { return print("KaraokeCheck unavailable: install a vocal model") }
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<2 { buffer.floatChannelData?[channel].update(repeating: 0, count: 44_100) }
            do {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16
                ]
                let file = try AVAudioFile(forWriting: url, settings: settings)
                for _ in 0..<60 { try file.write(from: buffer) }
            }
            try await activateAudioSession()
            await player.enableKaraokeProbe()
            player.setStemModel(model)
            try await player.load(url: url)
            player.play()
            for _ in 0..<50 {
                if player.currentTime > 0.3 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let start = player.currentTime
            player.setStemLevels(StemLevels(gains: [stem: 0.064]), fadingIn: stem)
            print("KaraokeCheck started", start, player.stemUnavailableReason ?? model.name)
            for i in 0..<450 {
                if i % 50 == 10 {
                    print("KaraokeCheck progress", player.currentTime, String(describing: player.stemProgress?.phase),
                          player.stemsReady(at: player.currentTime), String(describing: player.presentedStemGain(stem)))
                }
                if player.stemsReady(at: player.currentTime), player.presentedStemGain(stem) == nil { break }
                if player.stemError != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let covered = player.stemsReady(at: player.currentTime) && player.presentedStemGain(stem) == nil
            let session = AVAudioSession.sharedInstance()
            print("KaraokeCheck IO ms", session.ioBufferDuration * 1000, "route latency ms", session.outputLatency * 1000)
            var delays: [Double] = []
            let levels: [Float] = [0.25, 0.8, 0, 0.5, 0.125, 0.75]
            for gain in levels + levels {
                if let ms = try await player.measureKaraokeGain(gain, stem: stem) { delays.append(ms) }
            }
            let playing = await player.karaokeSkew()
            print("KaraokeCheck mixer ms", delays, "skew", playing as Any)
            var holds = [try await player.measureClockHold()]
            player.pause()
            try await Task.sleep(for: .milliseconds(300))
            player.play()
            try await Task.sleep(for: .milliseconds(600))
            let resumed = await player.karaokeSkew()
            holds.append(try await player.measureClockHold())
            await player.seek(to: 8)
            try await Task.sleep(for: .seconds(1))
            let sought = await player.karaokeSkew()
            holds.append(try await player.measureClockHold())
            let postSeek = try await player.measureKaraokeGain(0.3, stem: stem)
            print("KaraokeCheck resume/seek skew", resumed as Any, sought as Any, "post-seek ms", postSeek as Any)
            player.playbackRate = 1.5
            try await Task.sleep(for: .milliseconds(700))
            let faster = await player.karaokeSkew()
            let atSpeed = try await player.measureKaraokeGain(0.6, stem: stem)
            print("KaraokeCheck 1.5x skew", faster as Any, "ms", atSpeed as Any)
            player.playbackRate = 1
            try await Task.sleep(for: .milliseconds(500))
            let normal = try await player.measureKaraokeGain(0.2, stem: stem)
            print("KaraokeCheck back to normal", normal as Any)
            // The mixed signal must return after each way the system stops the engine.
            await player.simulateOutputChange()
            try await Task.sleep(for: .milliseconds(500))
            let rerouted = try await player.measureKaraokeGain(0.7, stem: stem)
            player.pause()
            try await Task.sleep(for: .milliseconds(300))
            await player.simulateOutputChange()
            try await Task.sleep(for: .milliseconds(300))
            player.play()
            try await Task.sleep(for: .milliseconds(800))
            let paused = try await player.measureKaraokeGain(0.5, stem: stem)
            // Playing just after the change, before recovery has run.
            player.pause()
            try await Task.sleep(for: .milliseconds(300))
            await player.simulateOutputChange()
            player.play()
            try await Task.sleep(for: .milliseconds(800))
            let raced = try await player.measureKaraokeGain(0.3, stem: stem)
            // Playing after the system stops the engine but before it says so.
            player.pause()
            try await Task.sleep(for: .milliseconds(300))
            await player.simulateOutputChange(announces: false)
            player.play()
            try await Task.sleep(for: .milliseconds(200))
            await player.simulateOutputChange(stops: false)
            try await Task.sleep(for: .milliseconds(800))
            let late = try await player.measureKaraokeGain(0.6, stem: stem)
            // Stopping without saying so.
            await player.simulateOutputChange(announces: false)
            try await Task.sleep(for: .milliseconds(800))
            let silent = try await player.measureKaraokeGain(0.2, stem: stem)
            print("KaraokeCheck play during recovery", raced as Any, "before notice", late as Any, "no notice", silent as Any)
            // Suspending a paused app deactivates its session and stops the engine without a word.
            // It can stop the clock too, which would freeze the slider.
            player.pause()
            try await Task.sleep(for: .milliseconds(300))
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            try await Task.sleep(for: .milliseconds(200))
            await player.simulateSuspension()
            do { try session.setActive(false) } catch { print("KaraokeCheck could not deactivate the session", error) }
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            try await Task.sleep(for: .milliseconds(200))
            let left = player.clockTime
            player.play()
            try await Task.sleep(for: .milliseconds(1200))
            let moved = player.clockTime - left
            let suspended = try await player.measureKaraokeGain(0.45, stem: stem)
            print("KaraokeCheck after suspension", suspended as Any, "clock moved", moved)
            let center = NotificationCenter.default
            center.post(name: AVAudioSession.interruptionNotification, object: session, userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ])
            await player.simulateOutputChange()
            player.pause()
            try await Task.sleep(for: .milliseconds(300))
            player.play()
            try await Task.sleep(for: .milliseconds(800))
            let interrupted = try await player.measureKaraokeGain(0.4, stem: stem)
            center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: session)
            try await Task.sleep(for: .milliseconds(500))
            let reset = try await player.measureKaraokeGain(0.9, stem: stem)
            print("KaraokeCheck after output change ms", rerouted as Any, "while paused", paused as Any, "interruption", interrupted as Any,
                  "reset", reset as Any)
            let lag = try await player.measureKaraokeLag(extraLatency: 0.4)
            print("KaraokeCheck 400 ms route", lag as Any)
            try await Task.sleep(for: .milliseconds(300))
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            try await Task.sleep(for: .milliseconds(1500))
            let backgroundBuffer = session.ioBufferDuration
            let inBackground = try await player.measureKaraokeGain(0.35, stem: stem)
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            try await Task.sleep(for: .milliseconds(500))
            let foregroundBuffer = session.ioBufferDuration
            let inForeground = try await player.measureKaraokeGain(0.65, stem: stem)
            print("KaraokeCheck background IO ms", backgroundBuffer * 1000, "gain", inBackground as Any,
                  "foreground IO ms", foregroundBuffer * 1000, "gain", inForeground as Any)
            let recovers = suspended != nil && moved > 0.4 && raced != nil && late != nil && silent != nil && rerouted != nil && paused != nil && interrupted != nil && reset != nil
            let trails = lag.map { $0.lag > 0.35 && $0.lag < 0.5 && $0.queued > 0.1 } ?? false
            let buffers = backgroundBuffer > 0.02 && foregroundBuffer < 0.012 && inBackground != nil && inForeground != nil
            let aligned = recovers && trails && buffers && normal != nil && playing == 0 && resumed == 0 && sought == 0 && faster == 0
                && delays.count == 12 && postSeek != nil && atSpeed != nil
            player.restoreStem(stem)
            holds.append(try await player.measureClockHold())
            print("KaraokeCheck clock hold ms", holds)
            for _ in 0..<50 {
                if !player.isSeparatingStems { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let passed = aligned && holds.allSatisfy { $0 < 50 } && start > 0 && covered && player.currentTime > start + 1 && !player.isSeparatingStems
            print("KaraokeCheck", passed ? "passed" : "failed", model.name, start, player.currentTime,
                  "covered", covered, player.stemError ?? "")
        } catch { print("KaraokeCheck failed", error) }
        await player.close()
    }

    /// Faults that leave the engine reporting that it plays: decoding falls behind the queue,
    /// or the graph restarts silently. Sound must return each time without a seek.
    static func checkKaraokeFaults() async {
        let player = MediaPlayer()
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            guard let model = await StemPreferences.scan().first(where: { $0.isUsable }),
                  let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)
            else { return print("FaultCheck unavailable: install a vocal model") }
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<2 { buffer.floatChannelData?[channel].update(repeating: 0.03125, count: 44_100) }
            do {
                let file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16
                ])
                for _ in 0..<60 { try file.write(from: buffer) }
            }
            try await activateAudioSession()
            await player.enableKaraokeProbe()
            player.setStemModel(model)
            try await player.load(url: url)
            player.play()
            try await Task.sleep(for: .seconds(2))
            var passed = player.silentFor < 0.2
            for stall in [0.1, 0.4, 1, 3, 0] {
                let start = player.clockTime
                if stall > 0 { player.stallDecoding(stall) } else { try await player.simulateSilence() }
                var worst = 0.0
                for i in 0..<Int((stall + 3) * 50) {
                    try await Task.sleep(for: .milliseconds(20))
                    worst = max(worst, player.silentFor)
                    if i % 50 == 25 { print("FaultCheck detail", stall, player.clockTime - start, await player.karaokeState()) }
                }
                let recovered = player.silentFor < 0.2
                passed = passed && recovered
                print("FaultCheck", stall > 0 ? "stall \(stall)" : "silent restart", "recovered", recovered, "longest silence", worst,
                      "clock moved", player.clockTime - start, "in", stall + 3)
            }
            print("FaultCheck", passed ? "passed" : "failed")
        } catch { print("FaultCheck failed", error) }
        await player.close()
    }

    /// Plays, pauses, waits for suspension and return, then plays again; background after "ready", return after ≥30 s.
    static func checkSuspension() async {
        let player = MediaPlayer()
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let session = AVAudioSession.sharedInstance()
        let center = NotificationCenter.default
        let events: [Notification.Name] = [
            AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
            AVAudioSession.mediaServicesWereResetNotification, .AVAudioEngineConfigurationChange,
            AVSampleBufferRenderSynchronizer.rateDidChangeNotification, UIApplication.didEnterBackgroundNotification,
            UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification
        ]
        let tokens = events.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { note in
                let rate = (note.object as? AVSampleBufferRenderSynchronizer).map { " rate \($0.rate)" } ?? ""
                print("SuspensionCheck event", name.rawValue + rate)
            }
        }
        defer { for token in tokens { center.removeObserver(token) } }
        do {
            guard let model = await StemPreferences.scan().first(where: { $0.isUsable }),
                  let stem = model.manifest?.stemNames.first(where: { ["vocal", "vocals"].contains($0.lowercased()) }),
                  let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)
            else { return print("SuspensionCheck unavailable: install a vocal model") }
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<2 { buffer.floatChannelData?[channel].update(repeating: 0, count: 44_100) }
            do {
                let file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16
                ])
                for _ in 0..<60 { try file.write(from: buffer) }
            }
            try await activateAudioSession()
            await player.enableKaraokeProbe()
            let arguments = ProcessInfo.processInfo.arguments
            // Ordinary audio, without a vocal model.
            let plain = arguments.contains("--plain")
            if !plain { player.setStemModel(model) }
            try await player.load(url: url)
            player.play()
            player.setStemLevels(StemLevels(gains: [stem: 0.064]), fadingIn: stem)
            for _ in 0..<600 where !plain && !player.stemsReady(at: player.currentTime) { try await Task.sleep(for: .milliseconds(100)) }
            try await Task.sleep(for: .seconds(1))
            let before = try await player.measureKaraokeGain(0.5, stem: stem)
            // Pause and play in the background, as the lock screen does.
            let background = arguments.contains("--background")
            let stays = arguments.contains("--stay")
            // Leave less of the song than the pause lasts.
            if stays {
                await player.seek(to: 50)
                try await Task.sleep(for: .seconds(1))
            }
            if !background { player.pause() }
            print("SuspensionCheck ready", before as Any)
            // Or stay on screen, for a long pause without suspension.
            if stays { try await Task.sleep(for: .seconds(25)) }
            while !stays, UIApplication.shared.applicationState != .background { try await Task.sleep(for: .milliseconds(100)) }
            var longest = 0.0
            if background {
                try await Task.sleep(for: .seconds(2))
                player.pause()
                try await Task.sleep(for: .seconds(4))
            }
            while !background, UIApplication.shared.applicationState != .active {
                let start = Date.now
                try await Task.sleep(for: .milliseconds(100))
                longest = max(longest, Date.now.timeIntervalSince(start))
            }
            print("SuspensionCheck returned; suspended for", longest)
            try await Task.sleep(for: .milliseconds(500))
            print("SuspensionCheck before play", await player.karaokeState())
            let left = player.clockTime
            player.play()
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(250))
                print("SuspensionCheck", player.clockTime - left, await player.karaokeState())
            }
            let after = try await player.measureKaraokeGain(0.45, stem: stem)
            let moved = player.clockTime - left
            let skew = await player.karaokeSkew()
            print("SuspensionCheck", (plain || skew == 0 && after != nil) && moved > 1 && moved < 4 && (stays || background || longest > 5) ? "passed" : "failed", "gain", after as Any,
                  "skew", skew as Any, "clock moved", moved, "suspended", longest, "IO", session.ioBufferDuration)
        } catch { print("SuspensionCheck failed", error) }
        await player.close()
    }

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
                try await player.load(url: url, titleID: nil, discoverSidecarSubtitles: false)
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
