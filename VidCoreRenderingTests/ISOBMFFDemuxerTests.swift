import XCTest
@testable import VidCoreEngine

final class ISOBMFFDemuxerTests: XCTestCase {
    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext), "\(name).\(ext)")
    }

    func testMP4FixturesUseNativeISOBMFFDemuxer() throws {
        for (name, ext) in [("h264-colour-tags", "mp4"), ("h264-high10", "mp4"),
                            ("av1-config-obus", "mp4"), ("watermark-overlay", "mp4")] {
            let decoder = try MediaDecoder(url: try fixture(name, ext))
            defer { decoder.close() }
            XCTAssertEqual(decoder.videoInfo.demuxer?.name, DemuxerSummary.nativeISOBMFFName, "\(name).\(ext)")
            XCTAssertEqual(decoder.videoInfo.demuxer?.index, "Sample table", "\(name).\(ext)")
            XCTAssertNil(decoder.videoInfo.demuxer?.fallbackReason, "\(name).\(ext)")
            XCTAssertEqual(decoder.videoInfo.containerName, "QuickTime / MOV", "\(name).\(ext)")
        }
    }

    func testAVAssetWriterMovieUsesNativeISOBMFFDemuxerAndSeeks() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreISOBMFFFixture-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await FixtureClip.write(to: url, seconds: 2)
        let decoder = try MediaDecoder(url: url)
        defer { decoder.close() }
        XCTAssertEqual(decoder.videoInfo.demuxer?.name, DemuxerSummary.nativeISOBMFFName)
        XCTAssertNil(decoder.videoInfo.demuxer?.fallbackReason)
        XCTAssertEqual(decoder.videoInfo.audioTracks.count, 2)
        XCTAssertEqual(decoder.videoInfo.width, 320)
        XCTAssertEqual(decoder.videoInfo.height, 240)
        XCTAssertEqual(decoder.videoInfo.frameRate, 24, accuracy: 0.01)
        XCTAssertEqual(decoder.videoInfo.duration, 2, accuracy: 0.05)
        let first = try await decoder.seek(to: 0.5)
        let second = try await decoder.seek(to: 1.25)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
    }

    func testDisablingNativeISOBMFFDemuxerUsesLibavformat() throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: NativeISOBMFFDemuxing.preferenceKey)
        defaults.set(false, forKey: NativeISOBMFFDemuxing.preferenceKey)
        defer { defaults.set(saved, forKey: NativeISOBMFFDemuxing.preferenceKey) }
        let decoder = try MediaDecoder(url: try fixture("h264-colour-tags", "mp4"))
        defer { decoder.close() }
        XCTAssertEqual(decoder.videoInfo.demuxer?.name, DemuxerSummary.libavformatName)
    }

    func testHandlesMP4ByExtensionOrTypeBox() throws {
        XCTAssertTrue(NativeISOBMFFDemuxing.handles(URL(fileURLWithPath: "/nonexistent/clip.mp4")))
        XCTAssertTrue(NativeISOBMFFDemuxing.handles(URL(fileURLWithPath: "/nonexistent/clip.mov")))
        XCTAssertFalse(NativeISOBMFFDemuxing.handles(URL(fileURLWithPath: "/nonexistent/clip.mkv")))
        let url = try fixture("h264-colour-tags", "mp4")
        let renamed = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCoreRenamed-\(UUID().uuidString).dat")
        defer { try? FileManager.default.removeItem(at: renamed) }
        try Data(contentsOf: url).write(to: renamed)
        XCTAssertTrue(NativeISOBMFFDemuxing.handles(renamed))
    }

    /// A clip cut mid-GOP must neither show nor play what the edit list leaves out.
    func testTrimmedMovieStartsAtTheEdit() async throws {
        let decoder = try MediaDecoder(url: try fixture("h264-trimmed", "mp4"))
        defer { decoder.close() }
        XCTAssertEqual(decoder.videoInfo.demuxer?.name, DemuxerSummary.nativeISOBMFFName)
        var pictures: [Double] = []
        var sound: [Double] = []
        while let packet = try await decoder.demuxNextPacket() {
            for frame in await decoder.decodePacket(packet) {
                switch frame {
                case .video(let picture): pictures.append(picture.presentationTime)
                case .audio(_, let time): sound.append(time)
                default: break
                }
            }
        }
        XCTAssertEqual(pictures.min() ?? -1, 0.02, accuracy: 0.001)
        XCTAssertEqual(sound.min() ?? -1, 0, accuracy: 0.002)
    }

    func testFormerFallbackCodecsDecodeNatively() async throws {
        for (name, ext, video, audio) in [("mpeg4-part2", "mp4", true, false), ("mjpeg-mp2", "mov", true, true),
                                          ("h264-truehd", "mp4", true, true)] {
            let decoder = try MediaDecoder(url: try fixture(name, ext))
            defer { decoder.close() }
            XCTAssertEqual(decoder.videoInfo.demuxer?.name, DemuxerSummary.nativeISOBMFFName, name)
            var pictures = 0
            var buffers = 0
            while let packet = try await decoder.demuxNextPacket() {
                for frame in await decoder.decodePacket(packet) {
                    switch frame {
                    case .video: pictures += 1
                    case .audio: buffers += 1
                    default: break
                    }
                }
            }
            XCTAssertEqual(pictures > 0, video, name)
            XCTAssertEqual(buffers > 0, audio, name)
        }
    }

    func testTimedTextTracksAreListedAndDecoded() throws {
        let demuxer = try ISOBMFFDemuxer(url: try fixture("h264-timed-text", "mp4"), videoStreamIndex: -1)
        defer { demuxer.close() }
        let tracks = try XCTUnwrap(demuxer.getSubtitleTracks())
        XCTAssertEqual(tracks.map(\.isForced), [true, false])
        XCTAssertEqual(tracks.map(\.isHearingImpaired), [false, true])
        XCTAssertEqual(tracks.last?.language, "fra")
        XCTAssertEqual(tracks.last?.title, "Signs")
        XCTAssertEqual(demuxer.selectedSubtitleStreamIndex(), tracks.first?.streamIndex)

        let stream = try XCTUnwrap(tracks.first?.streamIndex)
        XCTAssertTrue(demuxer.isSubtitleStreamIndexed(stream))
        let config = try XCTUnwrap(demuxer.getSubtitleDecoderConfig(forStream: stream))
        let decoder = try FFmpegDecoder(demuxerConfig: config)
        func text(_ packets: [FFmpegDemuxerPacket]) -> [String] {
            // The decoder returns ASS events; the text is the last field.
            packets.compactMap { decoder.decodeSubtitlePacket($0)?.text?.components(separatedBy: ",,").last }
        }
        // A cue that began before the time asked for is still showing there.
        XCTAssertEqual(text(demuxer.subtitlePreroll(forTime: 1, lookback: 30)), ["First line"])
        XCTAssertEqual(text(demuxer.subtitlePackets(from: 0, to: 4, lookback: 0)), ["First line", "Second line"])
    }
}
