import AVFoundation
import Foundation
import XCTest
@testable import VidCore
@testable import VidCoreEngine

final class AirPlaySubtitleTests: XCTestCase {
    func testTrackNamesCannotBreakThePlaylist() throws {
        let info = AirPlayHLSStreamInfo(
            videoVariants: [Self.video], audioRenditions: [],
            subtitleRenditions: [AirPlayHLSSubtitleRendition(
                id: "s0", trackID: 0, language: "en", name: "One\r\n#EXT-X-ENDLIST\u{2028}\"Two\"\u{0}", isDefault: true,
                isForced: false, isHearingImpaired: false)])
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:8000/s/"))
        let text = AirPlayPlaylistBuilder.multivariantPlaylist(info: info, iFrameVariants: [], baseURL: base)
        XCTAssertTrue(text.contains("NAME=\"One #EXT-X-ENDLIST 'Two'\""), text)
        XCTAssertFalse(text.split(whereSeparator: \.isNewline).contains("#EXT-X-ENDLIST"), text)
    }

    private static let video = AirPlayHLSVideoVariant(
        id: "v0", width: 1920, height: 1080, frameRate: 24, bandwidth: 8_000_000, averageBandwidth: 6_000_000,
        codec: "hvc1.2.4.L120.B0", supplementalCodecs: nil, videoRange: "SDR", isStreamCopy: true)

    func testMultivariantPlaylistListsSubtitleRenditions() throws {
        let subtitles = [
            AirPlayHLSSubtitleRendition(
                id: "s0", trackID: 0, language: "en", name: "English", isDefault: true, isForced: false, isHearingImpaired: false),
            AirPlayHLSSubtitleRendition(
                id: "s1", trackID: 1, language: "en", name: "English (Forced)", isDefault: false, isForced: true,
                isHearingImpaired: false),
            AirPlayHLSSubtitleRendition(
                id: "s2", trackID: 2, language: nil, name: "Subtitles (SDH)", isDefault: false, isForced: false,
                isHearingImpaired: true),
        ]
        let info = AirPlayHLSStreamInfo(
            videoVariants: [Self.video], audioRenditions: [], subtitleRenditions: subtitles)
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:8000/s/"))
        let text = AirPlayPlaylistBuilder.multivariantPlaylist(info: info, iFrameVariants: [], baseURL: base)
        let lines = text.split(separator: "\n").map(String.init)
        let media = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=SUBTITLES") }
        XCTAssertEqual(media.count, 3)
        XCTAssertTrue(media.allSatisfy { $0.contains("GROUP-ID=\"subs\"") && $0.contains("AUTOSELECT=YES") })
        XCTAssertTrue(media[0].contains("DEFAULT=YES") && media[0].contains("LANGUAGE=\"en\""), media[0])
        XCTAssertTrue(media[0].contains("URI=\"http://127.0.0.1:8000/s/s0.m3u8\""), media[0])
        XCTAssertTrue(media[1].contains("DEFAULT=NO") && media[1].contains("FORCED=YES"), media[1])
        XCTAssertFalse(media[0].contains("FORCED"), media[0])
        XCTAssertFalse(media[2].contains("LANGUAGE="), media[2])
        XCTAssertTrue(media[2].contains(
            "CHARACTERISTICS=\"public.accessibility.transcribes-spoken-dialog,public.accessibility.describes-music-and-sound\""),
            media[2])
        let variants = lines.filter { $0.hasPrefix("#EXT-X-STREAM-INF:") }
        XCTAssertTrue(variants.allSatisfy { $0.contains("SUBTITLES=\"subs\"") && $0.contains("CLOSED-CAPTIONS=NONE") })

        let none = AirPlayHLSStreamInfo(videoVariants: [Self.video], audioRenditions: [])
        XCTAssertFalse(AirPlayPlaylistBuilder.multivariantPlaylist(info: none, iFrameVariants: [], baseURL: base)
            .contains("SUBTITLES"))

        let playlist = AirPlayPlaylistBuilder.subtitlePlaylist(id: "s0", durations: [6, 6, 5.5])
        XCTAssertTrue(playlist.contains("#EXT-X-TARGETDURATION:6"))
        XCTAssertTrue(playlist.contains("#EXT-X-PLAYLIST-TYPE:VOD") && playlist.hasSuffix("#EXT-X-ENDLIST\n"))
        XCTAssertTrue(playlist.contains("s0/seg_2.vtt"))
        XCTAssertFalse(playlist.contains("#EXT-X-MAP"))
    }

    func testTextConversion() {
        XCTAssertEqual(AirPlayWebVTT.plainText("<i>Hi</i> & <font color=red>bye</font> <3"), "<i>Hi</i> &amp; bye &lt;3")
        let ass = AirPlayWebVTT.assText(#"0,0,Default,,0,0,0,,{\an8}{\i1}Top{\i0} line\Nsecond{\b1}bold"#)
        XCTAssertEqual(ass.text, "<i>Top</i> line\nsecond<b>bold</b>")
        XCTAssertTrue(ass.isTop)
        let plain = AirPlayWebVTT.assText(#"0,0,Default,,0,0,0,,{\pos(10,10)\c&H00FF00&}a, b\hc"#)
        XCTAssertEqual(plain.text, "a, b\u{00a0}c")
        XCTAssertFalse(plain.isTop)
        // Nested styles closed out of order stay well formed.
        XCTAssertEqual(AirPlayWebVTT.assText(#"0,0,D,,0,0,0,,{\i1}a{\b1}b{\i0}c"#).text, "<i>a<b>b</b></i><b>c</b>")
        // A blank line would end the cue early.
        XCTAssertEqual(AirPlayWebVTT.plainText("one\n\n two "), "one\ntwo")
    }

    func testSegmentsRepeatCuesAcrossBoundariesAndApplyOriginAndDelay() throws {
        let cues = [
            SubtitleTextCue(start: 10.5, end: 11.2, text: "First", isASS: false),
            SubtitleTextCue(start: 11.5, end: 12.5, text: "Across", isASS: false),
            SubtitleTextCue(start: 14.0, end: nil, text: "Open", isASS: false),
            SubtitleTextCue(start: 15.0, end: 15.5, text: "Next", isASS: false),
        ]
        let timeline = AirPlayWebVTT.timelineCues(cues, origin: 10, delay: 0.25)
        XCTAssertEqual(timeline.map(\.start), [0.75, 1.75, 4.25, 5.25])
        // A cue with no end lasts until the next one.
        XCTAssertEqual(timeline[2].end, 5.25, accuracy: 0.0001)

        func segment(_ start: Double, _ end: Double) throws -> String {
            try XCTUnwrap(String(data: AirPlayWebVTT.segment(cues: timeline, start: start, end: end), encoding: .utf8))
        }
        let first = try segment(0, 2)
        XCTAssertTrue(first.hasPrefix("WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n"), first)
        XCTAssertTrue(first.contains("00:00:00.750 --> 00:00:01.450\nFirst"), first)
        XCTAssertTrue(first.contains("00:00:01.750 --> 00:00:02.750\nAcross"), first)
        let second = try segment(2, 4)
        XCTAssertTrue(second.contains("Across") && !second.contains("First"), second)
        // A window with no cues is still a valid WebVTT file.
        let empty = try segment(6, 8)
        XCTAssertEqual(empty, "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n\n")
    }

    /// Only the embedded text track the container indexes is offered; segments read each window, not the whole file.
    func testSessionOffersIndexedEmbeddedTrack() async throws {
        let fixture = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "hevc-srt", withExtension: "mkv"), "missing fixture hevc-srt.mkv")
        let decoder = try MediaDecoder(url: fixture)
        let tracks = decoder.videoInfo.subtitleTracks
        decoder.close()
        XCTAssertEqual(tracks.count, 2)
        let configuration = AirPlayStreamConfiguration(
            sourceURL: fixture, duration: 6, segmentDuration: 2,
            subtitleTracks: tracks.map { AirPlaySubtitleTrack(info: $0, cues: nil, isSelected: $0.language == "eng") })

        let session = AirPlaySession(configuration: configuration)
        let master = try await session.start(initialTime: 0, loopbackOnly: true)
        do {
            let base = master.deletingLastPathComponent()
            let masterData = try await URLSession.shared.data(from: master).0
            let text = String(decoding: masterData, as: UTF8.self)
            let media = text.split(separator: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=SUBTITLES") }
            XCTAssertEqual(media.count, 1, text)
            XCTAssertTrue(media.first?.contains("NAME=\"Indexed\"") == true, text)
            XCTAssertTrue(media.first?.contains("DEFAULT=YES") == true, text)

            let playlistData = try await URLSession.shared.data(from: base.appendingPathComponent("s0.m3u8")).0
            let playlist = String(decoding: playlistData, as: UTF8.self)
            let segments = playlist.split(separator: "\n").filter { $0.hasSuffix(".vtt") }
            XCTAssertGreaterThanOrEqual(segments.count, 3, playlist)

            func vtt(_ index: Int) async throws -> (String, String?) {
                let (data, response) = try await URLSession.shared.data(from: base.appendingPathComponent("s0/seg_\(index).vtt"))
                return (String(decoding: data, as: UTF8.self), (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"))
            }
            // Out of order, as after a seek: the later segment needs the cue begun in the earlier one.
            let (second, type) = try await vtt(1)
            XCTAssertEqual(type?.hasPrefix("text/vtt"), true)
            XCTAssertTrue(second.contains("00:00:01.500 --> 00:00:02.500\n<i>Across</i> the boundary &amp; more"), second)
            let (first, _) = try await vtt(0)
            XCTAssertTrue(first.contains("00:00:00.500 --> 00:00:01.200\nFirst line"), first)
            XCTAssertTrue(first.contains("Across"), first)
            let (last, _) = try await vtt(2)
            XCTAssertTrue(last.contains("Last line") && !last.contains("Across"), last)
            await session.stop()
        } catch {
            await session.stop()
            throw error
        }
    }

    /// Cues show at their own time on the copied video timeline via X-TIMESTAMP-MAP.
    @MainActor
    func testAVPlayerShowsCuesOnTheVideoTimeline() async throws {
        let fixture = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "hevc-srt", withExtension: "mkv"), "missing fixture hevc-srt.mkv")
        let decoder = try MediaDecoder(url: fixture)
        let tracks = decoder.videoInfo.subtitleTracks
        decoder.close()
        let session = AirPlaySession(configuration: AirPlayStreamConfiguration(
            sourceURL: fixture, duration: 6, segmentDuration: 2,
            subtitleTracks: tracks.map { AirPlaySubtitleTrack(info: $0, cues: nil, isSelected: true) }))
        let master = try await session.start(initialTime: 0, loopbackOnly: true)
        defer { Task { await session.stop() } }

        let item = AVPlayerItem(url: master)
        let collector = LegibleCollector()
        let output = AVPlayerItemLegibleOutput()
        output.setDelegate(collector, queue: .main)
        output.suppressesPlayerRendering = true
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        let group = try await item.asset.loadMediaSelectionGroup(for: .legible)
        var option: AVMediaSelectionOption?
        for candidate in group?.options ?? [] where await candidate.loadPlaylistName() == "Indexed" {
            option = candidate
        }
        let indexedOption = try XCTUnwrap(option)
        item.select(indexedOption, in: try XCTUnwrap(group))
        player.play()
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !collector.seen("Last line") {
            try await Task.sleep(for: .milliseconds(100))
        }
        player.pause()

        for (text, expected) in [("First line", 0.5), ("Across", 1.5), ("Last line", 4.2)] {
            let time = try XCTUnwrap(collector.firstTime(of: text), "AVPlayer never showed \(text): \(collector.events)")
            XCTAssertEqual(time, expected, accuracy: 0.15, "\(text) shown at \(time)")
        }
    }

    /// Track change switches rendition on the same stream; delay change rebuilds it.
    @MainActor
    func testPlayerSubtitleChangesFollowLive() async throws {
        let fixture = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "hevc-srt", withExtension: "mkv"), "missing fixture hevc-srt.mkv")
        let viewModel = PlayerViewModel(url: fixture)
        viewModel.player.volume = 0
        defer { viewModel.cleanup() }
        await viewModel.loadVideo()
        viewModel.pause(manually: true)
        let player = viewModel.player
        let indexed = try XCTUnwrap(player.subtitleTracks.firstIndex { $0.title == "Indexed" })
        await player.selectSubtitleTrack(at: -1)

        try await viewModel.airPlay.startLocalSession(showWindow: false, loopbackOnly: true)
        let airPlay = viewModel.airPlay
        func selected() async throws -> String? {
            let item = try XCTUnwrap(airPlay.avPlayer.currentItem)
            let loaded = try await item.asset.loadMediaSelectionGroup(for: .legible)
            let group = try XCTUnwrap(loaded)
            return await item.currentMediaSelection.selectedMediaOption(in: group)?.loadPlaylistName()
        }
        func waitFor(_ name: String?, _ what: String) async throws {
            let deadline = Date().addingTimeInterval(8)
            var current = try await selected()
            while current != name, Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
                current = try await selected()
            }
            XCTAssertEqual(current, name, what)
        }
        try await waitFor(nil, "subtitles off at start")
        let stream = try XCTUnwrap(airPlay.avPlayer.currentItem)

        await player.selectSubtitleTrack(at: indexed)
        try await waitFor("Indexed", "selected track shown")
        XCTAssertTrue(airPlay.avPlayer.currentItem === stream, "switching tracks rebuilt the stream")

        await player.selectSubtitleTrack(at: -1)
        try await waitFor(nil, "subtitles turned off")

        await player.selectSubtitleTrack(at: indexed)
        try await waitFor("Indexed", "selected again")
        player.subtitleDelay = 0.5
        let deadline = Date().addingTimeInterval(8)
        while airPlay.avPlayer.currentItem === stream, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(airPlay.avPlayer.currentItem === stream, "a delay change didn't rebuild the stream")
        await airPlay.reloadFinished()
        try await waitFor("Indexed", "selection kept after the rebuild")

        // The receiver's own menu: its choice reaches the player.
        let rebuilt = try XCTUnwrap(airPlay.avPlayer.currentItem)
        let loadedGroup = try await rebuilt.asset.loadMediaSelectionGroup(for: .legible)
        let group = try XCTUnwrap(loadedGroup)
        rebuilt.select(nil, in: group)
        var deadline2 = Date().addingTimeInterval(8)
        while player.selectedSubtitleTrackIndex != -1, Date() < deadline2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.selectedSubtitleTrackIndex, -1, "receiver turning subtitles off didn't reach the player")
        try await Task.sleep(for: .milliseconds(500))
        try await waitFor(nil, "the player's change wasn't echoed back as a new selection")
        rebuilt.select(group.options.first, in: group)
        deadline2 = Date().addingTimeInterval(8)
        while player.selectedSubtitleTrackIndex != indexed, Date() < deadline2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.selectedSubtitleTrackIndex, indexed, "receiver's track choice didn't reach the player")
        XCTAssertTrue(airPlay.avPlayer.currentItem === rebuilt, "following the receiver rebuilt the stream")
        await airPlay.disconnectAsync()
    }
}

private final class LegibleCollector: NSObject, AVPlayerItemLegibleOutputPushDelegate, @unchecked Sendable {
    // Confined to the main queue: the delegate queue and the test's polling both run there.
    private(set) var events: [(time: Double, text: String)] = []

    func legibleOutput(
        _ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
        nativeSampleBuffers: [Any], forItemTime itemTime: CMTime
    ) {
        for string in strings { events.append((itemTime.seconds, string.string)) }
    }

    func seen(_ text: String) -> Bool { firstTime(of: text) != nil }

    func firstTime(of text: String) -> Double? { events.first { $0.text.contains(text) }?.time }
}
