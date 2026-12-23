import AVFoundation
import CoreVideo
import MediaCore
import Network
import XCTest
@testable import VidCoreEngine

/// Drives the real engine on a generated clip; run under TSan.
@MainActor
final class PlaybackIntegrationTests: XCTestCase {
    private static var clipURL: URL?

    func testKaraokeKeepsMusicQueueShortBeforeActivation() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "audio-cover", withExtension: "mp3"))
        let player = MediaPlayer.muted()
        let manifest = StemModelManifest(
            title: "Test", version: "1", sampleRate: 44_100, channels: 2,
            chunk: .init(samples: 44_100, overlap: 0), input: .init(name: "mix", domain: .waveform),
            stft: nil, outputs: [.init(name: "voice", kind: .waveform, stems: ["vocals"])],
            residual: "music", computeUnits: nil)
        // A manifest alone enables interactive playback. No model should load while idle.
        player.setStemModel(.init(name: "Test", url: url, manifestURL: url, manifest: manifest, problem: nil))
        try await player.load(url: url)
        let output = try XCTUnwrap(player.audioOutput as? SystemAudioRenderer)
        player.play()
        await waitUntil("karaoke-ready music") { player.currentTime > 0.15 }
        let stats = await output.diagnostics()
        XCTAssertGreaterThan(stats.bufferedHeadroomMs, 0)
        // Paced to the renderer's preroll (~800 ms on some Mac routes); unpaced batches would queue seconds.
        XCTAssertLessThan(stats.bufferedHeadroomMs, 1_500)
        XCTAssertFalse(player.isSeparatingStems)
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(60))
            let headroom = await output.diagnostics().bufferedHeadroomMs
            XCTAssertGreaterThan(headroom, 0)
            XCTAssertLessThan(headroom, 1500)
        }
        player.pause()
        try await Task.sleep(for: .milliseconds(60))
        player.play()
        await player.seek(to: 0.1)
        await waitUntil("music after seek") { player.currentTime > 0.4 }
        await player.close()
    }

    func testKaraokeGainChangesWhileAudioIsAlreadyQueued() async throws {
        // Not muted: this checks the output's volume, and its clock never runs.
        let player = MediaPlayer()
        let output = try XCTUnwrap(player.audioOutput as? SystemAudioRenderer)
        let worker = player.worker
        let clock = player.playbackClock
        await clock.seek(to: 0)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let store = StemStore(grid: .init(samples: 48_000, sampleRate: 48_000, overlap: 0), stemNames: ["vocals"])
        store.configure(sampleRate: 48_000, plan: .init(format: format, modelChannels: 1))
        store.insert(.init(firstSample: 0, count: 48_000,
                           stems: ["vocals": [0: Array(repeating: 0.5, count: 48_000)]]), index: 0)
        func mix(_ gain: Float, fade: Bool = false) -> StemMixConfiguration {
            .init(store: store, levels: .init(gains: ["vocals": gain]), residual: "music",
                  fadingIn: fade ? "vocals" : nil)
        }
        _ = await worker.updateStemMix(mix(0.1, fade: true), clock: clock)
        for index in 0..<10 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
            buffer.frameLength = 4800
            buffer.floatChannelData?[0].update(repeating: 0.75, count: 4800)
            await worker.enqueueMixedAudio([(buffer, Double(index) / 10)], volume: 1)
        }
        // With the clock stopped no further decoding can mask a stale output gain.
        let before = await output.diagnostics()
        XCTAssertGreaterThan(before.bufferedHeadroomMs, 900)
        for gain: Float in [0.2, 0.9, 0, 0.5] {
            _ = await worker.updateStemMix(mix(gain), clock: clock)
            let actual = await output.liveStemVolume
            XCTAssertEqual(actual, gain)
        }
        output.setVolume(0.4)
        for _ in 0..<50 {
            if await output.liveStemVolume == 0.2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let scaled = await output.liveStemVolume
        XCTAssertEqual(scaled, 0.2)
        let restoring = mix(1, fade: true)
        let start = await worker.updateStemMix(restoring, clock: clock)
        XCTAssertEqual(start, 0)
        XCTAssertEqual(restoring.timeline?.sample(at: 0)?.gain, 0.5)
        let after = await output.diagnostics()
        XCTAssertEqual(after.bufferedHeadroomMs, before.bufferedHeadroomMs)
        await output.flush()
        let flushed = await output.liveStemVolume
        XCTAssertNil(flushed)
    }

    func testQueuedMusicIsSplitOnceItsStemsAreReady() async throws {
        let output = SystemAudioRenderer()
        let clock = PlaybackClock(synchronizer: output.synchronizer)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let store = StemStore(grid: .init(samples: 96_000, sampleRate: 48_000, overlap: 0), stemNames: ["vocals"])
        store.configure(sampleRate: 48_000, plan: .init(format: format, modelChannels: 2))
        output.setVolume(0)
        func music(_ frame: Int) -> Float { Float(frame % 4800) / 9600 }
        for index in 0..<20 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
            buffer.frameLength = 4800
            for channel in 0..<2 {
                for i in 0..<4800 { buffer.floatChannelData?[channel][i] = music(i) }
            }
            await output.enqueueKaraoke([(buffer, nil, Double(index) / 10)])
        }
        let before = await output.queuedAudio()
        XCTAssertTrue(before.allSatisfy { $0.voice.allSatisfy { $0 == 0 } })
        await clock.play()
        try await Task.sleep(for: .milliseconds(200))
        let samples = [Float](repeating: 0.25, count: 96_000)
        store.insert(.init(firstSample: 0, count: samples.count, stems: ["vocals": [0: samples, 1: samples]]), index: 0)
        let mix = StemMixConfiguration(store: store, levels: .init(gains: ["vocals": 0]), residual: "music")

        // The renderers refuse to change what they are about to play, and lose nothing.
        let early = await output.queuedSpan(after: 0)
        let near = try XCTUnwrap(early)
        let refused = await output.splitQueue(from: near.start, stem: "vocals", configuration: mix, position: .init())
        XCTAssertNil(refused)
        var start = 0.0
        var result: StemMixer.Position?
        for lead in stride(from: 0.3, to: 1, by: 0.05) where result == nil {
            let span = await output.queuedSpan(after: lead)
            start = try XCTUnwrap(span).start
            result = await output.splitQueue(from: start, stem: "vocals", configuration: mix, position: .init())
        }
        await clock.pause()
        XCTAssertEqual(result?.wet, 1)
        XCTAssertEqual(try XCTUnwrap(result?.queuedEnd), 2, accuracy: 0.001)

        let after = await output.queuedAudio()
        XCTAssertEqual(try XCTUnwrap(after.last).pts, try XCTUnwrap(before.last).pts)
        var next = try XCTUnwrap(after.first).frame
        for queued in after {
            XCTAssertEqual(queued.frame, next)
            next += queued.music.count / 2
            // The first buffer after a flush fades in.
            guard queued.pts > 0.1 else { continue }
            for i in [0, queued.music.count / 2 - 1] {
                XCTAssertEqual(queued.music[2 * i] + queued.voice[2 * i], music(queued.frame + i), accuracy: 1e-4)
                XCTAssertEqual(queued.music[2 * i + 1] + queued.voice[2 * i + 1], music(queued.frame + i), accuracy: 1e-4)
            }
            if queued.pts < start - 0.001 { XCTAssertEqual(queued.voice.last, 0) }
            if queued.pts > start + 0.1 { XCTAssertEqual(try XCTUnwrap(queued.voice.last), 0.25, accuracy: 1e-4) }
        }
        await output.flush()
    }

    func testLiveVocalFadeFollowsPlaybackAndStopsOnManualChange() async throws {
        let output = SystemAudioRenderer()
        let clock = PlaybackClock(synchronizer: output.synchronizer)
        let timeline = StemFadeTimeline(stem: "vocals")
        let fade = StemFade(target: 0.125, delay: 0)
        timeline.record(fade, pts: 0, offset: 0, duration: 1)
        _ = await output.setLiveStem(gain: 0.125, timeline: timeline)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        for index in 0..<10 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
            buffer.frameLength = 4800
            buffer.floatChannelData?[0].update(repeating: 0, count: 4800)
            await output.enqueueKaraoke([(buffer, buffer.copy() as? AVAudioPCMBuffer, Double(index) / 10)])
        }
        await clock.play()
        for _ in 0..<150 {
            if await output.liveStemVolume == 0.125 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let faded = await output.liveStemVolume
        XCTAssertEqual(faded, 0.125)
        _ = await output.setLiveStem(gain: 1, timeline: StemFadeTimeline(stem: "vocals"))
        _ = await output.setLiveStem(gain: 0.25, timeline: nil)
        try await Task.sleep(for: .milliseconds(100))
        let manual = await output.liveStemVolume
        XCTAssertEqual(manual, 0.25)
        await clock.pause()
        await output.flush()
    }

    func testKaraokeSplitRecombinesAcrossCoverageAndResiduals() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        for residual in ["music", "vocals"] {
            let stem = residual == "music" ? "vocals" : "music"
            let store = StemStore(grid: .init(samples: 4800, sampleRate: 48_000, overlap: 0), stemNames: [stem])
            store.configure(sampleRate: 48_000, plan: .init(format: format, modelChannels: 2))
            let samples = Array(repeating: Float(stem == "vocals" ? 0.5 : 0.25), count: 4800)
            store.insert(.init(firstSample: 0, count: 4800, stems: [stem: [0: samples, 1: samples]]), index: 0)
            let mix = StemMixConfiguration(store: store, levels: .init(gains: ["vocals": 0.2]), residual: residual)
            var position = StemMixer.Position()
            for pts in [0.0, 0.1] {
                let backing = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
                backing.frameLength = 4800
                for c in 0..<2 { backing.floatChannelData?[c].update(repeating: 0.75, count: 4800) }
                let voice = try XCTUnwrap(StemMixer.split(backing, pts: pts, stem: "vocals",
                                                          configuration: mix, position: &position))
                for c in 0..<2 {
                    let v = try XCTUnwrap(voice.floatChannelData?[c])
                    let b = try XCTUnwrap(backing.floatChannelData?[c])
                    for i in [0, 1900, 4799] { XCTAssertEqual(v[i] + b[i], 0.75, accuracy: 1e-6) }
                    XCTAssertEqual(v[4799], pts == 0 ? 0.5 : 0)
                    XCTAssertEqual(b[4799] + 0.2 * v[4799], pts == 0 ? 0.35 : 0.75, accuracy: 1e-6)
                }
            }
        }
    }

    func testActiveStemMixSurvivesSeekAndIsRemovedOnTrackSwitch() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        await player.stemMixUpdate?.value
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let store = StemStore(grid: .init(samples: 192_000, sampleRate: 48_000, overlap: 0), stemNames: ["vocals"])
        store.configure(sampleRate: 48_000, plan: .init(format: format, modelChannels: 2))
        let samples = [Float](repeating: 0.01, count: 192_000)
        store.insert(.init(firstSample: 0, count: samples.count, stems: ["vocals": [0: samples, 1: samples]]), index: 0)
        let mix = StemMixConfiguration(store: store, levels: .init(gains: ["vocals": 0]), residual: "music")
        _ = await player.worker.updateStemMix(mix, clock: player.playbackClock)
        player.play()
        await waitUntil("mixed playback") { player.currentTime > 0.35 }
        let before = await player.worker.stemMixer?.position
        XCTAssertEqual(before?.wet, 1)
        await player.seek(to: 1.5)
        await waitUntil("mixed playback after seek") { player.currentTime > 1.8 }
        let after = await player.worker.stemMixer?.position
        XCTAssertGreaterThan(after?.queuedEnd ?? 0, 1.8)
        let replacement = 1 - player.selectedAudioTrackIndex
        await player.selectAudioTrack(at: replacement)
        XCTAssertEqual(player.selectedAudioTrackIndex, replacement)
        let cleared = await player.worker.stemMixer
        XCTAssertNil(cleared)
        await waitUntil("replacement track") { player.currentTime > 2.2 }
        await player.close()
    }

    func testStemReaderSecondaryAudioAndOverlappingWindows() async throws {
        let url = try await clip()
        let player = MediaPlayer.muted()
        try await player.load(url: url)
        let reader = try await StemAudioReader(url: url, audioStreamIndex: player.audioTracks[1].streamIndex)
        defer { reader.close() }
        let aligned = try await reader.window(at: 0, duration: 1, rateHint: 44_100)
        let overlap = try await reader.read(from: 24_000, count: 48_000, rateHint: 48_000)
        XCTAssertEqual(aligned?.format.sampleRate, 48_000)
        let samples = try XCTUnwrap(aligned?.channels.first)
        XCTAssertEqual(samples.count, 48_000)
        let crossings = zip(samples, samples.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
        XCTAssertEqual(Double(crossings), 660, accuracy: 30)
        XCTAssertTrue(samples.suffix(24_000).elementsEqual(try XCTUnwrap(overlap?.channels.first).prefix(24_000)))
        await player.close()
    }

    func testStemStoreRejectsResidualChannelsOutsidePlaybackFormat() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let wide = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let store = StemStore(grid: .init(samples: 48000, sampleRate: 48000, overlap: 0), stemNames: [])
        store.configure(sampleRate: 48000, plan: StemChannelPlan(format: wide, modelChannels: 2))
        store.insert(.init(firstSample: 0, count: 1024, stems: [:]), index: 0)
        XCTAssertNil(store.stems(pts: 0, frames: 1024, format: stereo))
        XCTAssertNotNil(store.stems(pts: 0, frames: 1024, format: wide))
    }

    func testKaraokeDisplayFollowsPresentationTimeWithTwoSecondsQueued() throws {
        let opening = StemFadeTimeline(stem: "vocals")
        let down = StemFade(target: 0.064)
        let display = StemPresentation(timeline: opening, preceding: nil, initialGain: 1)
        XCTAssertEqual(display.gain(at: 10), 1)
        opening.record(down, pts: 12, offset: 0, duration: 0.4)
        opening.record(down, pts: 12.4, offset: 0.4, duration: 0.3)
        XCTAssertEqual(display.gain(at: 11.99), 1)
        XCTAssertEqual(try XCTUnwrap(display.gain(at: 12.49)), 0.343, accuracy: 1e-5)
        XCTAssertNil(display.gain(at: 12.7))

        let closing = StemFadeTimeline(stem: "vocals")
        let up = StemFade(target: 1, from: 0.064, delay: 0)
        let returning = StemPresentation(timeline: closing, preceding: opening, initialGain: 0.064)
        closing.record(up, pts: 14, offset: 0, duration: 0.4)
        XCTAssertEqual(try XCTUnwrap(returning.gain(at: 12.49)), 0.343, accuracy: 1e-5)
        XCTAssertEqual(returning.gain(at: 13.99), 0.064)
        XCTAssertEqual(try XCTUnwrap(returning.gain(at: 14.19)), 0.343, accuracy: 1e-5)
        XCTAssertNil(returning.gain(at: 14.39))
    }

    func testKaraokeReversesMidFadeAcrossAudioBuffers() throws {
        let rate = 48_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let store = StemStore(grid: StemChunkGrid(samples: 48_000, sampleRate: rate, overlap: 0),
                              stemNames: ["vocals"])
        store.configure(sampleRate: rate, plan: StemChannelPlan(format: format, modelChannels: 1))
        store.insert(.init(firstSample: 0, count: 48_000,
                           stems: ["vocals": [0: Array(repeating: 0.5, count: 48_000)]]), index: 0)
        var mixer = StemMixer(.init(store: store, levels: StemLevels(gains: ["vocals": 0.064]),
                                    residual: "music", fadingIn: "vocals"))
        func mix(_ seconds: Double) throws -> Float {
            let count = AVAudioFrameCount((seconds * rate).rounded())
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
            buffer.frameLength = count
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            samples.update(repeating: 0.75, count: Int(count))
            let pts = mixer.position.queuedEnd ?? 0
            StemMixer.mix([(buffer, pts)], configuration: mixer.configuration, position: &mixer.position)
            return samples[0]
        }

        _ = try mix(StemFade.delay + StemFade.duration / 2)
        let opening = mixer.configuration.timeline
        mixer.update(.init(store: store, levels: StemLevels(), residual: "music", fadingIn: "vocals"))
        // Backing stays at 0.25. Vocals reverse at 70% and pass through 85% on the way back.
        XCTAssertEqual(try mix(0.19), 0.25 + 0.5 * 0.343, accuracy: 1e-5)
        XCTAssertEqual(try mix(0.19), 0.25 + 0.5 * 0.614125, accuracy: 1e-5)
        XCTAssertEqual(try mix(0.01), 0.75, accuracy: 1e-5)
        let display = StemPresentation(timeline: try XCTUnwrap(mixer.configuration.timeline),
                                       preceding: opening, initialGain: 0.064)
        XCTAssertEqual(try XCTUnwrap(display.gain(at: 0.49)), 0.343, accuracy: 1e-5)
        XCTAssertEqual(try XCTUnwrap(display.gain(at: 0.68)), 0.614125, accuracy: 1e-5)
        XCTAssertNil(display.gain(at: 0.88))
        mixer.update(.init(store: store, levels: .init(gains: ["music": 0.4, "vocals": 0.2]), residual: "music"))
        XCTAssertEqual(try mix(0.01), 0.25 * 0.4 + 0.5 * 0.2, accuracy: 1e-5)
        mixer.reset()
        XCTAssertNil(mixer.position.queuedEnd)
        // Stems ready after a seek apply from the first sample; uncovered audio plays as decoded.
        XCTAssertEqual(try mix(0.01), 0.25 * 0.4 + 0.5 * 0.2, accuracy: 1e-5)
    }

    func clip() async throws -> URL {
        if let url = Self.clipURL { return url }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCorePlaybackFixture-\(UUID().uuidString).mov")
        try await FixtureClip.write(to: url, seconds: 4)
        Self.clipURL = url
        return url
    }

    override class func tearDown() {
        if let url = clipURL { try? FileManager.default.removeItem(at: url) }
        super.tearDown()
    }

    @nonobjc func waitUntil(
        _ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)")
    }

    private func assertNoError(_ player: MediaPlayer, file: StaticString = #filePath, line: UInt = #line) {
        if case .error(let error) = player.state {
            XCTFail("Player error: \(error)", file: file, line: line)
        }
    }

    func testAttachedPictureKeepsMusicAudioOnly() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "audio-cover", withExtension: "mp3"))
        let decoder = try MediaDecoder(url: url)
        defer { decoder.close() }
        XCTAssertLessThan(decoder.selectedVideoStreamIndex, 0)
        XCTAssertEqual(decoder.videoInfo.audioTracks.count, 1)
        XCTAssertEqual(decoder.audioTags["TITLE"], "Night Train")
        XCTAssertEqual(decoder.audioTags["ARTIST"], "Studio Quartet")
        XCTAssertEqual(decoder.audioTags["ALBUM"], "After Hours")
        let cover = await decoder.extractCoverImage()
        XCTAssertEqual(cover?.prefix(4), Data([0x89, 0x50, 0x4e, 0x47]))
    }

    func testOutOfBoundsEditsDiscardEmptyIntersections() {
        let player = MediaPlayer.muted()
        player.duration = 60
        player.setEditRange(-5...10)
        XCTAssertEqual(player.editRange, 0...10)
        player.setEditRange(90...100)
        XCTAssertNil(player.editRange)
        player.setEditRange(-10 ... -5)
        XCTAssertNil(player.editRange)
        player.setEditRange(60...90)
        XCTAssertNil(player.editRange)
    }

    /// A sequential HTTP origin. Hold the first response until the test has closed the player.
    func testCloseDuringNetworkOpenAndSequentialReplay() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await FixtureClip.write(to: url, seconds: 1, fastStart: true)
        let data = try Data(contentsOf: url)
        let server = try SequentialOrigin(data: data)
        defer { server.listener.cancel() }
        await waitUntil("loopback listener") { (server.listener.port?.rawValue ?? 0) > 0 }
        let port = try XCTUnwrap(server.listener.port)
        let remote = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/clip.mov"))
        let player = MediaPlayer.muted()
        let open = Task { try await player.load(url: remote) }
        await waitUntil("pending network open") { server.pending != nil }
        await player.close()
        server.release()
        do {
            try await open.value
            XCTFail("Closed player accepted a late network load")
        } catch is CancellationError {}
        XCTAssertEqual(player.state, .idle)
        XCTAssertNil(player.decoder)

        try await player.load(url: remote)
        let first = try XCTUnwrap(player.decoder)
        XCTAssertFalse(player.canSeek)
        player.play()
        await waitUntil("sequential EOF") { player.state == .finished }
        player.play()
        await waitUntil("reopened stream") {
            player.decoder !== first && player.state == .playing && player.currentTime > 0.1
        }
        await player.close()
    }

    func testExternalAudioDiscoveryCannotFollowAReplacementDecoder() async throws {
        let local = try await clip()
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: audio) }
        try await FixtureClip.write(to: audio, seconds: 1, fastStart: true)
        let server = try SequentialOrigin(data: Data(contentsOf: audio))
        defer { server.listener.cancel() }
        await waitUntil("loopback listener") { (server.listener.port?.rawValue ?? 0) > 0 }
        let port = try XCTUnwrap(server.listener.port)
        let remote = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/audio.mov"))
        let player = MediaPlayer.muted()
        try await player.load(url: local)
        let discovery = Task { await player.loadExternalAudio([remote]) }
        await waitUntil("pending audio discovery") { server.pending != nil }
        await player.close()
        try await player.load(url: local)
        server.release()
        let failures = await discovery.value
        XCTAssertTrue(failures.isEmpty)
        XCTAssertTrue(player.externalAudioTracks.isEmpty)
        XCTAssertEqual(player.audioTracks.count, 2)
        let retry = await player.loadExternalAudio([remote])
        XCTAssertTrue(retry.isEmpty, "\(retry)")
        XCTAssertEqual(player.externalAudioTracks.count, 2)
        await player.close()
    }

    @MainActor private final class SequentialOrigin {
        let listener: NWListener
        var pending: NWConnection?
        private let response: Data
        private var holding = true

        init(data: Data) throws {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            listener = try NWListener(using: params)
            response = Data("HTTP/1.1 200 OK\r\nContent-Type: video/quicktime\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8) + data
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .main)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] _, _, _, _ in
                    Task { @MainActor [weak self] in
                        guard let self else { connection.cancel(); return }
                        if holding { pending = connection } else { respond(connection) }
                    }
                }
            }
            listener.start(queue: .main)
        }

        func release() {
            holding = false
            if let pending { respond(pending) }
            pending = nil
        }

        private func respond(_ connection: NWConnection) {
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    func testLoadPlayAndTimeAdvances() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        XCTAssertEqual(player.videoInfo?.audioTracks.count, 2)
        XCTAssertGreaterThan(player.duration, 3)

        player.play()
        await waitUntil("playing") { player.state == .playing }
        let start = player.currentTime
        await waitUntil("time to advance") { player.currentTime > start + 0.3 }
        assertNoError(player)
        await player.close()
    }

    func testSeeksLandNearTarget() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("playing") { player.state == .playing }

        for target in [2.5, 0.5, 3.0, 1.0] {
            await player.seek(to: target)
            await waitUntil("seek to \(target) to settle") { player.state != .seeking }
            XCTAssertEqual(player.currentTime, target, accuracy: 0.6, "seek to \(target)")
            assertNoError(player)
        }

        assertNoError(player)
        await player.close()
    }

    func testPausedBufferedSeekRetainsPacketsThroughEndOfFile() async throws {
        let player = try await queuedPlayer()
        defer { Task { await player.close() } }
        await player.seek(to: 1)
        XCTAssertEqual(player.lastSeekTiming?.path, .buffered)
        XCTAssertEqual(player.state, .paused)
        let remaining = await player.packetQueue.count
        XCTAssertGreaterThan(remaining, 0)
        player.play()
        await waitUntil("end of the three-second clip") { player.state == .finished }
        XCTAssertGreaterThan(player.playbackClock.getCurrentTime(), 2.9)
    }

    func testPauseDuringSeekFromPlayingLandsPaused() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        defer { Task { await player.close() } }
        player.play()
        await waitUntil("playing") { player.state == .playing }

        let target = 2.5
        let before = player.seekRequestGeneration
        let seek = Task { await player.seek(to: target) }
        while player.seekRequestGeneration == before { await Task.yield() }
        XCTAssertEqual(player.state, .seeking)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.isPlayingOrResuming, "a skip during playback reads as playing")

        player.pause()
        XCTAssertFalse(player.isPlayingOrResuming)
        await seek.value
        await waitUntil("seek to settle") { player.state != .seeking }
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(player.playbackClock.rate, 0)
        XCTAssertEqual(player.currentTime, target, accuracy: 0.1)
        let landed = player.playbackClock.getCurrentTime()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.playbackClock.getCurrentTime(), landed, accuracy: 0.001, "clock stays stopped")
        XCTAssertEqual(landed, player.currentTime, accuracy: 0.05, "clock is at the shown picture")
        assertNoError(player)

        player.play()
        await waitUntil("playing") { player.state == .playing }
        await player.seek(to: 1.0)
        XCTAssertEqual(player.state, .playing)
        XCTAssertTrue(player.isPlayingOrResuming)
        let shown = try XCTUnwrap(player.currentFrame?.presentationTime)
        XCTAssertEqual(shown, 1.0, accuracy: 0.1)
        await waitUntil("time to advance past the target") { player.playbackClock.getCurrentTime() > shown + 0.2 }
        assertNoError(player)
    }

    /// A at 3.2 s and B at 0.8 s make a late A picture or clock time unmistakable.
    func testLatestSeekWinsOverAnEarlierSeekInFlight() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        defer { Task { await player.close() } }
        let a = 3.2, b = 0.8
        // A frame from A's neighbourhood is at least ~2 s from B; one frame of slack.
        let tolerance = 2.0 / 24

        for playing in [false, true] {
            if playing {
                player.play()
                await waitUntil("playing") { player.state == .playing }
            }
            // Submit A, and B as soon as A has registered: A's work is then still pending.
            let before = player.seekRequestGeneration
            let seekA = Task { await player.seek(to: a) }
            while player.seekRequestGeneration == before { await Task.yield() }
            XCTAssertEqual(player.state, .seeking, "A is in flight when B is submitted")
            let seekB = Task { await player.seek(to: b) }
            await seekA.value
            await seekB.value
            await waitUntil("B to settle") { player.state != .seeking }

            // Watch for a while: a late A must never replace B's picture or clock time.
            let end = Date().addingTimeInterval(0.5)
            while Date() < end {
                let shown = try XCTUnwrap(player.currentFrame?.presentationTime, "no frame shown")
                if playing {
                    XCTAssertGreaterThanOrEqual(shown, b - tolerance, "playing: picture before B")
                    XCTAssertLessThan(shown, b + 1, "playing: picture from A (\(shown) s)")
                    XCTAssertLessThan(player.currentTime, b + 1, "playing: clock from A")
                } else {
                    XCTAssertEqual(shown, b, accuracy: tolerance, "paused: B's frame was replaced")
                    XCTAssertEqual(player.currentTime, b, accuracy: tolerance, "paused: clock moved off B")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(player.state, playing ? .playing : .paused)
            assertNoError(player)
        }
    }

    func testEditRangeConfinesSeeksFinishesAndLoops() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())

        player.setEditRange(0...player.duration)
        XCTAssertNil(player.editRange, "a range covering the whole file is no edit")

        player.setEditRange(1.0...2.0)
        await waitUntil("playhead to move into the range") {
            player.state != .seeking && (1.0...2.0).contains(player.currentTime)
        }
        await player.seek(to: 3.5)
        await waitUntil("clamped seek to settle") { player.state != .seeking }
        XCTAssertEqual(player.currentTime, 2.0, accuracy: 0.1, "seeks clamp to the range end")

        await player.seek(to: 1.5)
        await waitUntil("seek to settle") { player.state != .seeking }
        player.play()
        await waitUntil("finishing at the range end") { player.state == .finished }
        XCTAssertEqual(player.currentTime, 2.0, accuracy: 0.15)

        player.isLooping = true
        player.play()
        await waitUntil("restarting from the range start") { player.state == .playing }
        await waitUntil("wrapping back into the range") {
            player.currentTime > 1.6 && player.currentTime < 2.0
        }
        var wrapped = false
        let deadline = Date().addingTimeInterval(3)
        while !wrapped && Date() < deadline {
            if player.currentTime < 1.3 && player.state == .playing { wrapped = true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(wrapped, "looping wraps to the range start")
        XCTAssertNotEqual(player.state, .finished)
        assertNoError(player)

        await player.close()
        XCTAssertNil(player.editRange)
        XCTAssertFalse(player.isLooping)
    }

    func testAudioTrackSwitchesAndVolumeWhilePlaying() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("playing") { player.state == .playing }

        for index in [1, 0, 1] {
            await player.selectAudioTrack(at: index)
            XCTAssertEqual(player.selectedAudioTrackIndex, index)
            for step in 0..<20 { player.volume = Double(step % 5) / 4000 }
            try await Task.sleep(for: .milliseconds(150))
            assertNoError(player)
        }
        player.volume = 0.0003
        XCTAssertEqual(player.volume, 0.0003)

        let before = player.currentTime
        await waitUntil("time to advance after switches") { player.currentTime > before + 0.2 }
        player.pause()
        await waitUntil("paused") { player.state == .paused }
        await player.close()
        XCTAssertEqual(player.state, .idle)
    }

    /// A seek right after play with a full audio renderer used to deadlock: the seek paused the clock, then
    /// waited for the audio loop.
    func testCloseDuringPlaybackAndReload() async throws {
        let url = try await clip()
        let player = MediaPlayer.muted()
        for _ in 0..<3 {
            try await player.load(url: url)
            player.play()
            try await Task.sleep(for: .milliseconds(200))
            await player.seek(to: 2)
            await player.close()
        }
        assertNoError(player)
    }

    func testAudioTrackChangeIsRefusedDuringSeekAndKeepsThePositionAfter() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        defer { Task { await player.close() } }
        player.play()
        await waitUntil("playing") { player.state == .playing }
        let original = player.selectedAudioTrackIndex
        let other = 1 - original  // the clip has two audio tracks

        let before = player.seekRequestGeneration
        let seek = Task { await player.seek(to: 2.5) }
        while player.seekRequestGeneration == before { await Task.yield() }
        XCTAssertFalse(player.canSwitchTracks, "track switching is offered mid-seek")
        await player.selectAudioTrack(at: other)
        XCTAssertEqual(player.selectedAudioTrackIndex, original, "a refused switch changed the track")
        await seek.value
        await waitUntil("seek to settle") { player.state == .playing }
        XCTAssertGreaterThanOrEqual(player.currentTime, 2.5 - 2.0 / 24, "the refused switch disturbed the seek")

        XCTAssertTrue(player.canSwitchTracks)
        let position = player.currentTime
        await player.selectAudioTrack(at: other)
        XCTAssertEqual(player.selectedAudioTrackIndex, other)
        await waitUntil("playing after the switch") { player.state == .playing }
        let end = Date().addingTimeInterval(0.4)
        while Date() < end {
            let shown = try XCTUnwrap(player.currentFrame?.presentationTime)
            XCTAssertGreaterThanOrEqual(shown, position - 0.25, "the switch moved the playhead back")
            try await Task.sleep(for: .milliseconds(20))
        }
        let resumed = player.currentTime
        await waitUntil("time to advance on the new track") { player.currentTime > resumed + 0.2 }
        assertNoError(player)
    }

    func testLoudSoundReductionIsOfferedForDecodedDolbyAudio() async throws {
        UserDefaults.standard.removeObject(forKey: MediaPlayer.reducesLoudSoundsPreferenceKey)
        let player = MediaPlayer.muted()
        XCTAssertFalse(player.reducesLoudSounds)
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        try await player.load(url: fixtures.appendingPathComponent("h264-ac3.mp4"))
        defer { Task { await player.close() } }
        // The audio path is known once playback reads audio.
        player.play()
        for _ in 0..<100 where !player.offersLoudSoundReduction { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(player.offersLoudSoundReduction)
        // E-AC-3 goes to the system to decode, which the setting cannot reach.
        let other = MediaPlayer.muted()
        try await other.load(url: fixtures.appendingPathComponent("h264-eac3.mp4"))
        defer { Task { await other.close() } }
        other.play()
        for _ in 0..<100 where other.decoder?.compressedAudioFormat == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(other.decoder?.compressedAudioFormat)
        XCTAssertFalse(other.offersLoudSoundReduction)
        try await player.load(url: try await clip())
        XCTAssertFalse(player.offersLoudSoundReduction)
        assertNoError(player)
    }

    /// A second load must retire the first file's worker loops, or they play on in its place.
    func testLoadingOverPlayingMediaPlaysTheNewFile() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let player = MediaPlayer.muted()
        try await player.load(url: fixtures.appendingPathComponent("h264-eac3.mp4"))
        defer { Task { await player.close() } }
        player.play()
        await waitUntil("the first file to play") { player.currentTime > 0.5 }
        weak let first = player.decoder
        try await player.load(url: fixtures.appendingPathComponent("hevc-eac3.mkv"))
        XCTAssertEqual(player.state, .ready)
        XCTAssertNil(first, "the first file's decoder is still in use")
        player.play()
        await waitUntil("audio from the second file") { player.decoder?.compressedAudioFormat != nil }
        XCTAssertLessThan(player.currentTime, 0.5, "the clock carried over from the first file")
        await waitUntil("the second file to play") { player.currentTime > 0.5 }
        assertNoError(player)
    }

    func testExternalSubtitleCuesFollowThePlayheadAndDelay() async throws {
        let player = MediaPlayer.muted()
        let movie = try await clip()
        try await player.load(url: movie)
        defer { Task { await player.close() } }
        let srt = FileManager.default.temporaryDirectory.appendingPathComponent("cues-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: srt) }
        try "1\n00:00:00,500 --> 00:00:01,500\nFirst\n\n2\n00:00:02,000 --> 00:00:03,000\nSecond\n\n"
            .write(to: srt, atomically: true, encoding: .utf8)
        let decoder = try XCTUnwrap(player.decoder)
        let failures = await player.loadExternalSubtitles([srt], for: decoder, activate: true)
        XCTAssertEqual(failures, [])
        XCTAssertEqual(player.selectedSubtitleTrackIndex, 0, "the external track (the clip has no embedded ones) was not selected")
        // AirPlay gets the same cues as text, though playback draws them through libass.
        let airPlay = try XCTUnwrap(player.airPlaySubtitleTracks.first)
        XCTAssertTrue(airPlay.isSelected)
        XCTAssertEqual(airPlay.cues?.map(\.start), [0.5, 2.0])
        XCTAssertEqual(airPlay.cues?.compactMap(\.end), [1.5, 3.0])
        XCTAssertEqual(airPlay.cues.map { AirPlayWebVTT.timelineCues($0, origin: 0, delay: 0).map(\.text) }, ["First", "Second"])

        // SRT draws through libass; observe whether the layer built at the playhead (delay applied) renders.
        func shown(at time: Double) async throws -> Bool {
            await player.seek(to: time)
            let layer = player.subtitleLayers(at: player.currentTime)[0]
            let renderer = try XCTUnwrap(layer.renderer, "no libass renderer for the SRT track")
            return renderer.render(atTimestamp: layer.time, size: CGSize(width: 320, height: 240), scale: 1,
                                   storageSize: CGSize(width: 320, height: 240), aspect: 4.0 / 3, fontScale: 1,
                                   position: 0, font: nil) != nil
        }
        for (time, visible) in [(0.2, false), (1.0, true), (1.75, false), (2.5, true), (3.5, false), (0.6, true)] {
            let actual = try await shown(at: time)
            XCTAssertEqual(actual, visible, "at \(time) s")
        }
        player.subtitleDelay = 1.0
        for (time, visible) in [(1.0, false), (1.75, true), (3.5, true), (4.25, false)] {
            let actual = try await shown(at: time)
            XCTAssertEqual(actual, visible, "at \(time) s with a 1 s delay")
        }
        assertNoError(player)
    }

    /// Retained resources must not grow per file opened.
    func testRepeatedLoadAndCloseReleasesDecoders() async throws {
        let url = try await clip()
        let player = MediaPlayer.muted()
        var released: [() -> Bool] = []
        for _ in 0..<4 {
            try await player.load(url: url)
            player.play()
            try await Task.sleep(for: .milliseconds(100))
            weak let decoder = player.decoder
            XCTAssertNotNil(decoder)
            released.append { decoder == nil }
            await player.close()
        }
        await waitUntil("closed decoders to be released") { released.allSatisfy { $0() } }
        assertNoError(player)
    }

    /// Suspending a full `PacketQueue` mid-`pushBatch` (as on pause) must return the unpushed remainder, not
    /// drop packets and break the GOP.
    func testPacketQueueSuspendPreservesUnpushedBatch() async {
        let queue = PacketQueue(maxSize: 2)
        let packets: [FFmpegDemuxerPacket] = (0..<5).map { index in
            let packet = FFmpegDemuxerPacket()
            packet.pts = Int64(index)
            packet.isVideo = true
            return packet
        }

        let pushTask = Task {
            await queue.pushBatch(packets)
        }

        while await queue.count < 2 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        // Let the producer park on waitingProducers for packet 2.
        try? await Task.sleep(for: .milliseconds(20))

        await queue.suspend()
        let remainder = await pushTask.value
        XCTAssertEqual(remainder.map(\.pts), [2, 3, 4])

        await queue.resume()
        var received: [Int64] = []
        for _ in 0..<2 {
            if let packet = await queue.pop() { received.append(packet.pts) }
        }
        let leftover = await queue.pushBatch(Array(remainder.prefix(2)))
        XCTAssertTrue(leftover.isEmpty)
        for _ in 0..<2 {
            if let packet = await queue.pop() { received.append(packet.pts) }
        }
        let finalLeftover = await queue.pushBatch(Array(remainder.dropFirst(2)))
        XCTAssertTrue(finalLeftover.isEmpty)
        if let packet = await queue.pop() { received.append(packet.pts) }

        XCTAssertEqual(received, [0, 1, 2, 3, 4])
    }
}

/// 320×240 H.264 + two AAC tracks (440/660 Hz); frames are grey `n * 5 % 256`, textured adds a shifted checkerboard.
enum FixtureClip {
    /// Off the main thread: the first writer of a process has CoreMedia check codec plug-in signatures.
    @concurrent static func write(to url: URL, seconds: Int, textured: Bool = false, fastStart: Bool = false) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.shouldOptimizeForNetworkUse = fastStart
        let fps: Int32 = 24
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320, AVVideoHeightKey: 240,
        ])
        video.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240,
        ])
        writer.add(video)

        let sampleRate = 48_000.0
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ]
        let audio = [AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings),
                     AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)]
        for input in audio {
            input.expectsMediaDataInRealTime = false
            input.languageCode = input === audio[0] ? "eng" : "fra"
            writer.add(input)
        }

        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        // Feed inputs round-robin: the writer interleaves tracks and stops accepting one until others catch up.
        let frames = Int(fps) * seconds
        let chunk = 1024
        let totalSamples = Int(sampleRate) * seconds
        var frame = 0
        var positions = [0, 0]
        var finished = [false, false, false]
        while finished.contains(false) {
            var progressed = false
            if !finished[0], video.isReadyForMoreMediaData {
                let buffer = try pixelBuffer(
                    pool: adaptor.pixelBufferPool, shade: UInt8(frame * 5 % 256), offset: textured ? frame : nil)
                adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
                frame += 1
                progressed = true
                if frame == frames { video.markAsFinished(); finished[0] = true }
            }
            for (track, input) in audio.enumerated() where !finished[track + 1] && input.isReadyForMoreMediaData {
                let count = min(chunk, totalSamples - positions[track])
                input.append(try sine(frequency: track == 0 ? 440 : 660, start: positions[track],
                                      count: count, sampleRate: sampleRate))
                positions[track] += count
                progressed = true
                if positions[track] == totalSamples { input.markAsFinished(); finished[track + 1] = true }
            }
            if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            if !progressed { try await Task.sleep(for: .milliseconds(2)) }
        }

        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func pixelBuffer(pool: CVPixelBufferPool?, shade: UInt8, offset: Int?) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
        else { CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer) }
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), Int32(shade), CVPixelBufferGetDataSize(buffer))
        if let offset, let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
            // 6-pixel cells: dark ones stay at `shade`, light ones are 160 brighter.
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let light = UInt8((Int(shade) + 160) % 256)
            for y in 0..<CVPixelBufferGetHeight(buffer) {
                for x in 0..<CVPixelBufferGetWidth(buffer) where ((x + offset) / 6 + y / 6) % 2 == 0 {
                    let pixel = base + y * stride + x * 4
                    pixel[0] = light; pixel[1] = light; pixel[2] = light
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private static func sine(frequency: Double, start: Int, count: Int, sampleRate: Double) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &format)
        var samples = [Int16](repeating: 0, count: count * 2)
        for i in 0..<count {
            let value = Int16(sin(2 * .pi * frequency * Double(start + i) / sampleRate) * 8000)
            samples[2 * i] = value
            samples[2 * i + 1] = value
        }
        let bytes = samples.count * 2
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                                           blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                           dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                                           blockBufferOut: &block)
        guard let block, let format else { throw CocoaError(.fileWriteUnknown) }
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
            presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &sample)
        guard let sample else { throw CocoaError(.fileWriteUnknown) }
        return sample
    }
}

extension SystemAudioRenderer {
    fileprivate func queuedAudio() -> [(pts: Double, frame: Int, music: [Float], voice: [Float])] {
        func floats(_ sample: CMSampleBuffer?) -> [Float] {
            guard let block = sample?.dataBuffer, let data = try? block.dataBytes() else { return [] }
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        return sampleHistory.map {
            let time = $0.sample.presentationTimeStamp
            return (time.seconds, Int(time.value), floats($0.sample), floats($0.voice))
        }
    }
}

extension MediaPlayer {
    /// Test clips would otherwise be heard. Volume only scales the output, so results are unaffected.
    static func muted() -> MediaPlayer {
        let player = MediaPlayer()
        player.volume = 0
        return player
    }
}
