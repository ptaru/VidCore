import Foundation
import MediaReaderCore
import XCTest
@testable import ISOBMFF

final class ISOBMFFDemuxSessionTests: XCTestCase {
    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext), "\(name).\(ext)")
    }

    private func frames(_ session: ISOBMFFDemuxSession) throws -> [ISOBMFFDemuxFrame] {
        var result: [ISOBMFFDemuxFrame] = []
        while let frame = try session.nextFrame() { result.append(frame) }
        return result
    }

    func testH264AACEditListShiftingPayloadsAndOrigin() throws {
        let url = try fixture("h264-aac", "mp4")
        let fileData = try Data(contentsOf: url)
        let session = try ISOBMFFDemuxSession(url: url)
        XCTAssertEqual(session.tracks.count, 2)
        XCTAssertEqual(session.startTimeSeconds, 0, accuracy: 1e-9)
        XCTAssertEqual(session.durationSeconds, 1, accuracy: 0.002)
        XCTAssertEqual(session.metadata["major_brand"], "isom")
        XCTAssertEqual(session.metadata["minor_version"], "512")
        XCTAssertEqual(session.metadata["compatible_brands"], "isomiso2avc1mp41")
        let video = try XCTUnwrap(session.tracks.first { $0.model.type == .video })
        let audio = try XCTUnwrap(session.tracks.first { $0.model.type == .audio })
        XCTAssertEqual(video.sampleCount, 25)
        XCTAssertEqual(audio.sampleCount, 48)

        let all = try frames(session)
        let videoFrames = all.filter { $0.trackIndex == video.trackIndex }
        let audioFrames = all.filter { $0.trackIndex == audio.trackIndex }
        XCTAssertEqual(videoFrames.count, 25)
        XCTAssertEqual(audioFrames.count, 48)

        let firstVideo = try XCTUnwrap(videoFrames.first)
        XCTAssertEqual(firstVideo.ptsTicks, 0)
        XCTAssertEqual(firstVideo.dtsTicks, -1024)
        XCTAssertEqual(firstVideo.durationTicks, 512)
        XCTAssertEqual(firstVideo.mediaTimescale, 12_800)
        XCTAssertTrue(firstVideo.isKeyframe)
        let firstAudio = try XCTUnwrap(audioFrames.first)
        XCTAssertEqual(firstAudio.ptsTicks, -1024)
        XCTAssertEqual(firstAudio.dtsTicks, -1024)
        XCTAssertEqual(firstAudio.durationTicks, 1024)
        XCTAssertEqual(firstAudio.mediaTimescale, 48_000)

        let payload = try session.videoPayload(of: firstVideo)
        let start = fileData.startIndex + Int(firstVideo.payloadOffset)
        XCTAssertEqual(payload, fileData[start..<(start + firstVideo.payloadSize)])
        var buffer = [UInt8](repeating: 0, count: firstAudio.payloadSize)
        try buffer.withUnsafeMutableBytes { try session.readPayload(of: firstAudio, into: $0) }
        let audioStart = fileData.startIndex + Int(firstAudio.payloadOffset)
        XCTAssertEqual(Data(buffer), fileData[audioStart..<(audioStart + firstAudio.payloadSize)])
        for frames in [videoFrames, audioFrames] {
            XCTAssertEqual(frames.map(\.payloadOffset), frames.map(\.payloadOffset).sorted())
        }
    }

    func testFragmentedFileAccumulatesAllTracksAndSeeksToKeyframes() throws {
        let url = try fixture("fragmented-multiple", "mp4")
        let session = try ISOBMFFDemuxSession(url: url)
        XCTAssertTrue(session.containsFragments)
        XCTAssertEqual(session.durationSeconds, 1.08, accuracy: 0.002)
        let video = try XCTUnwrap(session.tracks.first { $0.model.type == .video })
        let audio = try XCTUnwrap(session.tracks.first { $0.model.type == .audio })
        let all = try frames(session)
        let videoFrames = all.filter { $0.trackIndex == video.trackIndex }
        let audioFrames = all.filter { $0.trackIndex == audio.trackIndex }
        XCTAssertEqual(videoFrames.count, 25)
        XCTAssertEqual(audioFrames.count, 48)
        XCTAssertEqual(videoFrames.first?.ptsTicks, 1024)
        XCTAssertEqual(videoFrames.first?.dtsTicks, 0)
        XCTAssertEqual(audioFrames.first?.ptsTicks, 0)

        let landing = try session.seek(to: 0.5, trackIndex: video.trackIndex)
        XCTAssertEqual(landing, 0.48, accuracy: 0.001)
        let after = try XCTUnwrap(frames(session).first { $0.trackIndex == video.trackIndex })
        XCTAssertEqual(after.sampleIndex, 10)
        XCTAssertTrue(after.isKeyframe)
        XCTAssertEqual(after.presentationTime, 0.48, accuracy: 0.001)
        XCTAssertEqual(session.nextKeyframeTime(after: 0.5, trackIndex: video.trackIndex) ?? -1,
                       0.88, accuracy: 0.001)

        session.rewind()
        let rewound = try XCTUnwrap(frames(session).first { $0.trackIndex == video.trackIndex })
        XCTAssertEqual(rewound.sampleIndex, 0)
    }

    func testSeekableKeyframesAndSeek() throws {
        let url = try fixture("seekable", "mp4")
        let session = try ISOBMFFDemuxSession(url: url)
        let video = try XCTUnwrap(session.tracks.first { $0.model.type == .video })
        XCTAssertEqual(session.durationSeconds, 3, accuracy: 0.002)
        XCTAssertEqual(session.nextKeyframeTime(after: 0.25, trackIndex: video.trackIndex) ?? -1,
                       0.4, accuracy: 0.001)
        XCTAssertNil(session.nextKeyframeTime(after: 10, trackIndex: video.trackIndex))
        let landing = try session.seek(to: 1.1, trackIndex: video.trackIndex)
        XCTAssertEqual(landing, 1.0, accuracy: 0.001)
        let first = try XCTUnwrap(frames(session).first { $0.trackIndex == video.trackIndex })
        XCTAssertTrue(first.isKeyframe)
        XCTAssertEqual(first.presentationTime, 1.0, accuracy: 0.001)
    }

    func testOpusAndPCMGrouping() throws {
        let opusURL = try fixture("opus", "mp4")
        let opus = try ISOBMFFDemuxSession(url: opusURL)
        let opusTrack = try XCTUnwrap(opus.tracks.first)
        let opusFrames = try frames(opus)
        XCTAssertEqual(opusFrames.count, opusTrack.sampleCount)
        XCTAssertEqual(opusFrames.first?.ptsTicks, -312)
        XCTAssertEqual(opusFrames.first?.mediaTimescale, 48_000)

        let pcmURL = try fixture("pcm-ipcm", "mp4")
        let pcm = try ISOBMFFDemuxSession(url: pcmURL)
        let pcmTrack = try XCTUnwrap(pcm.tracks.first)
        XCTAssertEqual(pcmTrack.sampleCount, 9600)
        let pcmFrames = try frames(pcm)
        XCTAssertEqual(pcmFrames.count, 10)
        XCTAssertEqual(pcmFrames.map(\.sampleCount), [1024, 1024, 1024, 1024, 1024, 1024, 1024, 1024, 1024, 384])
        XCTAssertEqual(pcmFrames.map(\.durationTicks),
                       [1024, 1024, 1024, 1024, 1024, 1024, 1024, 1024, 1024, 384])
        XCTAssertEqual(pcmFrames.map(\.payloadSize),
                       [2048, 2048, 2048, 2048, 2048, 2048, 2048, 2048, 2048, 768])
        XCTAssertEqual(pcmFrames.map(\.ptsTicks),
                       [0, 1024, 2048, 3072, 4096, 5120, 6144, 7168, 8192, 9216])
        XCTAssertEqual(pcm.durationSeconds, 0.2, accuracy: 0.001)
    }

    func testProResMetadataAndReadSamplePayload() throws {
        let url = try fixture("prores", "mov")
        let session = try ISOBMFFDemuxSession(url: url)
        let track = try XCTUnwrap(session.tracks.first)
        XCTAssertEqual(track.model.codec, "V_PRORES")
        XCTAssertEqual(track.model.videoMetadata?.bitDepthLuma, 10)
        XCTAssertEqual(track.model.videoMetadata?.chromaFormat, 2)
        let first = try XCTUnwrap(try session.nextFrame())
        let payload = try session.readSamplePayload(trackIndex: track.trackIndex, sampleIndex: first.sampleIndex)
        XCTAssertEqual(payload.count, first.payloadSize)
        XCTAssertEqual(payload, try session.videoPayload(of: first))
        XCTAssertEqual(session.nextKeyframeTime(after: 0, trackIndex: track.trackIndex) ?? -1,
                       0.04, accuracy: 0.001)
        let landing = try session.seek(to: 0.5, trackIndex: track.trackIndex)
        XCTAssertEqual(landing, 0.48, accuracy: 0.001)
    }
}

extension ISOBMFFDemuxSessionTests {
    private func url(_ name: String, _ ext: String = "mp4") throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext), "\(name).\(ext)")
    }

    private func allFrames(_ session: ISOBMFFDemuxSession) throws -> [ISOBMFFDemuxFrame] {
        var result: [ISOBMFFDemuxFrame] = []
        while let frame = try session.nextFrame() { result.append(frame) }
        return result
    }

    /// Cut 1.5 s into a one-second GOP, so half a second of pictures is only there to be referred to.
    func testEditListTrimsBothEnds() throws {
        let session = try ISOBMFFDemuxSession(url: try url("trimmed"))
        let video = try XCTUnwrap(session.tracks.first { $0.model.type == .video })
        for _ in 0..<2 {
            let frames = try allFrames(session)
            let pictures = frames.filter { $0.trackIndex == video.trackIndex }
            let shown = pictures.filter { !$0.isDiscarded }.map(\.presentationTime)
            XCTAssertTrue(pictures.first?.isKeyframe == true)
            XCTAssertTrue(pictures.contains { $0.isDiscarded && $0.presentationTime < 0 })
            // The cut falls mid-frame, so the first picture wholly inside the edit is half a frame in.
            XCTAssertEqual(shown.min() ?? -1, 0.02, accuracy: 0.001)
            XCTAssertLessThan(shown.max() ?? 99, session.durationSeconds)
            let sound = frames.filter { $0.trackIndex != video.trackIndex }
            // Only the preroll's worth of audio survives ahead of the start.
            XCTAssertGreaterThan(sound.first?.presentationTime ?? -99, -0.15)
            let audible = try XCTUnwrap(sound.first { !$0.isDiscarded })
            XCTAssertEqual(
                Double(audible.ptsTicks + audible.leadingTrimTicks) / Double(audible.mediaTimescale),
                0, accuracy: 0.001)
            session.rewind()
        }
    }

    func testNonInterleavedFileIsReadInTimeOrder() throws {
        let session = try ISOBMFFDemuxSession(url: try url("non-interleaved"))
        var latest: [Int: Double] = [:]
        var count = 0
        while let frame = try session.nextFrame() {
            latest[frame.trackIndex] = frame.presentationTime
            count += 1
            if latest.count == 2, let low = latest.values.min(), let high = latest.values.max() {
                XCTAssertLessThan(high - low, 1.5)
            }
        }
        XCTAssertEqual(count, session.tracks.map(\.sampleCount).reduce(0, +))
    }

    func testChapterTrackSuppliesChaptersAndIsNotEmitted() throws {
        let session = try ISOBMFFDemuxSession(url: try url("chapter-track"))
        let text = try XCTUnwrap(session.tracks.first { $0.isChapterTrack })
        XCTAssertEqual(session.chapters.map(\.title), ["Opening", "Closing"])
        XCTAssertEqual(session.chapters.map(\.startSeconds), [0, 2])
        XCTAssertFalse(try allFrames(session).contains { $0.trackIndex == text.trackIndex })
    }

    /// Classic QuickTime writes 1 as the sample size of uncompressed audio.
    func testPCMWithUnitSampleSizeUsesTheEntrysFrameSize() throws {
        let original = try url("pcm", "mov")
        var bytes = try Data(contentsOf: original)
        let box = try XCTUnwrap(bytes.range(of: Data("stsz".utf8)))
        let sizeField = (box.upperBound + 4)..<(box.upperBound + 8)
        bytes.replaceSubrange(sizeField, with: [0, 0, 0, 1])
        let patched = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreUnitPCM-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: patched) }
        try bytes.write(to: patched)
        let expected = try allFrames(try ISOBMFFDemuxSession(url: original))
        let actual = try allFrames(try ISOBMFFDemuxSession(url: patched))
        XCTAssertEqual(actual.map(\.payloadSize), expected.map(\.payloadSize))
        XCTAssertEqual(actual.map(\.payloadOffset), expected.map(\.payloadOffset))
    }
}
