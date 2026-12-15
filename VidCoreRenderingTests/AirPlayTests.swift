import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import XCTest
@testable import VidCore
@testable import VidCoreEngine

final class AirPlayTests: XCTestCase {
    /// A flat-colour clip, or with `noise` a picture no encoder can compress below its target.
    private func makeTestMP4(
        durationSeconds: Double = 6.0, fps: Int32 = 30, noise: Bool = false, codec: AVVideoCodecType = .h264
    ) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreAirPlayTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("fixture.mp4")

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 180,
            AVVideoCompressionPropertiesKey: [
                AVVideoMaxKeyFrameIntervalKey: Int(fps),
                AVVideoAverageBitRateKey: 800_000,
            ],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180,
            ]
        )
        writer.add(videoInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        writer.add(audioInput)

        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int(durationSeconds * Double(fps))
        var frameIndex = 0
        var videoFinished = false

        let sampleRate: Int32 = 48_000
        let samplesPerBuffer = 1024
        let totalAudioSamples = Int(durationSeconds * Double(sampleRate))
        var audioOffset = 0
        var audioFinished = false
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )

        while !videoFinished || !audioFinished {
            var didAppend = false
            let videoTime = Double(frameIndex) / Double(fps)
            let audioTime = Double(audioOffset) / Double(sampleRate)

            if !videoFinished && (audioFinished || videoTime <= audioTime) && videoInput.isReadyForMoreMediaData {
                var pixelBuffer: CVPixelBuffer?
                CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    320,
                    180,
                    kCVPixelFormatType_32BGRA,
                    nil,
                    &pixelBuffer
                )
                if let pb = pixelBuffer {
                    CVPixelBufferLockBaseAddress(pb, [])
                    if let base = CVPixelBufferGetBaseAddress(pb) {
                        let bytes = CVPixelBufferGetBytesPerRow(pb) * 180
                        if noise {
                            var generator = SystemRandomNumberGenerator()
                            let words = base.bindMemory(to: UInt64.self, capacity: bytes / 8)
                            for i in 0..<(bytes / 8) { words[i] = generator.next() }
                        } else {
                            memset(base, Int32((frameIndex * 3) % 255), bytes)
                        }
                    }
                    CVPixelBufferUnlockBaseAddress(pb, [])
                    let pts = CMTime(value: CMTimeValue(frameIndex), timescale: fps)
                    adaptor.append(pb, withPresentationTime: pts)
                }
                frameIndex += 1
                if frameIndex >= totalFrames {
                    videoInput.markAsFinished()
                    videoFinished = true
                }
                didAppend = true
            } else if !audioFinished && audioInput.isReadyForMoreMediaData, let formatDesc {
                let count = min(samplesPerBuffer, totalAudioSamples - audioOffset)
                var blockBuffer: CMBlockBuffer?
                let byteCount = count * 8
                CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault,
                    memoryBlock: nil,
                    blockLength: byteCount,
                    blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil,
                    offsetToData: 0,
                    dataLength: byteCount,
                    flags: kCMBlockBufferAssureMemoryNowFlag,
                    blockBufferOut: &blockBuffer
                )
                if let blockBuffer {
                    var ptr: UnsafeMutablePointer<CChar>?
                    CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &ptr)
                    if let ptr {
                        let floats = UnsafeMutableRawPointer(ptr).bindMemory(to: Float.self, capacity: count * 2)
                        let twoPiF = 2.0 * Double.pi * 440.0
                        for i in 0..<count {
                            let sample = Float(sin(twoPiF * Double(audioOffset + i) / Double(sampleRate)) * 0.25)
                            floats[i * 2] = sample
                            floats[i * 2 + 1] = sample
                        }
                    }
                    var sampleBuffer: CMSampleBuffer?
                    let pts = CMTime(value: CMTimeValue(audioOffset), timescale: sampleRate)
                    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                        allocator: kCFAllocatorDefault,
                        dataBuffer: blockBuffer,
                        formatDescription: formatDesc,
                        sampleCount: count,
                        presentationTimeStamp: pts,
                        packetDescriptions: nil,
                        sampleBufferOut: &sampleBuffer
                    )
                    if let sampleBuffer {
                        audioInput.append(sampleBuffer)
                    }
                }
                audioOffset += count
                if audioOffset >= totalAudioSamples {
                    audioInput.markAsFinished()
                    audioFinished = true
                }
                didAppend = true
            }

            if !didAppend {
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "Fixture writer failed: \(writer.error?.localizedDescription ?? "unknown")")
        return url
    }

    func testFFmpegMuxerFragmentedMP4AndSeekTFDT() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let keyframes = FFmpegMuxer.keyframeTimestamps(for: fixture, streamIndex: 0).map(\.doubleValue)
        XCTAssertGreaterThanOrEqual(keyframes.count, 4)

        let muxer = try FFmpegMuxer.fragmentedMP4()
        muxer.preserveCopiedTimestamps = true
        try muxer.addCopiedStreams(from: fixture, streamIndices: [0, 1], startTime: 2.0, endTime: 4.0, alignToKeyframe: true)
        muxer.fragmentBaseTimeOffset = muxer.copyOrigin
        try muxer.writeHeader()

        let initData = try muxer.drainInitSegment()
        XCTAssertTrue(Self.containsBox(initData, fourCC: "ftyp"))
        XCTAssertTrue(Self.containsBox(initData, fourCC: "moov"))

        try muxer.copyPackets(through: .infinity)
        let fragment = try muxer.flushFragment()
        XCTAssertTrue(Self.containsBox(fragment, fourCC: "moof"))
        XCTAssertTrue(Self.containsBox(fragment, fourCC: "mdat"))

        let tfdtValues = Self.extractTFDTValues(from: fragment)
        XCTAssertFalse(tfdtValues.isEmpty)
        XCTAssertTrue(tfdtValues.allSatisfy { $0 > 0 }, "Seeked segment tfdt should be non-zero, got \(tfdtValues)")
        muxer.abort()
    }

    /// A stopped session (AirPlay route dropped) must serve its stream again after restarting.
    func testStoppedSessionServesAgainAfterRestart() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 4.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        func status(_ url: URL) async throws -> Int {
            var request = URLRequest(url: url)
            request.setValue("bytes=0-63", forHTTPHeaderField: "Range")
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        let session = AirPlaySession(configuration: .init(
            sourceURL: fixture, duration: 4, segmentDuration: 2, forceReencode: false))
        for attempt in 1...2 {
            let url = try await session.start(loopbackOnly: true)
            let code = try await status(url.deletingLastPathComponent().appendingPathComponent("v0/seg_0.m4s"))
            XCTAssertTrue([200, 206].contains(code), "start \(attempt) served \(code)")
            await session.stop()
        }
    }

    func testAirPlaySessionStreamCopyEndToEnd() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        var picture = VideoPictureAdjustments()
        picture.processing.toneMapping = .system
        picture.processing.dither = .ordered
        picture.processing.adaptiveQuality = true

        let config = AirPlayStreamConfiguration(
            sourceURL: fixture,
            duration: 6.0,
            picture: picture,
            segmentDuration: 2.0,
            forceReencode: false
        )
        let session = AirPlaySession(configuration: config)
        let masterURL = try await session.start(initialTime: 0, loopbackOnly: true)
        let isStreamCopy = await session.isStreamCopy
        XCTAssertTrue(isStreamCopy)

        do {
            let (masterData, masterResp) = try await URLSession.shared.data(from: masterURL)
            XCTAssertEqual((masterResp as? HTTPURLResponse)?.statusCode, 200)
            let masterText = String(decoding: masterData, as: UTF8.self)
            XCTAssertTrue(masterText.contains("#EXT-X-STREAM-INF"))
            XCTAssertTrue(masterText.contains("v0.m3u8"))
            XCTAssertTrue(masterText.hasSuffix("\n"))
            XCTAssertTrue(masterText.contains("#EXT-X-MEDIA:TYPE=AUDIO"), masterText)
            XCTAssertTrue(masterText.contains("AUDIO=\"aac-stereo\""), masterText)
            XCTAssertTrue(masterText.contains("CODECS=\"avc1.64"), masterText)
            XCTAssertTrue(masterText.contains("VIDEO-RANGE=SDR"), masterText)
            XCTAssertTrue(masterText.contains("#EXT-X-I-FRAME-STREAM-INF"), masterText)
            // The fixture compresses well under 1 Mbps; advertised rates must be measured, not a fixed floor.
            let peak = try XCTUnwrap(Self.attribute("BANDWIDTH", in: masterText))
            let average = try XCTUnwrap(Self.attribute("AVERAGE-BANDWIDTH", in: masterText))
            XCTAssertGreaterThan(average, 10_000)
            XCTAssertLessThanOrEqual(average, peak)
            XCTAssertLessThan(peak, 5_000_000)

            // URLSession asks for gzip and inflates it; playlists come compressed, media not.
            XCTAssertEqual((masterResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
            let mediaURL = masterURL.deletingLastPathComponent().appendingPathComponent("v0.m3u8")
            let (mediaData, mediaResp) = try await URLSession.shared.data(from: mediaURL)
            XCTAssertEqual((mediaResp as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual((mediaResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
            let mediaText = String(decoding: mediaData, as: UTF8.self)
            XCTAssertTrue(mediaText.contains("#EXT-X-PLAYLIST-TYPE:VOD"))
            XCTAssertTrue(mediaText.contains("#EXT-X-ENDLIST"))

            let initURL = masterURL.deletingLastPathComponent().appendingPathComponent("v0/init.mp4")
            var rangeReq = URLRequest(url: initURL)
            rangeReq.setValue("bytes=0-63", forHTTPHeaderField: "Range")
            let (partialData, partialResp) = try await URLSession.shared.data(for: rangeReq)
            XCTAssertEqual((partialResp as? HTTPURLResponse)?.statusCode, 206)
            XCTAssertNil((partialResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Encoding"))
            XCTAssertEqual(partialData.count, 64)

            let base = masterURL.deletingLastPathComponent()
            let iFrames = String(decoding: try await URLSession.shared.data(from: base.appendingPathComponent("i0.m3u8")).0, as: UTF8.self)
            XCTAssertTrue(iFrames.contains("#EXT-X-I-FRAMES-ONLY"), iFrames)
            let keyframe = try await URLSession.shared.data(from: base.appendingPathComponent("i0/seg_1.m4s")).0
            XCTAssertTrue(Self.containsBox(keyframe, fourCC: "moof"))
            XCTAssertEqual(Self.extractTFDTValues(from: keyframe).count, 1)

            try await assertSegmentContinuity(masterURL: masterURL, expectedDuration: 6.0)
            try await verifyHLSPlayback(masterURL: masterURL, targetSeconds: 2.5)

            await session.stop()
        } catch {
            await session.stop()
            throw error
        }
    }

    /// Video and audio renditions built after a seek share a timeline. A replaced rendition shuts
    /// down when idle; the last requested video and audio stay up (they go quiet when buffered).
    func testIdleShutdownSparesRenditionsInUse() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let stream = try await AirPlayHLSStream.make(
            configuration: .init(sourceURL: fixture, duration: 6, segmentDuration: 2, forceReencode: true),
            initialTime: 0)
        do {
            let info = stream.info
            XCTAssertGreaterThanOrEqual(info.videoVariants.count, 2, info.summary)
            let first = info.videoVariants[0].id, second = info.videoVariants[1].id
            let audio = try XCTUnwrap(info.audioRenditions.first?.id)
            let base = URL(string: "http://127.0.0.1/")!
            for resource in ["\(first)/seg_0.m4s", "\(audio)/seg_0.m4s", "\(second)/seg_1.m4s"] {
                let body = try await stream.body(for: resource, userAgent: nil, baseURL: base)
                XCTAssertNotNil(body, resource)
            }

            // Generation ahead finishes before a rendition can be shut down.
            var states: [String: Bool] = [:]
            for _ in 0..<50 {
                await stream.suspendIdleRenditions(replacedAfter: .zero, activeAfter: .seconds(60))
                let renditions = await stream.diagnostics().renditions
                states = Dictionary(uniqueKeysWithValues: renditions.map { ($0.id, $0.isActive) })
                if states[first] == false { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(states[first], false, "the replaced variant stays up")
            XCTAssertEqual(states[second], true, "the variant in use was shut down")
            XCTAssertEqual(states[audio], true, "the audio in use was shut down")

            let diagnostics = await stream.diagnostics()
            XCTAssertEqual(diagnostics.renditions.first { $0.id == second }?.idleShutdownSeconds, 300)
            XCTAssertEqual(diagnostics.renditions.first { $0.id == first }?.idleShutdownSeconds, 20)
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    /// A reload that leaves video alone keeps the running renditions; one that changes video builds its own.
    func testReloadKeepsVideoRenditionsWhenVideoIsUnchanged() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        func config(audio: Int = -1, forceReencode: Bool = false) -> AirPlayStreamConfiguration {
            .init(sourceURL: fixture, duration: 6, audioStreamIndex: audio, segmentDuration: 2, forceReencode: forceReencode)
        }
        func requests(_ session: AirPlaySession, _ id: String) async -> Int? {
            await session.diagnostics()?.renditions.first { $0.id == id }?.requests
        }

        let first = AirPlaySession(configuration: config())
        let firstURL = try await first.start(initialTime: 0, loopbackOnly: true)
        let (_, firstResponse) = try await URLSession.shared.data(
            from: firstURL.deletingLastPathComponent().appendingPathComponent("v0/seg_0.m4s"))
        XCTAssertEqual((firstResponse as? HTTPURLResponse)?.statusCode, 200)

        let second = AirPlaySession(configuration: config(audio: 1), reusing: first)
        let secondURL = try await second.start(initialTime: 0, loopbackOnly: true)
        let carried = await requests(second, "v0")
        XCTAssertEqual(carried, 1)
        await first.stop()
        let (_, secondResponse) = try await URLSession.shared.data(
            from: secondURL.deletingLastPathComponent().appendingPathComponent("v0/seg_1.m4s"))
        XCTAssertEqual((secondResponse as? HTTPURLResponse)?.statusCode, 200, "shared video stopped with its first session")

        let third = AirPlaySession(configuration: config(audio: 1, forceReencode: true), reusing: second)
        _ = try await third.start(initialTime: 0, loopbackOnly: true)
        let fresh = await requests(third, "v0")
        XCTAssertEqual(fresh, 0, "re-encoded video reused the copied variant")
        await second.stop()
        await third.stop()
    }

    func testAirPlaySeekedRenditionsShareTimeline() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let config = AirPlayStreamConfiguration(
            sourceURL: fixture, duration: 6.0, segmentDuration: 2.0, forceReencode: false)

        let seeked = AirPlaySession(configuration: config)
        let seekedMaster = try await seeked.start(initialTime: 0, loopbackOnly: true)
        do {
            let base = seekedMaster.deletingLastPathComponent()
            // Segment 2 is built after a seek from segment 0 in both renditions.
            let videoTimes = try await Self.presentationTimes(base: base, rendition: "v0", segments: [0, 2])
            let video = try XCTUnwrap(videoTimes.first { $0 > 3 })
            let audioTimes = try await Self.presentationTimes(base: base, rendition: "a0", segments: [0, 2]).filter { $0 > 3 }
            XCTAssertGreaterThan(audioTimes.count, 50)
            guard audioTimes.count > 2 else { return }
            // Copied audio starts at its first packet at or after the window start: up to a packet
            // plus the source's encoder priming after the keyframe.
            XCTAssertLessThanOrEqual(abs(audioTimes[0] - video), 0.08, "seeked A/V start: video \(video) audio \(audioTimes[0])")
            let sequential = try await Self.presentationTimes(base: base, rendition: "a0", segments: [0, 1, 2])
                .filter { $0 >= audioTimes[0] - 0.001 }
            XCTAssertEqual(audioTimes.count, sequential.count)
            XCTAssertLessThanOrEqual(zip(audioTimes, sequential).map { abs($0 - $1) }.max() ?? 0, 0.001)
            let gaps = zip(audioTimes.dropFirst(), audioTimes).map { $0 - $1 }
            XCTAssertLessThanOrEqual(gaps.max() ?? 0, 0.03, "seeked audio gap: \(audioTimes.prefix(6))")
            XCTAssertGreaterThan(gaps.min() ?? 1, 0, "seeked audio went backwards: \(audioTimes.prefix(6))")
            await seeked.stop()
        } catch {
            await seeked.stop()
            throw error
        }
    }

    /// Presentation times of a rendition's segments read with its init segment. The demuxer
    /// counts from the file's first packet, so start with segment 0 for the stream's own times.
    private static func presentationTimes(base: URL, rendition: String, segments: [Int]) async throws -> [Double] {
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("\(rendition)/init.mp4")).0
        for segment in segments {
            data += try await URLSession.shared.data(from: base.appendingPathComponent("\(rendition)/seg_\(segment).m4s")).0
        }
        return try demuxedTimes(data).all.sorted()
    }

    private static func demuxedTimes(_ data: Data) throws -> (video: [Double], audio: [Double], all: [Double]) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("airplay-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let demuxer = try FFmpegDemuxer(url: file)
        defer { demuxer.close() }
        var video: [Double] = [], audio: [Double] = []
        while true {
            var status = FFmpegDemuxReadStatus.packet
            var code: Int32 = 0
            guard let packet = demuxer.readPacket(
                status: &status, code: &code, videoOnly: false, skipAudio: false, audioEndFloor: -.infinity
            ) else {
                if status == .endOfFile || status == .failed { break }
                continue
            }
            if packet.isVideo { video.append(packet.presentationTime) } else if packet.isAudio { audio.append(packet.presentationTime) }
        }
        return (video, audio, video + audio)
    }

    private static func attribute(_ name: String, in playlist: String) -> Int? {
        guard let range = playlist.range(of: "[,:]\(name)=([0-9]+)", options: .regularExpression) else { return nil }
        return Int(playlist[range].split(separator: "=").last ?? "")
    }

    func testAirPlayMeasuredStreamCopyBitrates() {
        typealias P = AirPlayDeliveryPlanner
        let windows = [
            AirPlaySegmentWindow(index: 0, start: 0, end: 2),
            AirPlaySegmentWindow(index: 1, start: 2, end: 4),
            AirPlaySegmentWindow(index: 2, start: 4, end: 5),
        ]
        let index = [
            AirPlayKeyframeIndexEntry(time: 0, byteOffset: 1_000),
            AirPlayKeyframeIndexEntry(time: 2, byteOffset: 1_001_000),   // 1 MB in 2 s = 4 Mbps
            AirPlayKeyframeIndexEntry(time: 4, byteOffset: 4_001_000),   // 3 MB in 2 s = 12 Mbps
        ]
        // Final window runs to end of file: 0.5 MB in 1 s = 4 Mbps.
        let rates = P.measuredStreamCopyBitrates(windows: windows, index: index, fileSize: 4_501_000, duration: 5)
        XCTAssertEqual(rates, AirPlayStreamBitrates(average: 7_200_000, peak: 12_000_000))

        // Non-interleaved file: keyframe spans hold half the file, so rates scale to the file mean.
        let sparse = P.measuredStreamCopyBitrates(windows: windows, index: index, fileSize: 4_501_000, duration: 2.5)
        XCTAssertEqual(sparse?.average, 14_403_200)
        XCTAssertEqual(sparse?.peak, 24_005_334)

        // Without byte offsets nothing can be measured; the estimate uses the file's mean rate.
        let unknown = index.map { AirPlayKeyframeIndexEntry(time: $0.time, byteOffset: -1) }
        XCTAssertNil(P.measuredStreamCopyBitrates(windows: windows, index: unknown, fileSize: 4_501_000, duration: 5))
        XCTAssertEqual(
            P.estimatedStreamCopyBitrates(fileSize: 4_500_000, duration: 5, width: 1920),
            AirPlayStreamBitrates(average: 7_200_000, peak: 10_800_000)
        )
    }

    /// An interlaced source is never copied: it is deinterlaced one picture per field, advertised
    /// and encoded at field rate.
    func testInterlacedSourceEncodesAtFieldRate() async throws {
        let fixture = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "mpeg2-interlaced", withExtension: "mkv"), "missing fixture")
        let source = await MediaExporter.source(of: fixture)
        XCTAssertEqual(source?.isInterlaced, true)
        let session = AirPlaySession(configuration: AirPlayStreamConfiguration(
            sourceURL: fixture, duration: 3, segmentDuration: 2))
        let masterURL = try await session.start(initialTime: 0, loopbackOnly: true)
        do {
            let isStreamCopy = await session.isStreamCopy
            XCTAssertFalse(isStreamCopy)
            let master = String(decoding: try await URLSession.shared.data(from: masterURL).0, as: UTF8.self)
            let variants = master.split(separator: "\n").filter { $0.hasPrefix("#EXT-X-STREAM-INF:") }
            XCTAssertFalse(variants.isEmpty, master)
            XCTAssertTrue(variants.allSatisfy { $0.contains("FRAME-RATE=50.000") }, master)
            let segment = try await URLSession.shared.data(
                from: masterURL.deletingLastPathComponent().appendingPathComponent("v0/seg_0.m4s")).0
            let samples = try XCTUnwrap(Self.trunSampleCount(segment))
            XCTAssertGreaterThanOrEqual(samples, 95)
            XCTAssertLessThanOrEqual(samples, 101)
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
    }

    private static func trunSampleCount(_ data: Data) -> Int? {
        let bytes = [UInt8](data)
        let type = Array("trun".utf8)
        guard bytes.count >= 16 else { return nil }
        for i in 4..<(bytes.count - 12) where Array(bytes[i..<(i + 4)]) == type {
            let at = i + 8
            return Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        }
        return nil
    }

    /// With every sample indexed (MP4) a window's rate is the video's own bytes; otherwise the
    /// keyframe spans less the other streams' declared rates.
    func testAirPlayVideoOnlyStreamCopyBitrates() {
        typealias P = AirPlayDeliveryPlanner
        let windows = [AirPlaySegmentWindow(index: 0, start: 0, end: 2), AirPlaySegmentWindow(index: 1, start: 2, end: 4)]
        let exact = [
            AirPlayKeyframeIndexEntry(time: 0, byteOffset: 0, videoBytes: 500_000),
            AirPlayKeyframeIndexEntry(time: 1, byteOffset: 600_000, videoBytes: 500_000),  // 1 MB in 2 s = 4 Mbps
            AirPlayKeyframeIndexEntry(time: 2, byteOffset: 1_200_000, videoBytes: 1_500_000), // 6 Mbps
        ]
        // Interleaved audio and an under-measured file mean don't move exact rates.
        XCTAssertEqual(
            P.measuredStreamCopyBitrates(windows: windows, index: exact, fileSize: 10_000_000, duration: 4,
                                         otherStreamsBitRate: 640_000),
            AirPlayStreamBitrates(average: 5_000_000, peak: 6_000_000))

        // Matroska: 1.2 MB spans (4.8 Mbps) with 640 kbps of audio beside the video.
        let spans = [
            AirPlayKeyframeIndexEntry(time: 0, byteOffset: 0),
            AirPlayKeyframeIndexEntry(time: 2, byteOffset: 1_200_000),
            AirPlayKeyframeIndexEntry(time: 4, byteOffset: 2_400_000),
        ]
        XCTAssertEqual(
            P.measuredStreamCopyBitrates(windows: windows, index: spans, fileSize: 2_400_000, duration: 4,
                                         otherStreamsBitRate: 640_000),
            AirPlayStreamBitrates(average: 4_160_000, peak: 4_160_000))
    }

    func testGzipPlaylists() throws {
        XCTAssertEqual(AirPlayGzip.crc32(Data("123456789".utf8)), 0xCBF4_3926)
        let playlist = Data(AirPlayPlaylistBuilder.mediaPlaylist(id: "v0", durations: Array(repeating: 6, count: 500)).utf8)
        let compressed = try XCTUnwrap(AirPlayGzip.compress(playlist))
        XCTAssertEqual(Array(compressed.prefix(3)), [0x1F, 0x8B, 0x08])
        XCTAssertLessThan(compressed.count, playlist.count / 4)
        let deflated = compressed.subdata(in: 10..<(compressed.count - 8))
        XCTAssertEqual(try (deflated as NSData).decompressed(using: .zlib) as Data, playlist)
        let trailer = [UInt8](compressed.suffix(8))
        let crc = trailer[0..<4].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
        XCTAssertEqual(crc, AirPlayGzip.crc32(playlist))

        XCTAssertTrue(AirPlayGzip.isAccepted(byAcceptEncoding: "gzip, deflate, br"))
        XCTAssertTrue(AirPlayGzip.isAccepted(byAcceptEncoding: "br;q=1.0, GZIP;q=0.5"))
        XCTAssertTrue(AirPlayGzip.isAccepted(byAcceptEncoding: "*"))
        XCTAssertFalse(AirPlayGzip.isAccepted(byAcceptEncoding: "gzip;q=0"))
        XCTAssertFalse(AirPlayGzip.isAccepted(byAcceptEncoding: "identity"))
        XCTAssertFalse(AirPlayGzip.isAccepted(byAcceptEncoding: nil))
    }

    @MainActor
    func testReceiverStatusUnwrapsUnderlyingError() {
        let failure = NSError(domain: AVFoundationErrorDomain, code: -11870, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12927),
        ])
        XCTAssertEqual(AirPlayReceiverError.receiverStatus(of: failure), -12927)
        XCTAssertNil(AirPlayReceiverError.receiverStatus(of: nil))
    }

    /// The first re-encoded variant's first segment is built without the session waiting for it,
    /// so a receiver that can't take the copy finds it ready; warm-up off encodes nothing until asked.
    func testFallbackWarmUpBuildsFirstEncodedSegment() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0, codec: .hevc)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        for warms in [true, false] {
            let config = AirPlayStreamConfiguration(
                sourceURL: fixture, duration: 6.0, segmentDuration: 2.0, warmsEncodedFallback: warms)
            let session = AirPlaySession(configuration: config)
            _ = try await session.start(initialTime: 0, loopbackOnly: true)
            let copies = await session.isStreamCopy
            XCTAssertTrue(copies)

            var fallback: AirPlayRenditionDiagnostics?
            let deadline = ContinuousClock.now + .seconds(15)
            repeat {
                let diagnostics = await session.diagnostics()
                fallback = diagnostics?.renditions.first { $0.id == "v1" }
                if !warms || (fallback?.segments.cachedSegments ?? 0) > 0 { break }
                try await Task.sleep(for: .milliseconds(100))
            } while ContinuousClock.now < deadline
            if warms {
                XCTAssertEqual(fallback?.segments.cachedSegments, 1, "warm-up should cache v1's first segment")
                XCTAssertEqual(fallback?.requests, 0)
            } else {
                XCTAssertNil(fallback, "v1 should not start without a request")
            }
            await session.stop()
        }
    }

    /// The multivariant playlist follows the authoring spec: each variant paired with each audio
    /// group, explicit VIDEO-RANGE/CLOSED-CAPTIONS/HDCP-LEVEL, supplemental Dolby Vision, I-frame variants.
    func testMultivariantPlaylist() throws {
        let copy = AirPlayHLSVideoVariant(
            id: "v0", width: 3840, height: 2160, frameRate: 23.976, bandwidth: 30_000_000, averageBandwidth: 20_000_000,
            codec: "hvc1.2.4.L150.B0", supplementalCodecs: "dvh1.08.06/db1p", videoRange: "PQ", isStreamCopy: true)
        let h264 = AirPlayHLSVideoVariant(
            id: "v1", width: 1920, height: 1080, frameRate: 23.976, bandwidth: 12_000_000, averageBandwidth: 10_000_000,
            codec: "avc1.640028", supplementalCodecs: nil, videoRange: "SDR", isStreamCopy: false)
        let ec3 = AirPlayHLSAudioRendition(
            id: "a0", groupID: "ec3-atmos", codec: "ec-3", channels: 6, channelsAttribute: "16/JOC", bitrate: 768_000,
            isCopy: true, language: "en", name: "English")
        let aac = AirPlayHLSAudioRendition(
            id: "a1", groupID: "aac-stereo", codec: "mp4a.40.2", channels: 2, channelsAttribute: "2", bitrate: 256_000,
            isCopy: false, language: nil, name: "English")
        let info = AirPlayHLSStreamInfo(
            videoVariants: [copy, h264], audioRenditions: [ec3, aac])
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:8000/s/"))
        let text = AirPlayPlaylistBuilder.multivariantPlaylist(
            info: info, iFrameVariants: [.init(id: "i0", video: copy, bandwidth: 2_000_000, averageBandwidth: 1_000_000)],
            baseURL: base)
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=AUDIO") }.count, 2)
        let variants = lines.filter { $0.hasPrefix("#EXT-X-STREAM-INF:") }
        XCTAssertEqual(variants.count, 4)
        XCTAssertTrue(variants[0].contains("BANDWIDTH=30768000,"), variants[0])
        XCTAssertTrue(variants[0].contains("CODECS=\"hvc1.2.4.L150.B0,ec-3\""), variants[0])
        XCTAssertTrue(variants[0].contains("SUPPLEMENTAL-CODECS=\"dvh1.08.06/db1p\""), variants[0])
        XCTAssertTrue(variants[0].contains("AUDIO=\"ec3-atmos\""), variants[0])
        XCTAssertTrue(variants[3].contains("VIDEO-RANGE=SDR"), variants[3])
        XCTAssertTrue(variants.allSatisfy { $0.contains("CLOSED-CAPTIONS=NONE") && $0.contains("HDCP-LEVEL=NONE") })
        XCTAssertTrue(text.contains("CHANNELS=\"16/JOC\""))
        // LANGUAGE names the source's language and is omitted when none: Apple's validator rejects `und`.
        XCTAssertTrue(text.contains("LANGUAGE=\"en\""))
        XCTAssertFalse(text.contains("LANGUAGE=\"und\""))
        XCTAssertTrue(text.contains("#EXT-X-I-FRAME-STREAM-INF:") && text.contains("URI=\"http://127.0.0.1:8000/s/i0.m3u8\""))

        let media = AirPlayPlaylistBuilder.mediaPlaylist(id: "v0", durations: [6, 6, 5.5])
        XCTAssertTrue(media.contains("#EXT-X-TARGETDURATION:6"))
        XCTAssertTrue(media.contains("#EXT-X-MAP:URI=\"v0/init.mp4\""))
        XCTAssertTrue(media.contains("v0/seg_2.m4s"))
        XCTAssertFalse(media.contains("#EXT-X-I-FRAMES-ONLY"))
    }

    /// The AAC rendition encodes the source's audio alone, on the stream's media timeline.
    func testAudioSegmentGeneratorEncodesAAC() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let decoder = try MediaDecoder(url: fixture)
        let audioIndex = try XCTUnwrap(decoder.videoInfo.audioTracks.first?.streamIndex)
        decoder.close()
        let generator = try await AirPlayAudioSegmentGenerator(
            sourceURL: fixture, audioStreamIndex: audioIndex, channels: 2, rangeOrigin: 0, hardware: HardwareCodecs())
        defer { generator.stop() }
        let initData = try XCTUnwrap(generator.initSegment)
        XCTAssertEqual(AirPlayCodecString.parse(initSegment: initData)?.codec, "mp4a.40.2")
        let windows = AirPlayDeliveryPlanner.fixedSegments(lower: 0, upper: 6, duration: 2)
        var data = initData
        for window in [windows[0], windows[2]] { data += try await generator.segment(for: window) }
        let times = try Self.demuxedTimes(data)
        XCTAssertTrue(times.video.isEmpty)
        let audio = times.audio
        XCTAssertGreaterThan(audio.count, 150)
        XCTAssertLessThanOrEqual(audio.first ?? 1, 0.05, "first audio at \(audio.first ?? -1)")
        let seeked = try XCTUnwrap(audio.first { $0 > 3 })
        XCTAssertLessThanOrEqual(abs(seeked - 4), 0.05, "seeked audio at \(seeked)")
        XCTAssertGreaterThan(audio.last ?? 0, 5.8)
    }

    /// A large buffer comes out whole from one encode call: AudioConverter returns a few packets
    /// per call, and leftovers used to arrive a segment later.
    func testAACEncoderDrainsLargeBuffers() throws {
        let encoder = try AudioToolboxAACEncoder(channelCount: 2)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        let samples = try encoder.encode(buffer, pts: 0)
        // 46.9 frames of 1024; the encoder holds back at most its priming and one partial frame.
        XCTAssertGreaterThanOrEqual(samples.count, 44, "\(samples.count) packets from one second")
    }

    /// HE-AAC signalled by a backward-compatible SBR extension has an AAC-LC core object
    /// type; CODECS must still name it HE-AAC (Apple's validator, 535060).
    func testCodecStringNamesExplicitlySignalledHEAAC() throws {
        func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
            [0, 0, 0, UInt8(8 + body.count)] + Array(type.utf8) + body
        }
        func esds(_ config: [UInt8]) -> [UInt8] {
            let specific = [0x05, UInt8(config.count)] + config
            let decoderConfig = [0x04, UInt8(13 + specific.count), 0x40, 0x15] + Array(repeating: 0, count: 11) + specific
            let descriptor = [0x03, UInt8(3 + decoderConfig.count), 0, 1, 0] + decoderConfig
            return box("esds", [0, 0, 0, 0] + descriptor)
        }
        func codec(_ config: [UInt8]) -> String? {
            let entry = box("mp4a", Array(repeating: 0, count: 28) + esds(config))
            let sampleDescription = box("stsd", [0, 0, 0, 0, 0, 0, 0, 1] + entry)
            let initSegment = ["stbl", "minf", "mdia", "trak", "moov"].reduce(sampleDescription) { box($1, $0) }
            return AirPlayCodecString.parse(initSegment: Data(initSegment))?.codec
        }
        // AAC-LC at 24 kHz, stereo, then sync extension 0x2B7 declaring SBR at 48 kHz.
        XCTAssertEqual(codec([0x13, 0x10, 0x56, 0xE5, 0x98]), "mp4a.40.5")
        XCTAssertEqual(codec([0x11, 0x90]), "mp4a.40.2")
    }

    func testCodecStringReadsFourByteDolbyVisionRecord() throws {
        func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
            [0, 0, 0, UInt8(8 + body.count)] + Array(type.utf8) + body
        }
        // The last bit of the profile byte is the high bit of the six-bit level.
        let record = box("dvvC", [1, 0, 0x11, 0x0D])
        let entry = box("dvh1", Array(repeating: 0, count: 78) + record)
        let sampleDescription = box("stsd", [0, 0, 0, 0, 0, 0, 0, 1] + entry)
        let initSegment = ["stbl", "minf", "mdia", "trak", "moov"].reduce(sampleDescription) { body, type in
            box(type, body)
        }

        let parsed = try XCTUnwrap(AirPlayCodecString.parse(initSegment: Data(initSegment)))
        XCTAssertEqual(parsed.codec, "dvh1.08.33")
        XCTAssertEqual(parsed.dolbyVision?.profile, 8)
        XCTAssertEqual(parsed.dolbyVision?.level, 33)
    }

    func testCodecStringFromInitSegment() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 2.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let decoder = try MediaDecoder(url: fixture)
        let videoIndex = decoder.selectedVideoStreamIndex
        decoder.close()
        let generator = try AirPlayCopySegmentGenerator(
            content: .video(streamIndex: videoIndex), sourceURL: fixture, rangeOrigin: 0, tagsDolbyVisionAsHEVC: false,
            first: AirPlaySegmentWindow(index: 0, start: 0, end: 2))
        defer { generator.stop() }
        let parsed = try XCTUnwrap(generator.initSegment.flatMap(AirPlayCodecString.parse(initSegment:)))
        XCTAssertTrue(parsed.codec.hasPrefix("avc1.64"), parsed.codec)
        XCTAssertNil(parsed.dolbyVision)
    }

    func testAirPlaySessionRenderEncodeEndToEnd() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let config = AirPlayStreamConfiguration(
            sourceURL: fixture,
            duration: 6.0,
            segmentDuration: 2.0,
            forceReencode: true
        )
        let session = AirPlaySession(configuration: config)
        let masterURL = try await session.start(initialTime: 0, loopbackOnly: true)
        let isStreamCopy = await session.isStreamCopy
        XCTAssertFalse(isStreamCopy)

        do {
            let master = String(decoding: try await URLSession.shared.data(from: masterURL).0, as: UTF8.self)
            XCTAssertTrue(master.contains("CODECS=\"hvc1.") && master.contains("CODECS=\"avc1."), master)
            XCTAssertEqual(master.components(separatedBy: "#EXT-X-I-FRAME-STREAM-INF").count - 1, 2, master)

            let base = masterURL.deletingLastPathComponent()
            let (_, resp0) = try await URLSession.shared.data(from: base.appendingPathComponent("v0/seg_0.m4s"))
            XCTAssertEqual((resp0 as? HTTPURLResponse)?.statusCode, 200)

            let (seg2Data, resp2) = try await URLSession.shared.data(from: base.appendingPathComponent("v0/seg_2.m4s"))
            XCTAssertEqual((resp2 as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertTrue(Self.containsBox(seg2Data, fourCC: "moof"))

            let stills = try await Self.presentationTimes(base: base, rendition: "i0", segments: [0, 1])
            XCTAssertEqual(stills.count, 2)
            XCTAssertLessThanOrEqual(abs((stills.last ?? 0) - 2), 0.05, "\(stills)")

            let (_, h264Response) = try await URLSession.shared.data(from: base.appendingPathComponent("v1/seg_1.m4s"))
            XCTAssertEqual((h264Response as? HTTPURLResponse)?.statusCode, 200)

            try await assertSegmentContinuity(masterURL: masterURL, expectedDuration: 6.0)
            try await verifyHLSPlayback(masterURL: masterURL, targetSeconds: 2.5)

            await session.stop()
        } catch {
            await session.stop()
            throw error
        }
    }

    @MainActor
    func testAirPlayControlsFromVidCoreUI() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let viewModel = PlayerViewModel(url: fixture)
        defer { viewModel.cleanup() }
        await viewModel.loadVideo()
        XCTAssertNotEqual(viewModel.playbackState, .idle)
        XCTAssertNotEqual(viewModel.playbackState, .loading)

        viewModel.pause(manually: true)
        try await viewModel.airPlay.startLocalSession(showWindow: false, loopbackOnly: true)
        XCTAssertTrue(viewModel.airPlay.isActive)
        XCTAssertFalse(viewModel.player.isPlaying)

        viewModel.play(manually: true)
        try await waitUntil { viewModel.isPlaying && viewModel.airPlay.avPlayer.timeControlStatus != .paused }
        try await waitUntil { viewModel.currentTime > 0.3 }

        viewModel.pause(manually: true)
        try await waitUntil { !viewModel.isPlaying && viewModel.airPlay.avPlayer.timeControlStatus == .paused }

        viewModel.togglePlayPause()
        try await waitUntil { viewModel.isPlaying && viewModel.airPlay.avPlayer.timeControlStatus != .paused }

        viewModel.volume = 0.5
        XCTAssertEqual(viewModel.airPlay.avPlayer.volume, 0.5, accuracy: 0.01)
        viewModel.playbackRate = 1.5
        XCTAssertEqual(viewModel.airPlay.avPlayer.rate, 1.5, accuracy: 0.05)

        viewModel.pause(manually: true)
        try await waitUntil { !viewModel.isPlaying }
        await viewModel.seek(by: 2.0)
        let afterSeek = viewModel.airPlay.avPlayer.currentTime().seconds
        XCTAssertGreaterThan(afterSeek, 1.5)
        XCTAssertEqual(viewModel.currentTime, afterSeek, accuracy: 0.25)

        viewModel.beginScrub()
        viewModel.scrub(to: 4.0)
        viewModel.endScrub()
        try await waitUntil { !viewModel.isScrubbing && abs(viewModel.airPlay.avPlayer.currentTime().seconds - 4.0) < 0.35 }
        XCTAssertEqual(viewModel.currentTime, 4.0, accuracy: 0.35)

        await viewModel.airPlay.disconnectAsync()
        XCTAssertFalse(viewModel.airPlay.isActive)
        XCTAssertEqual(viewModel.player.currentTime, 4.0, accuracy: 0.5)
    }

    @MainActor
    func testAirPlayControlsFromAVPlayer() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let viewModel = PlayerViewModel(url: fixture)
        defer { viewModel.cleanup() }
        await viewModel.loadVideo()
        viewModel.pause(manually: true)

        try await viewModel.airPlay.startLocalSession(showWindow: false, loopbackOnly: true)
        XCTAssertTrue(viewModel.airPlay.isActive)

        let avPlayer = viewModel.airPlay.avPlayer

        avPlayer.play()
        try await waitUntil { viewModel.isPlaying }
        try await waitUntil { viewModel.currentTime > 0.25 }

        avPlayer.pause()
        try await waitUntil { !viewModel.isPlaying }

        // Forward seek triggered directly on AVPlayer while paused.
        await avPlayer.seek(to: CMTime(seconds: 3.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await waitUntil { abs(viewModel.currentTime - 3.5) < 0.25 }

        await avPlayer.seek(to: CMTime(seconds: 1.0, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await waitUntil { abs(viewModel.currentTime - 1.0) < 0.25 }
        avPlayer.play()
        try await waitUntil { viewModel.isPlaying && viewModel.currentTime > 1.3 }

        await viewModel.airPlay.disconnectAsync()
        XCTAssertFalse(viewModel.airPlay.isActive)
    }

    func testAirPlayRenderEncodeContinuousPastLookahead() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 10.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let config = AirPlayStreamConfiguration(
            sourceURL: fixture,
            duration: 10.0,
            segmentDuration: 2.0,
            forceReencode: true
        )
        let session = AirPlaySession(configuration: config)
        let masterURL = try await session.start(initialTime: 0, loopbackOnly: true)

        do {
            try await assertSegmentContinuity(masterURL: masterURL, expectedDuration: 10.0)
            let seeks = await session.seekCount
            XCTAssertLessThanOrEqual(seeks, 1, "Sequential playback past lookahead should not re-seek (seekCount=\(seeks))")
            let diagnostics = await session.diagnostics()
            let diag = try XCTUnwrap(diagnostics)
            XCTAssertFalse(diag.stream.isStreamCopy)
            let segments = try XCTUnwrap(diag.segments)
            XCTAssertEqual(segments.totalSegments, 5)
            XCTAssertGreaterThan(segments.cachedSegments, 0)
            XCTAssertGreaterThan(segments.lastSegmentGenMs, 0)
            await session.stop()
        } catch {
            await session.stop()
            throw error
        }
    }

    @MainActor
    func testAirPlayRapidSeeksDoNotStall() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 10.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let config = AirPlayStreamConfiguration(
            sourceURL: fixture,
            duration: 10.0,
            segmentDuration: 2.0,
            forceReencode: true
        )
        let session = AirPlaySession(configuration: config)
        let masterURL = try await session.start(initialTime: 0, loopbackOnly: true)
        defer { Task { await session.stop() } }

        let item = AVPlayerItem(url: masterURL)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause() }

        try await waitUntil { item.status == .readyToPlay }

        // Issue rapid back-to-back seeks without waiting for playback to settle.
        async let s1: Bool = player.seek(to: CMTime(seconds: 7.0, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await Task.sleep(for: .milliseconds(25))
        async let s2: Bool = player.seek(to: CMTime(seconds: 2.0, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await Task.sleep(for: .milliseconds(25))
        async let s3: Bool = player.seek(to: CMTime(seconds: 8.0, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await Task.sleep(for: .milliseconds(25))
        let settled = await player.seek(to: CMTime(seconds: 4.0, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        _ = await (s1, s2, s3)
        XCTAssertTrue(settled)

        player.play()
        try await waitUntil(timeoutSeconds: 10.0) {
            item.status == .readyToPlay && player.currentTime().seconds > 4.6
        }
        XCTAssertNotEqual(item.status, .failed)
    }

    @MainActor
    func testAirPlayLiveReloadOnAdjustmentChange() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let viewModel = PlayerViewModel(url: fixture)
        defer { viewModel.cleanup() }
        await viewModel.loadVideo()
        viewModel.pause(manually: true)

        try await viewModel.airPlay.startLocalSession(showWindow: false, loopbackOnly: true)
        XCTAssertTrue(viewModel.airPlay.isActive)
        let initiallyStreamCopy = await viewModel.airPlay.isStreamCopy
        XCTAssertTrue(initiallyStreamCopy)

        await viewModel.seek(by: 2.0)
        viewModel.play(manually: true)
        try await waitUntil { viewModel.currentTime > 2.1 }

        // Adjusting brightness while AirPlaying should live-reload into Render + Encode at ~currentTime.
        viewModel.player.pictureAdjustments.brightness = 0.25

        var switchedToEncode = false
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await !viewModel.airPlay.isStreamCopy {
                switchedToEncode = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(switchedToEncode, "Expected AirPlay session to live-reload from Stream Copy into Render + Encode")
        XCTAssertTrue(viewModel.airPlay.isActive)
        try await waitUntil { viewModel.airPlay.avPlayer.currentTime().seconds >= 2.0 && viewModel.isPlaying }
        await viewModel.airPlay.disconnectAsync()
        XCTAssertFalse(viewModel.airPlay.isActive)
    }

    func testAirPlayDolbyVisionStreamCopyEligibilityAndHLSTags() {
        func makeSource(
            codec: String = "hevc",
            colorTransfer: Int = 16,
            doviProfile: Int? = nil,
            doviCompatibilityID: Int? = nil
        ) -> ExportSource {
            ExportSource(
                width: 3840,
                height: 2160,
                frameRate: 24.0,
                duration: 120.0,
                colorPrimaries: 9,
                colorTransfer: colorTransfer,
                colorSpace: 9,
                bitDepth: 10,
                doviProfile: doviProfile,
                doviCompatibilityID: doviCompatibilityID,
                videoStreamIndex: 0,
                videoCodecName: codec
            )
        }

        let p5 = makeSource(colorTransfer: 2, doviProfile: 5, doviCompatibilityID: 0)
        let p81 = makeSource(colorTransfer: 16, doviProfile: 8, doviCompatibilityID: 1)
        let p84 = makeSource(colorTransfer: 18, doviProfile: 8, doviCompatibilityID: 4)
        let p7 = makeSource(colorTransfer: 16, doviProfile: 7, doviCompatibilityID: 6)
        let p82 = makeSource(colorTransfer: 1, doviProfile: 8, doviCompatibilityID: 2)
        let av1P5 = makeSource(codec: "av1", colorTransfer: 2, doviProfile: 5, doviCompatibilityID: 0)
        let plainHEVC = makeSource(colorTransfer: 1)
        let plainH264 = makeSource(codec: "h264", colorTransfer: 1)

        XCTAssertTrue(AirPlayDeliveryPlanner.isAirPlayNativeVideo(source: p5))
        XCTAssertTrue(AirPlayDeliveryPlanner.isAirPlayNativeVideo(source: p81))
        XCTAssertTrue(AirPlayDeliveryPlanner.isAirPlayNativeVideo(source: p84))
        XCTAssertFalse(AirPlayDeliveryPlanner.isAirPlayNativeVideo(source: p7))
        XCTAssertFalse(AirPlayDeliveryPlanner.isAirPlayNativeVideo(source: p82))
        XCTAssertFalse(AirPlayDeliveryPlanner.isAirPlayNativeVideo(source: av1P5))

        XCTAssertNil(AirPlayDeliveryPlanner.supplementalDolbyVisionBrand(for: p5))
        XCTAssertEqual(AirPlayDeliveryPlanner.supplementalDolbyVisionBrand(for: p81), "db1p")
        XCTAssertEqual(AirPlayDeliveryPlanner.supplementalDolbyVisionBrand(for: p84), "db4h")
        XCTAssertNil(AirPlayDeliveryPlanner.supplementalDolbyVisionBrand(for: plainH264))

        XCTAssertEqual(AirPlayDeliveryPlanner.hlsVideoRange(for: p5), "PQ")
        XCTAssertEqual(AirPlayDeliveryPlanner.hlsVideoRange(for: p81), "PQ")
        XCTAssertEqual(AirPlayDeliveryPlanner.hlsVideoRange(for: p84), "HLG")
        XCTAssertEqual(AirPlayDeliveryPlanner.hlsVideoRange(for: p82), "SDR")
        XCTAssertEqual(AirPlayDeliveryPlanner.hlsVideoRange(for: plainHEVC), "SDR")
    }

    /// A seek jumps the source time; the encoder must not see that jump, or its rate control
    /// spends the skipped time's budget on the next segment, far beyond `BANDWIDTH`.
    func testReencodedSegmentAfterSeekStaysWithinBandwidth() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 90.0, noise: true)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let session = AirPlaySession(configuration: AirPlayStreamConfiguration(
            sourceURL: fixture, duration: 90.0, segmentDuration: 2.0, forceReencode: true))
        let masterURL = try await session.start(initialTime: 0, loopbackOnly: true)
        do {
            let base = masterURL.deletingLastPathComponent()
            let master = String(decoding: try await URLSession.shared.data(from: masterURL).0, as: UTF8.self)
            let bandwidth = try XCTUnwrap(master.firstMatch(of: /BANDWIDTH=(\d+)/).flatMap { Double($0.1) })
            for index in [0, 1, 40, 41, 10] {
                let (data, _) = try await URLSession.shared.data(from: base.appendingPathComponent("v0/seg_\(index).m4s"))
                XCTAssertGreaterThan(data.count, 1000, "seg_\(index)")
                XCTAssertLessThanOrEqual(Double(data.count * 8) / 2.0, bandwidth, "seg_\(index)")
            }
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
    }

    func testAirPlaySeekAfterCancelledEncodeHasNoStaleFrames() async throws {
        let fixture = try await makeTestMP4(durationSeconds: 10.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }

        let config = AirPlayStreamConfiguration(
            sourceURL: fixture,
            duration: 10.0,
            segmentDuration: 2.0,
            forceReencode: true
        )
        let session = AirPlaySession(configuration: config)
        let masterURL = try await session.start(initialTime: 0, loopbackOnly: true)

        do {
            let base = masterURL.deletingLastPathComponent()
            let (initData, initResp) = try await URLSession.shared.data(from: base.appendingPathComponent("v0/init.mp4"))
            XCTAssertEqual((initResp as? HTTPURLResponse)?.statusCode, 200)

            let (seg0Data, resp0) = try await URLSession.shared.data(from: base.appendingPathComponent("v0/seg_0.m4s"))
            XCTAssertEqual((resp0 as? HTTPURLResponse)?.statusCode, 200)

            // Let lookahead start encoding seg_1/seg_2/seg_3, then seek past lookahead to seg_4.
            try await Task.sleep(for: .milliseconds(30))
            let (seg4Data, resp4) = try await URLSession.shared.data(from: base.appendingPathComponent("v0/seg_4.m4s"))
            XCTAssertEqual((resp4 as? HTTPURLResponse)?.statusCode, 200)

            var combined = Data()
            combined.append(initData)
            combined.append(seg0Data)
            combined.append(seg4Data)

            let tempMP4 = FileManager.default.temporaryDirectory
                .appendingPathComponent("VidCoreSeekStale-\(UUID().uuidString).mp4")
            try combined.write(to: tempMP4)
            defer { try? FileManager.default.removeItem(at: tempMP4) }

            let demuxer = try FFmpegDemuxer(url: tempMP4)
            defer { demuxer.close() }

            var videoPTS: [Double] = []
            while true {
                var status = FFmpegDemuxReadStatus.packet
                var code: Int32 = 0
                guard let packet = demuxer.readPacket(
                    status: &status,
                    code: &code,
                    videoOnly: true,
                    skipAudio: true,
                    audioEndFloor: -.infinity
                ) else {
                    if status == .endOfFile || status == .failed { break }
                    continue
                }
                if packet.isVideo {
                    videoPTS.append(packet.presentationTime)
                }
            }

            let seg4PTS = videoPTS.filter { $0 >= 2.2 }
            XCTAssertFalse(seg4PTS.isEmpty)
            for pts in seg4PTS {
                XCTAssertGreaterThanOrEqual(pts, 7.8, "Stale frame from earlier segment leaked into seg_4: pts=\(pts)")
                XCTAssertLessThanOrEqual(pts, 10.2, "Unexpected frame PTS in seg_4: pts=\(pts)")
            }

            await session.stop()
        } catch {
            await session.stop()
            throw error
        }
    }

    @MainActor
    private func waitUntil(timeoutSeconds: Double = 8.0, condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Timed out waiting for condition")
    }

    /// Fetches every segment of a rendition, checks tfdt advances, and returns packet presentation times.
    private func renditionTimes(base: URL, rendition: String) async throws -> [Double] {
        let (mediaData, _) = try await URLSession.shared.data(from: base.appendingPathComponent("\(rendition).m3u8"))
        let segmentNames = String(decoding: mediaData, as: UTF8.self)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("\(rendition)/seg_") && $0.hasSuffix(".m4s") }
        XCTAssertGreaterThanOrEqual(segmentNames.count, 2, "Expected multiple \(rendition) segments")

        var combined = try await URLSession.shared.data(from: base.appendingPathComponent("\(rendition)/init.mp4")).0
        var previousTFDT: UInt64?
        for name in segmentNames {
            let (segData, resp) = try await URLSession.shared.data(from: base.appendingPathComponent(name))
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            let tfdts = Self.extractTFDTValues(from: segData)
            XCTAssertEqual(tfdts.count, 1, "One track per rendition in \(name)")
            if let previous = previousTFDT, let tfdt = tfdts.first {
                XCTAssertGreaterThan(tfdt, previous, "tfdt did not advance in \(name)")
            }
            previousTFDT = tfdts.first
            combined.append(segData)
        }
        return try Self.demuxedTimes(combined).all
    }

    private func assertSegmentContinuity(masterURL: URL, expectedDuration: Double) async throws {
        let base = masterURL.deletingLastPathComponent()
        let videoPTS = try await renditionTimes(base: base, rendition: "v0")
        let audioPTS = try await renditionTimes(base: base, rendition: "a0")

        XCTAssertGreaterThan(videoPTS.count, 100)
        XCTAssertGreaterThan(audioPTS.count, 100)
        guard videoPTS.count > 1, audioPTS.count > 1 else { return }

        let sortedVideo = videoPTS.sorted()
        for i in 1..<sortedVideo.count {
            let gap = sortedVideo[i] - sortedVideo[i - 1]
            XCTAssertLessThanOrEqual(gap, 0.1, "Video gap \(gap)s at index \(i) (\(sortedVideo[i - 1]) -> \(sortedVideo[i]))")
        }
        let videoSpan = (sortedVideo.last ?? 0) - (sortedVideo.first ?? 0)
        XCTAssertGreaterThanOrEqual(videoSpan, expectedDuration * 0.85, "Video span too short: \(videoSpan)s")

        for i in 1..<audioPTS.count {
            let delta = audioPTS[i] - audioPTS[i - 1]
            XCTAssertGreaterThan(delta, 0, "Audio PTS jumped backwards at \(i): \(audioPTS[i - 1]) -> \(audioPTS[i])")
            let maxGap = i == 1 ? 0.15 : 0.06
            XCTAssertLessThanOrEqual(delta, maxGap, "Audio gap \(delta)s at \(i) (\(audioPTS[i - 1]) -> \(audioPTS[i]))")
        }
        let audioSpan = (audioPTS.last ?? 0) - (audioPTS.first ?? 0)
        XCTAssertGreaterThanOrEqual(audioSpan, expectedDuration * 0.85, "Audio span too short: \(audioSpan)s")

        XCTAssertLessThanOrEqual(abs((sortedVideo.first ?? 0) - (audioPTS.first ?? 0)), 0.15, "A/V start skew")
        XCTAssertLessThanOrEqual(abs((sortedVideo.last ?? 0) - (audioPTS.last ?? 0)), 0.25, "A/V end skew")
    }

    @MainActor
    private func verifyHLSPlayback(masterURL: URL, targetSeconds: Double) async throws {
        let item = AVPlayerItem(url: masterURL)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        defer { player.pause() }

        var lastTime = -1.0
        var gotFrame = false
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if item.status == .failed {
                XCTFail("AVPlayerItem failed: \(item.error?.localizedDescription ?? "unknown")")
                return
            }
            if item.status == .readyToPlay {
                let current = item.currentTime()
                let seconds = current.seconds
                if seconds.isFinite {
                    XCTAssertGreaterThanOrEqual(seconds, lastTime - 0.05, "AVPlayer time jumped backwards: \(lastTime) -> \(seconds)")
                    lastTime = max(lastTime, seconds)
                }
                if output.hasNewPixelBuffer(forItemTime: current),
                   let pb = output.copyPixelBuffer(forItemTime: current, itemTimeForDisplay: nil) {
                    XCTAssertGreaterThan(CVPixelBufferGetWidth(pb), 0)
                    XCTAssertGreaterThan(CVPixelBufferGetHeight(pb), 0)
                    gotFrame = true
                }
                if gotFrame && lastTime >= targetSeconds {
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out waiting for smooth playback past \(targetSeconds)s (lastTime=\(lastTime), gotFrame=\(gotFrame), status=\(item.status.rawValue), error=\(item.error?.localizedDescription ?? "none"))")
    }

    // MARK: - MP4 Box Helpers

    private static func containsBox(_ data: Data, fourCC: String) -> Bool {
        data.range(of: Data(fourCC.utf8)) != nil
    }

    private static func extractTFDTValues(from data: Data) -> [UInt64] {
        let marker = Data("tfdt".utf8)
        var values: [UInt64] = []
        var searchStart = data.startIndex
        while let range = data.range(of: marker, in: searchStart..<data.endIndex) {
            let bodyStart = range.upperBound
            guard bodyStart + 8 <= data.endIndex else { break }
            let version = data[bodyStart]
            if version == 1, bodyStart + 12 <= data.endIndex {
                var raw: UInt64 = 0
                for b in data[(bodyStart + 4)..<(bodyStart + 12)] {
                    raw = (raw << 8) | UInt64(b)
                }
                values.append(raw)
            } else {
                var raw: UInt32 = 0
                for b in data[(bodyStart + 4)..<(bodyStart + 8)] {
                    raw = (raw << 8) | UInt32(b)
                }
                values.append(UInt64(raw))
            }
            searchStart = range.upperBound
        }
        return values
    }

    // MARK: - Rendition lifecycle

    /// A client asking for the segment being primed waits instead of entering the generator alongside warm-up.
    func testPrimeAndClientRequestDoNotOverlapInGenerator() async throws {
        let probe = OverlapProbe()
        let windows = (0..<4).map { AirPlaySegmentWindow(index: $0, start: Double($0) * 2, end: Double($0 + 1) * 2) }
        let rendition = AirPlayHLSRendition(id: "v1", kind: .video, windows: windows) { _ in
            SlowFakeGenerator(probe: probe)
        }
        async let primed: Void = rendition.prime(index: 0)
        try await Task.sleep(for: .milliseconds(10))
        async let first = rendition.segment(index: 0)
        async let second = rendition.segment(index: 1)
        try await primed
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, Data([0]))
        XCTAssertEqual(b, Data([1]))
        XCTAssertEqual(probe.maxConcurrent, 1, "two segments were built in the generator at once")
        await rendition.stop()
    }

    /// A reload that fails after taking over the running video leaves that video serving the stream it replaced.
    func testFailedReloadLeavesSharedVideoServing() async throws {
        struct Injected: Error {}
        let fixture = try await makeTestMP4(durationSeconds: 6.0)
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let configuration = AirPlayStreamConfiguration(sourceURL: fixture, duration: 6, segmentDuration: 2)
        let base = URL(string: "http://127.0.0.1/")!
        let first = try await AirPlayHLSStream.make(configuration: configuration, initialTime: 0)
        do {
            do {
                _ = try await AirPlayHLSStream.make(
                    configuration: configuration, initialTime: 0, reusing: first, primeFault: { throw Injected() })
                XCTFail("the replacement should have failed")
            } catch is Injected {}
            for resource in ["v0/seg_1.m4s", "v0/seg_2.m4s"] {
                let body = try await first.body(for: resource, userAgent: nil, baseURL: base)
                XCTAssertNotNil(body, "\(resource) after a failed reload")
                XCTAssertGreaterThan(body?.data.count ?? 0, 0, resource)
            }
            let active = await first.diagnostics().renditions.first { $0.id == "v0" }?.isActive
            XCTAssertEqual(active, true, "the failed reload stopped the shared video")
        } catch {
            await first.stop()
            throw error
        }
        await first.stop()
    }

    /// A rendition shared by two streams keeps serving after one claim is given up.
    func testSharedRenditionSurvivesOneRelease() async throws {
        let windows = [AirPlaySegmentWindow(index: 0, start: 0, end: 2)]
        let rendition = AirPlayHLSRendition(id: "v0", kind: .video, windows: windows) { _ in
            SlowFakeGenerator(probe: OverlapProbe())
        }
        let retained = await rendition.retain()
        XCTAssertTrue(retained)
        await rendition.release()
        let data = try await rendition.segment(index: 0)
        XCTAssertEqual(data, Data([0]))
        await rendition.release()
        let reclaimed = await rendition.retain()
        XCTAssertFalse(reclaimed, "the last release should stop the rendition")
    }

}


/// Records how many segments a fake generator builds at once; counters are guarded by `lock`,
/// shared between the test and the generator's actor.
private final class OverlapProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var peak = 0
    var maxConcurrent: Int { lock.withLock { peak } }
    func enter() { lock.withLock { current += 1; peak = max(peak, current) } }
    func leave() { lock.withLock { current -= 1 } }
}

private final class SlowFakeGenerator: AirPlaySegmentGenerator {
    let probe: OverlapProbe
    init(probe: OverlapProbe) { self.probe = probe }
    var initSegment: Data? { nil }
    var generatesOnDemand: Bool { false }
    var seekCount: Int { 0 }
    func segment(for window: AirPlaySegmentWindow) async throws -> Data {
        probe.enter()
        defer { probe.leave() }
        try await Task.sleep(for: .milliseconds(50))
        return Data([UInt8(window.index)])
    }
    func reset() {}
    func stop() {}
}
