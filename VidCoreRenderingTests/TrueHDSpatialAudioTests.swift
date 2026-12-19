import AVFoundation
import XCTest
@testable import VidCoreEngine

final class TrueHDSpatialAudioTests: XCTestCase {
    func testSpatialFallbackKeepsPrerollQueuedInputAndDrainTail() {
        var history = SpatialSourceHistory()
        let packets = [1.0, 1.8, 2.1, 2.4].map { time in
            let packet = FFmpegDemuxerPacket()
            packet.presentationTime = time
            return packet
        }
        history.append([packets[0]], playhead: nil)
        history.append([packets[1], packets[2]], playhead: nil)
        history.append([packets[3]], playhead: 2)
        XCTAssertEqual(history.packets.map(\.presentationTime), [1.8, 2.1, 2.4])
        history.append([], playhead: 2)
        XCTAssertEqual(history.packets.map(\.presentationTime), [1.8, 2.1, 2.4])
    }

    func testAutomaticLayoutUsesExplicitSpeakerLayoutAndRespectsOverrides() {
        let wide = SpatialOutputRoute(device: 1, uid: "wide", sampleRate: 48000,
                                      layoutTag: kAudioChannelLayoutTag_Atmos_9_1_6)
        let stereo = SpatialOutputRoute(device: 2, uid: "stereo", sampleRate: 44100,
                                        layoutTag: kAudioChannelLayoutTag_Stereo)
        let unknown = SpatialOutputRoute(device: 3, uid: "unknown", sampleRate: 48000, layoutTag: nil)
        XCTAssertEqual(TrueHDLayout.resolve(TrueHDLayout.automatic, for: wide), .nine)
        XCTAssertEqual(TrueHDLayout.resolve(TrueHDLayout.automatic, for: stereo), .seven)
        XCTAssertEqual(TrueHDLayout.resolve(TrueHDLayout.automatic, for: unknown), .seven)
        XCTAssertEqual(TrueHDLayout.resolve(TrueHDLayout.automatic, for: nil), .seven)
        XCTAssertEqual(TrueHDLayout.resolve(12, for: wide), .seven)
        XCTAssertEqual(TrueHDLayout.resolve(16, for: stereo), .nine)
        XCTAssertEqual(TrueHDLayout.resolve(99, for: wide), .seven)
    }

    func testSpatialRouteObservationEndsWithSession() {
        let change = expectation(description: "Output change")
        let wake = expectation(description: "System wake")
        change.assertForOverFulfill = true
        wake.assertForOverFulfill = true
        var observer: SpatialRouteObservation? = SpatialRouteObservation(device: nil) { woke in
            if woke { wake.fulfill() } else { change.fulfill() }
        }
        func notify() {
            NotificationCenter.default.post(name: AudioOutputRouting.didChangeNotification, object: nil)
            NotificationCenter.default.post(name: AudioOutputRouting.didWakeNotification, object: nil)
        }
        withExtendedLifetime(observer) { notify() }
        observer = nil
        notify()
        wait(for: [change, wake], timeout: 1)
    }

    func testAPACHeightChannelRoundTrip() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires APAC") }
        for layout in TrueHDLayout.allCases { try await roundTrip(layout) }
    }

    @available(macOS 26, *)
    private func roundTrip(_ layout: TrueHDLayout) async throws {
        let channels = layout.rawValue
        let encoder = try APACEncoder(layout: layout)
        let format = encoder.format
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format.description)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var encoded: [EncodedAPAC] = []
        for block in 0..<16 {
            var samples = [Float](repeating: 0, count: 1024 * channels)
            for frame in 0..<1024 {
                let phase = Double(block * 1024 + frame) * .pi / 24
                samples[frame * channels + channels - 1] = 0.25 * Float(sin(phase))
            }
            encoded += try encoder.encode(samples)
        }
        encoded += try encoder.encode(nil)
        XCTAssertTrue(encoded.first?.independent == true)
        XCTAssertEqual(encoded.count * 1024, 16 * 1024 + encoder.delay)
        for (i, data) in encoded.enumerated() {
            let packet = SpatialPacket(payload: data, time: Double(i * 1024) / 48000, trim: 0, endTrim: 0)
            let sample = try XCTUnwrap(packet.sample(format))
            XCTAssertTrue(input.append(sample))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var peak = [Float](repeating: 0, count: channels)
        while let sample = output.copyNextSampleBuffer() {
            let block = try XCTUnwrap(sample.dataBuffer)
            let length = CMBlockBufferGetDataLength(block)
            var pcm = [Float](repeating: 0, count: length / 4)
            XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &pcm), noErr)
            for (i, value) in pcm.enumerated() { peak[i % channels] = max(peak[i % channels], abs(value)) }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThan(peak[channels - 1], 0.15)
        XCTAssertLessThan(peak.dropLast().max()!, 0.01)
    }

    func testReplayUsesPrerollAndTrimsAtClock() {
        var history = SpatialReplay()
        for i in 0..<12 {
            let payload = EncodedAPAC(data: Data([UInt8(i)]), independent: i.isMultiple(of: 4))
            history.append(SpatialPacket(payload: payload, time: Double(i * 1024) / 48000,
                                         trim: 0, endTrim: i == 11 ? 150 : 0))
        }
        let replay = history.packets(from: Double(9 * 1024 + 128) / 48000)
        XCTAssertEqual(replay.map { Int($0.data[0]) }, Array(4..<12))
        XCTAssertEqual(replay.map(\.trim), [1024, 1024, 1024, 1024, 1024, 128, 0, 0])
        XCTAssertEqual(replay.last?.endTrim, 150)
        XCTAssertTrue(history.packets(from: 1).isEmpty)
    }

    func testFlushObserverStopsAtTimelineBoundary() {
        let renderer = AVSampleBufferAudioRenderer()
        let observed = expectation(description: "One automatic flush")
        observed.assertForOverFulfill = true
        let post = {
            NotificationCenter.default.post(name: .AVSampleBufferAudioRendererWasFlushedAutomatically,
                object: renderer, userInfo: [AVSampleBufferAudioRendererFlushTimeKey:
                    NSValue(time: CMTime(value: 3, timescale: 2))])
        }
        var observer: SpatialFlushObservation? = SpatialFlushObservation(renderer: renderer) { time in
            XCTAssertEqual(time, 1.5)
            observed.fulfill()
        }
        withExtendedLifetime(observer) { post() }
        observer = nil
        post()
        wait(for: [observed], timeout: 1)
    }

    func testSpatialEligibility() {
        guard #available(macOS 26, *) else { return }
        func eligible(_ atmos: Bool, _ rate: Int) -> Bool {
            SpatialCodec(config: ["audioCodecName": "truehd", "audioTrueHDAtmos": atmos,
                                  "audioSampleRate": rate]) == .trueHD
        }
        XCTAssertTrue(eligible(true, 48000))
        XCTAssertFalse(eligible(false, 48000))
        XCTAssertFalse(eligible(true, 96000))
        var config: [String: Any] = ["audioCodecName": "dts", "audioSampleRate": 48000]
        XCTAssertNil(SpatialCodec(config: config))
        config["audioDTSHDMA"] = true
        XCTAssertEqual(SpatialCodec(config: config), .dtsX)
        config["audioSampleRate"] = 96000
        XCTAssertNil(SpatialCodec(config: config))
    }

    func testEncoderCrossesSyncPackets() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires APAC") }
        let encoder = try APACEncoder()
        var seed: UInt32 = 1
        var count = 0
        for _ in 0..<160 {
            let noise = (0..<(12 * 1024)).map { _ -> Float in
                seed = seed &* 1664525 &+ 1013904223
                return Float(Int32(bitPattern: seed)) / Float(Int32.max) * 0.1
            }
            count += try encoder.encode(noise).count
        }
        count += try encoder.encode(nil).count
        XCTAssertEqual(count * 1024, 160 * 1024 + encoder.delay)
    }

    func testDTSProbeRejectsInvalidPacketsBeforeEncoderSetup() {
        for layout in TrueHDLayout.allCases {
            XCTAssertThrowsError(try SpatialAudioSession.probeDTS(Data(), layout: layout))
            XCTAssertThrowsError(try SpatialAudioSession.probeDTS(Data(count: 65537), layout: layout))
            let truncated = Data([0x7f, 0xfe, 0x80, 0x01])
            XCTAssertThrowsError(try SpatialAudioSession.probeDTS(truncated, layout: layout)) { error in
                guard case APACEncoder.Failure.decoder(512) = error else {
                    return XCTFail("Unexpected DTS probe failure: \(error)")
                }
            }
        }
    }

    func testDTSRejectsTruncatedCoreBeforeEmittingAudio() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires APAC") }
        let stream = try SpatialAudioSession(floor: nil, codec: .dtsX)
        XCTAssertThrowsError(try stream.push(Data([0x7f, 0xfe, 0x80, 0x01]), time: 0))
        XCTAssertThrowsError(try stream.finish())
    }

    func testRejectsInvalidMajorSync() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires APAC") }
        let stream = try SpatialAudioSession(floor: nil)
        XCTAssertTrue(try stream.push(Data(repeating: 0, count: 16), time: 0).isEmpty)
        XCTAssertThrowsError(try stream.push(Data([0, 4, 0, 0, 0xf8, 0x72, 0x6f, 0xba]), time: 1))
    }
}
