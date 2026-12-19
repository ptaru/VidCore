import AVFoundation
import CoreVideo
import Network
import XCTest
@testable import VidCoreEngine

/// Drives the real engine (demuxer, decoders, worker, clock, audio output) through play,
/// seeks, audio-track switches, rapid volume changes and close on a generated clip; run under TSan.
@MainActor
final class PlaybackIntegrationTests: XCTestCase {
    private static var clipURL: URL?

    private func clip() async throws -> URL {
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

    private func waitUntil(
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

    func testOutOfBoundsEditsDiscardEmptyIntersections() {
        let player = MediaPlayer()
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
        let player = MediaPlayer()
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
        let player = MediaPlayer()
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
        let player = MediaPlayer()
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
        let player = MediaPlayer()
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

    /// A seek during playback still reads as playing to the controls, and a pause made
    /// before it lands makes it land paused on the target, with the clock stopped there.
    func testPauseDuringSeekFromPlayingLandsPaused() async throws {
        let player = MediaPlayer()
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

        // Without a pause, the seek resumes from the picture it showed.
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

    /// Seek B submitted while seek A is in flight must win, paused and playing; A at 3.2 s and
    /// B at 0.8 s make any A picture or clock time unmistakable.
    func testLatestSeekWinsOverAnEarlierSeekInFlight() async throws {
        let player = MediaPlayer()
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
        let player = MediaPlayer()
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
        let player = MediaPlayer()
        try await player.load(url: try await clip())
        player.play()
        await waitUntil("playing") { player.state == .playing }

        for index in [1, 0, 1] {
            await player.selectAudioTrack(at: index)
            XCTAssertEqual(player.selectedAudioTrackIndex, index)
            for step in 0..<20 { player.volume = Double(step % 5) / 4 }
            try await Task.sleep(for: .milliseconds(150))
            assertNoError(player)
        }
        player.volume = 0.3
        XCTAssertEqual(player.volume, 0.3)

        let before = player.currentTime
        await waitUntil("time to advance after switches") { player.currentTime > before + 0.2 }
        player.pause()
        await waitUntil("paused") { player.state == .paused }
        await player.close()
        XCTAssertEqual(player.state, .idle)
    }

    /// A seek right after play while the audio renderer is full used to deadlock: the seek
    /// paused the clock and then waited for the audio loop.
    func testCloseDuringPlaybackAndReload() async throws {
        let url = try await clip()
        let player = MediaPlayer()
        for _ in 0..<3 {
            try await player.load(url: url)
            player.play()
            try await Task.sleep(for: .milliseconds(200))
            await player.seek(to: 2)
            await player.close()
        }
        assertNoError(player)
    }

    /// An audio track change requested during an in-flight seek is refused (`canSwitchTracks`
    /// is false); one after it settles switches without moving the playhead or reviving old pictures.
    func testAudioTrackChangeIsRefusedDuringSeekAndKeepsThePositionAfter() async throws {
        let player = MediaPlayer()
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

    /// An external SRT shows for exactly its cue intervals, delay shifts them later, and seeking
    /// backwards restores the earlier cue.
    func testExternalSubtitleCuesFollowThePlayheadAndDelay() async throws {
        let player = MediaPlayer()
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

    /// Repeated load and close releases each file's decoder, so retained resources don't grow
    /// with the number of files opened.
    func testRepeatedLoadAndCloseReleasesDecoders() async throws {
        let url = try await clip()
        let player = MediaPlayer()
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

    /// Suspending a full `PacketQueue` mid-`pushBatch` (as on pause) must return the unpushed
    /// remainder instead of silently dropping packets and breaking the GOP.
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

/// A 320×240 H.264 clip with two AAC tracks (440/660 Hz). Frame `n` is flat grey `n * 5 % 256`;
/// `textured` clips draw a checkerboard shifted by `n` pixels so scalers have edges to differ on.
enum FixtureClip {
    static func write(to url: URL, seconds: Int, textured: Bool = false, fastStart: Bool = false) async throws {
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
