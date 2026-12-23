import XCTest
@testable import VidCoreEngine

extension PlaybackIntegrationTests {
    func queuedPlayer(external: URL? = nil) async throws -> MediaPlayer {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mpeg2-interlaced", withExtension: "mkv"))
        let player = MediaPlayer.muted()
        try await player.load(url: url)
        if let external {
            let failures = await player.loadExternalAudio([external])
            XCTAssertTrue(failures.isEmpty)
            XCTAssertNotNil(player.selectedExternalAudioTrack)
        }
        let decoder = try XCTUnwrap(player.decoder)
        // Reproduce a short clip whose reader has reached EOF while the pictures are still queued.
        var queued: [FFmpegDemuxerPacket] = []
        while true {
            let batch = try await decoder.demuxNextPackets(maxCount: 32)
            if batch.isEmpty { break }
            queued.append(contentsOf: batch.filter { $0.isVideo })
        }
        await player.packetQueue.prepend(queued)
        await player.packetQueue.close()
        return player
    }

    func testConsecutiveBufferedSeeksCoverShortStep() async throws {
        let player = try await queuedPlayer()
        await player.seek(to: 1)
        XCTAssertEqual(player.lastSeekTiming?.path, .buffered)
        await player.seek(to: 1.04)
        XCTAssertEqual(player.currentTime, 1.04, accuracy: 0.04)
        XCTAssertEqual(try XCTUnwrap(player.currentFrame?.presentationTime), 1.04, accuracy: 0.04)
        await player.close()
    }

    func testScrubTakesOverPlayingSkip() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        player.play()
        let generation = player.seekRequestGeneration
        let skip = Task { await player.seek(to: 2.0) }
        while player.state == .playing, player.seekRequestGeneration == generation { await Task.yield() }
        XCTAssertEqual(player.state, .seeking)
        XCTAssertTrue(player.isPlayingOrResuming)
        player.startScrub()
        player.scrub(to: 1.2)
        await player.endScrub()
        await skip.value
        XCTAssertTrue(player.isPlaying, "after takeover: \(player.state)")
        await player.close()
    }

    func testLatestTransportIntentDuringSkip() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        player.play()
        let generation = player.seekRequestGeneration
        let skip = Task { await player.seek(to: 2.0) }
        while player.state == .playing, player.seekRequestGeneration == generation { await Task.yield() }
        XCTAssertEqual(player.state, .seeking)
        player.pause()
        player.play()
        await skip.value
        XCTAssertTrue(player.isPlaying, "after pause then play: \(player.state)")
        await player.close()
    }

    func testStationarySliderReleaseKeepsUnreadPictures() async throws {
        let player = try await queuedPlayer()
        await player.seek(to: 1)
        await player.beginScrub()
        await player.endScrub()
        player.play()
        await waitUntil("finish") { player.state == .finished }
        XCTAssertGreaterThan(player.playbackClock.getCurrentTime(), 2.9)
        await player.close()
    }

    func testCancelledScrubReleaseStartsClock() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        player.play()
        await player.beginScrub()
        player.scrub(to: 1)
        let end = Task { await player.endScrub() }
        while player.isScrubbing { await Task.yield() }
        end.cancel()
        await end.value
        await waitUntil("clock after cancelled release") { player.playbackClock.getCurrentTime() > 1.2 }
        XCTAssertTrue(player.isPlaying && player.playbackClock.rate > 0, "state \(player.state) clock \(player.playbackClock.rate)")
        await player.close()
    }

    func testExternalAudioRebuildsWithBufferedVideo() async throws {
        let player = try await queuedPlayer(external: clip())
        await player.seek(to: 1)
        XCTAssertEqual(player.lastSeekTiming?.path, .decoded)
        player.play()
        await waitUntil("external audio after seek") { player.currentTime > 1.3 }
        await player.seek(to: 0.5)
        await waitUntil("external audio after rewind") { player.currentTime > 0.8 }
        let output = try XCTUnwrap(player.audioOutput as? SystemAudioRenderer)
        let stats = await output.diagnostics()
        XCTAssertGreaterThan(stats.bufferedHeadroomMs, 0)
        await player.close()
    }

    func testDemuxBatchRemainsContiguousWhenQuiesced() async throws {
        let queue = PacketQueue(maxSize: 2)
        let packets = (0..<8).map { index in
            let packet = FFmpegDemuxerPacket()
            packet.pts = Int64(index)
            return packet
        }
        let producer = Task { await queue.pushDemuxBatch(packets) }
        while await queue.count < 2 { await Task.yield() }
        await queue.suspend()
        await producer.value
        let all = await queue.popAll()
        XCTAssertEqual(all.map(\.pts), packets.map(\.pts))
        await queue.prepend(Array(all.dropFirst(3)))
        await queue.resume()
        let suffix = await queue.popBatch(maxCount: 8)
        XCTAssertEqual(suffix.map(\.pts), [3, 4, 5, 6, 7])
    }

    func testClosedQueueWaitsWhilePausedAndCancels() async throws {
        let queue = PacketQueue()
        await queue.close()
        await queue.suspend()
        var resumed = false
        let waiter = Task {
            await queue.waitUntilResumed()
            resumed = true
        }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(resumed)
        await queue.resume()
        await waiter.value
        XCTAssertTrue(resumed)
        await queue.suspend()
        let cancelled = Task { await queue.waitUntilResumed() }
        await Task.yield()
        cancelled.cancel()
        await cancelled.value
    }

    func testRapidSkipsScrubsAndPauseResumeKeepClockAndTarget() async throws {
        let player = MediaPlayer.muted()
        try await player.load(url: try await clip())
        player.play()
        for cycle in 0..<4 {
            var seeks: [Task<Void, Never>] = []
            for step in 0..<8 {
                let target = Double((cycle * 7 + step * 11) % 30) / 10
                seeks.append(Task { await player.seek(to: target) })
                try await Task.sleep(for: .milliseconds(3))
            }
            for seek in seeks { await seek.value }
            XCTAssertEqual(player.state, .playing)
            player.startScrub()
            for step in 0..<16 {
                let target = Double((step * 7) % 30) / 10
                player.scrub(to: target)
                await Task.yield()
            }
            player.pause()
            await player.endScrub()
            XCTAssertEqual(player.state, .paused)
            XCTAssertEqual(player.playbackClock.getCurrentTime(), 1.5, accuracy: 0.08)
            player.play()
            player.pause()
            player.play()
            await waitUntil("clock moving after burst") { player.playbackClock.getCurrentTime() > 1.65 }
            XCTAssertTrue(player.isPlaying)
        }
        await waitUntil("complete playback after bursts") { player.state == .finished }
        XCTAssertGreaterThan(player.playbackClock.getCurrentTime(), 3.9)
        await player.close()
    }
}
