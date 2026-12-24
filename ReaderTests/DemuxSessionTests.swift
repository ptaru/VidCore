import XCTest
@testable import MKV

/// Minimal Matroska writer for `MKVDemuxSession` tests; payload bytes are synthetic, only structure/timing/positioning are tested.
private struct MatroskaFixture {
    struct Block {
        var track: UInt8
        var time: Int16
        var keyframe = true
        var frames: [Data]
        /// 0 none, 1 Xiph, 2 fixed, 3 EBML.
        var lacing: UInt8 = 0
        /// Written as a BlockGroup with BlockDuration (and ReferenceBlock when not a keyframe).
        var duration: UInt64?
        /// BlockMore children (BlockAddID, nil to omit it, and BlockAdditional); needs `duration`.
        var additions: [(id: UInt64?, data: Data)] = []
    }

    struct Cluster {
        var time: UInt64
        var blocks: [Block]
        var unknownSize = false
        /// A CRC-32 element ahead of the Timestamp, as some muxers write.
        var leadingCRC = false
    }

    var clusters: [Cluster]
    /// Cue points: (time, track, cluster index).
    var cues: [(UInt64, UInt8, Int)] = []
    /// Cues after the Clusters, found through the SeekHead; otherwise before them.
    var cuesAtEnd = true
    var includeCues = true
    var strippedHeader: Data?
    /// Subtitle track 3 zlib-compressed (ContentCompAlgo 0, block scope).
    var zlibSubtitles = false
    var chapters: [(uid: UInt64, startNanoseconds: UInt64, title: String)] = []
    var attachments: [(name: String, mime: String, data: Data)] = []
    /// Cue points also give CueRelativePosition, the block's offset in its Cluster.
    var relativeCuePositions = false
    var title: String?
    /// Tags written after the Clusters and listed in the SeekHead, as mkvmerge writes.
    var tags: [(targetType: UInt64?, trackUID: UInt64?, simple: [(String, String)])] = []

    static func uint(_ value: UInt64, _ count: Int = 8) -> Data {
        Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
    /// An RFC 1950 stream: header, raw deflate, Adler-32.
    static func zlib(_ data: Data) -> Data {
        let deflated = try! (data as NSData).compressed(using: .zlib) as Data
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        return Data([0x78, 0x9c]) + deflated + uint(UInt64(b << 16 | a), 4)
    }
    static func size(_ value: Int) -> Data { uint(UInt64(value) | (UInt64(1) << 56)) }
    static func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + size(payload.count) + payload }

    func tracks() -> Data {
        var video = Self.element([0xd7], Data([1])) + Self.element([0x83], Data([1]))
            + Self.element([0x86], Data("V_VP9".utf8))
            + Self.element([0x23, 0xe3, 0x83], Self.uint(40_000_000))
            + Self.element([0xe0], Self.element([0xb0], Self.uint(64, 2)) + Self.element([0xba], Self.uint(48, 2)))
        if let strippedHeader {
            let compression = Self.element([0x42, 0x54], Data([3])) + Self.element([0x42, 0x55], strippedHeader)
            let encoding = Self.element([0x50, 0x31], Data([0])) + Self.element([0x50, 0x32], Data([1]))
                + Self.element([0x50, 0x33], Data([0])) + Self.element([0x50, 0x34], compression)
            video += Self.element([0x6d, 0x80], Self.element([0x62, 0x40], encoding))
        }
        let audio = Self.element([0xd7], Data([2])) + Self.element([0x83], Data([2]))
            + Self.element([0x86], Data("A_AC3".utf8))
            + Self.element([0x23, 0xe3, 0x83], Self.uint(10_000_000))
            + Self.element([0x22, 0xb5, 0x9c], Data("fre".utf8))
            + Self.element([0xe1], Self.element([0xb5], Self.uint(Double(48_000).bitPattern)) + Self.element([0x9f], Data([6])))
        var subtitle = Self.element([0xd7], Data([3])) + Self.element([0x83], Data([0x11]))
            + Self.element([0x86], Data("S_TEXT/UTF8".utf8)) + Self.element([0x55, 0xaa], Data([1]))
            + Self.element([0x55, 0xab], Data([1]))
        if zlibSubtitles {
            let compression = Self.element([0x42, 0x54], Data([0]))
            let encoding = Self.element([0x50, 0x32], Data([1])) + Self.element([0x50, 0x34], compression)
            subtitle += Self.element([0x6d, 0x80], Self.element([0x62, 0x40], encoding))
        }
        return Self.element([0x16, 0x54, 0xae, 0x6b],
            Self.element([0xae], video) + Self.element([0xae], audio) + Self.element([0xae], subtitle))
    }

    func blockPayload(_ block: Block) -> Data {
        var data = Data([0x80 | block.track]) + Self.uint(UInt64(UInt16(bitPattern: block.time)), 2)
        var flags = block.lacing << 1
        if block.duration == nil, block.keyframe { flags |= 0x80 }
        data.append(flags)
        if block.lacing != 0 {
            data.append(UInt8(block.frames.count - 1))
            switch block.lacing {
            case 1:
                for frame in block.frames.dropLast() {
                    var remaining = frame.count
                    while remaining >= 255 { data.append(255); remaining -= 255 }
                    data.append(UInt8(remaining))
                }
            case 3:
                // First size as a 2-byte VINT, deltas as 2-byte signed VINTs.
                data += Self.uint(UInt64(0x4000 | block.frames[0].count), 2)
                for index in 1..<(block.frames.count - 1) {
                    let delta = block.frames[index].count - block.frames[index - 1].count
                    data += Self.uint(UInt64(0x4000 | (delta + 8191)), 2)
                }
            default:
                break
            }
        }
        for frame in block.frames { data += zlibSubtitles && block.track == 3 ? Self.zlib(frame) : frame }
        return data
    }

    func cluster(_ cluster: Cluster) -> Data { clusterParts(cluster).data }

    /// A Cluster, and each block element's offset from the Cluster's data start.
    func clusterParts(_ cluster: Cluster) -> (data: Data, blockOffsets: [Int]) {
        var payload = (cluster.leadingCRC ? Self.element([0xbf], Data([1, 2, 3, 4])) : Data())
            + Self.element([0xe7], Self.uint(cluster.time))
        var blockOffsets: [Int] = []
        for block in cluster.blocks {
            blockOffsets.append(payload.count)
            if let duration = block.duration {
                var group = Self.element([0xa1], blockPayload(block)) + Self.element([0x9b], Self.uint(duration))
                if !block.keyframe { group += Self.element([0xfb], Self.uint(UInt64(bitPattern: -40), 8)) }
                if !block.additions.isEmpty {
                    let mores = block.additions.map { addition in
                        Self.element([0xa6], (addition.id.map { Self.element([0xee], Self.uint($0, 1)) } ?? Data())
                            + Self.element([0xa5], addition.data))
                    }.reduce(Data(), +)
                    group += Self.element([0x75, 0xa1], mores)
                }
                payload += Self.element([0xa0], group)
            } else {
                payload += Self.element([0xa3], blockPayload(block))
            }
        }
        let length = cluster.unknownSize ? Data([0x01]) + Data(repeating: 0xff, count: 7) : Self.size(payload.count)
        return (Data([0x1f, 0x43, 0xb6, 0x75]) + length + payload, blockOffsets)
    }

    func cuesElement(clusterOffsets: [Int]) -> Data {
        var points = Data()
        for (time, track, index) in cues {
            var position = Self.element([0xf7], Data([track])) + Self.element([0xf1], Self.uint(UInt64(clusterOffsets[index])))
            if relativeCuePositions {
                let blocks = clusters[index].blocks
                let offsets = clusterParts(clusters[index]).blockOffsets
                if let match = blocks.indices.first(where: { blocks[$0].track == track && Int64(clusters[index].time) + Int64(blocks[$0].time) == Int64(time) }) {
                    position += Self.element([0xf0], Self.uint(UInt64(offsets[match])))
                }
            }
            points += Self.element([0xbb], Self.element([0xb3], Self.uint(time)) + Self.element([0xb7], position))
        }
        return Self.element([0x1c, 0x53, 0xbb, 0x6b], points)
    }

    func chaptersElement() -> Data? {
        guard !chapters.isEmpty else { return nil }
        let atoms = chapters.map { chapter in
            Self.element([0xb6], Self.element([0x73, 0xc4], Self.uint(chapter.uid))
                + Self.element([0x91], Self.uint(chapter.startNanoseconds))
                + Self.element([0x80], Self.element([0x85], Data(chapter.title.utf8))))
        }.reduce(Data(), +)
        return Self.element([0x10, 0x43, 0xa7, 0x70], Self.element([0x45, 0xb9], atoms))
    }

    func attachmentsElement() -> Data? {
        guard !attachments.isEmpty else { return nil }
        let files = attachments.map { file in
            Self.element([0x61, 0xa7], Self.element([0x46, 0x6e], Data(file.name.utf8))
                + Self.element([0x46, 0x60], Data(file.mime.utf8)) + Self.element([0x46, 0x5c], file.data))
        }.reduce(Data(), +)
        return Self.element([0x19, 0x41, 0xa4, 0x69], files)
    }

    func tagsElement() -> Data? {
        guard !tags.isEmpty else { return nil }
        let entries = tags.map { tag in
            var targets = Data()
            if let type = tag.targetType { targets += Self.element([0x68, 0xca], Self.uint(type)) }
            if let uid = tag.trackUID { targets += Self.element([0x63, 0xc5], Self.uint(uid)) }
            let simple = tag.simple.map { name, value in
                Self.element([0x67, 0xc8], Self.element([0x45, 0xa3], Data(name.utf8)) + Self.element([0x44, 0x87], Data(value.utf8)))
            }.reduce(Data(), +)
            return Self.element([0x73, 0x73], Self.element([0x63, 0xc0], targets) + simple)
        }.reduce(Data(), +)
        return Self.element([0x12, 0x54, 0xc3, 0x67], entries)
    }

    func build() -> Data {
        let ebml = Self.element([0x1a, 0x45, 0xdf, 0xa3], Self.element([0x42, 0x82], Data("matroska".utf8)))
        let info = Self.element([0x15, 0x49, 0xa9, 0x66],
            Self.element([0x2a, 0xd7, 0xb1], Self.uint(1_000_000)) + Self.element([0x44, 0x89], Self.uint(Double(2_000).bitPattern))
                + (title.map { Self.element([0x7b, 0xa9], Data($0.utf8)) } ?? Data()))
        let clusterData = clusters.map(cluster)
        let tagsData = tagsElement()
        let cuesInSeekHead = includeCues && cuesAtEnd
        let placeholderCues = includeCues ? cuesElement(clusterOffsets: Array(repeating: 0, count: clusters.count)) : Data()
        func seekHead(_ cuesPosition: Int, _ tagsPosition: Int) -> Data {
            func seek(_ id: [UInt8], _ position: Int) -> Data {
                Self.element([0x4d, 0xbb], Self.element([0x53, 0xab], Data(id)) + Self.element([0x53, 0xac], Self.uint(UInt64(position))))
            }
            let seeks = (cuesInSeekHead ? seek([0x1c, 0x53, 0xbb, 0x6b], cuesPosition) : Data())
                + (tagsData != nil ? seek([0x12, 0x54, 0xc3, 0x67], tagsPosition) : Data())
            return Self.element([0x11, 0x4d, 0x9b, 0x74], seeks)
        }
        let head = cuesInSeekHead || tagsData != nil ? seekHead(0, 0) : Data()
        var before = head + info + tracks() + (chaptersElement() ?? Data()) + (attachmentsElement() ?? Data())
        if includeCues && !cuesAtEnd { before += placeholderCues }
        var offsets: [Int] = []
        var cursor = before.count
        for data in clusterData { offsets.append(cursor); cursor += data.count }
        var body = before
        var trailer = Data()
        if includeCues {
            let cues = cuesElement(clusterOffsets: offsets)
            if cuesAtEnd { trailer += cues } else { body = body.dropLast(placeholderCues.count) + cues }
        }
        body += clusterData.reduce(Data(), +)
        let tagsPosition = cursor + trailer.count
        trailer += tagsData ?? Data()
        if !head.isEmpty { body = seekHead(cursor, tagsPosition) + body.dropFirst(head.count) }
        body += trailer
        return ebml + Data([0x18, 0x53, 0x80, 0x67]) + Self.size(body.count) + body
    }

    func write() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("demux-\(UUID().uuidString).mkv")
        try build().write(to: url)
        return url
    }
}

private func payload(_ session: MKVDemuxSession, _ frame: MKVDemuxFrame) throws -> Data {
    var data = Data(count: frame.size)
    try data.withUnsafeMutableBytes { try session.readPayload(of: frame, into: $0) }
    return data
}

private func frames(_ session: MKVDemuxSession) throws -> [MKVDemuxFrame] {
    var result: [MKVDemuxFrame] = []
    while let frame = try session.nextFrame() { result.append(frame) }
    return result
}

private func bytes(_ value: UInt8, _ count: Int) -> Data { Data(repeating: value, count: count) }

final class DemuxSessionTests: XCTestCase {
    private var urls: [URL] = []

    override func tearDown() {
        for url in urls { try? FileManager.default.removeItem(at: url) }
        super.tearDown()
    }

    private func open(_ fixture: MatroskaFixture) throws -> MKVDemuxSession {
        let url = try fixture.write()
        urls.append(url)
        return try MKVDemuxSession(url: url)
    }

    private func standardFixture() -> MatroskaFixture {
        var fixture = MatroskaFixture(clusters: [
            .init(time: 0, blocks: [
                .init(track: 1, time: 0, frames: [bytes(0xa0, 40)]),
                .init(track: 2, time: 0, frames: [bytes(0xb0, 10)]),
                .init(track: 3, time: 5, frames: [Data("hello".utf8)], duration: 900),
                .init(track: 1, time: 40, keyframe: false, frames: [bytes(0xa1, 20)], duration: 40),
            ]),
            .init(time: 1000, blocks: [
                .init(track: 2, time: -10, frames: [bytes(0xb1, 10)]),
                .init(track: 1, time: 0, frames: [bytes(0xa2, 40)]),
                .init(track: 2, time: 0, frames: [bytes(0xb2, 10)]),
                .init(track: 1, time: 40, keyframe: false, frames: [bytes(0xa3, 20)]),
            ]),
        ])
        fixture.cues = [(0, 1, 0), (1000, 1, 1), (5, 3, 0)]
        return fixture
    }

    func testReadsTracksTimingKeyframesAndPayloadsInFileOrder() throws {
        let session = try open(standardFixture())
        XCTAssertEqual(session.tracks.map(\.codecID), ["V_VP9", "A_AC3", "S_TEXT/UTF8"])
        XCTAssertEqual(session.tracks[0].pixelWidth, 64)
        XCTAssertEqual(session.tracks[1].language, "fre")
        XCTAssertEqual(session.tracks[1].legacyLanguage, "fre")
        XCTAssertNil(session.tracks[2].legacyLanguage)
        XCTAssertEqual(session.tracks[1].channels, 6)
        XCTAssertTrue(session.tracks[2].isForced)
        XCTAssertTrue(session.tracks[2].isHearingImpaired)
        XCTAssertEqual(session.durationNanoseconds, 2_000_000_000)
        XCTAssertEqual(session.timestampScale, 1_000_000)

        let all = try frames(session)
        XCTAssertEqual(all.map(\.trackNumber), [1, 2, 3, 1, 2, 1, 2, 1])
        XCTAssertEqual(all.map(\.timestampNanoseconds), [0, 0, 5, 40, 990, 1000, 1000, 1040].map { Optional(Int64($0) * 1_000_000) })
        XCTAssertEqual(all.map(\.isKeyframe), [true, true, true, false, true, true, true, false])
        // BlockDuration wins; otherwise the track's DefaultDuration.
        XCTAssertEqual(all[2].durationNanoseconds, 900_000_000)
        XCTAssertEqual(all[0].durationNanoseconds, 40_000_000)
        XCTAssertEqual(try payload(session, all[0]), bytes(0xa0, 40))
        XCTAssertEqual(try payload(session, all[2]), Data("hello".utf8))
        XCTAssertEqual(try payload(session, all[7]), bytes(0xa3, 20))
        XCTAssertNil(try session.nextFrame())
    }

    func testLacingModesSplitFramesAndTimeLaterFramesByDefaultDuration() throws {
        let frameSets: [UInt8: [Data]] = [
            1: [bytes(1, 300), bytes(2, 7), bytes(3, 12)],
            2: [bytes(4, 16), bytes(5, 16), bytes(6, 16)],
            3: [bytes(7, 30), bytes(8, 25), bytes(9, 41), bytes(10, 3)],
        ]
        for lacing: UInt8 in [1, 2, 3] {
            var fixture = MatroskaFixture(clusters: [.init(time: 100, blocks: [
                .init(track: 1, time: 0, frames: [bytes(0xa0, 4)]),
                .init(track: 2, time: 0, frames: frameSets[lacing]!, lacing: lacing),
            ])])
            fixture.cues = [(100, 1, 0)]
            let session = try open(fixture)
            let audio = try frames(session).filter { $0.trackNumber == 2 }
            XCTAssertEqual(try audio.map { try payload(session, $0) }, frameSets[lacing], "lacing \(lacing)")
            XCTAssertEqual(audio.map(\.timestampNanoseconds),
                           audio.indices.map { Optional(Int64(100 + $0 * 10) * 1_000_000) }, "lacing \(lacing)")
        }
    }

    func testUnknownSizedClusterEndsAtTheNextClusterAndCuesComeFromTheSeekHead() throws {
        var fixture = standardFixture()
        fixture.clusters[0].unknownSize = true
        let session = try open(fixture)
        XCTAssertEqual(try frames(session).count, 8)
        XCTAssertEqual(session.cueTimes(track: 1), [0, 1_000_000_000])
        XCTAssertTrue(session.hasCues(track: 3))
    }

    func testCuesBeforeClustersAreReadInline() throws {
        var fixture = standardFixture()
        fixture.cuesAtEnd = false
        let session = try open(fixture)
        XCTAssertEqual(session.cueTimes(track: 1), [0, 1_000_000_000])
        XCTAssertEqual(try frames(session).count, 8)
    }

    func testReadsTitleAndWholeFileTagsButNotTrackTags() throws {
        var fixture = standardFixture()
        fixture.title = "Quantum of Solace"
        fixture.tags = [
            (targetType: 70, trackUID: nil, simple: [("TITLE", "Bond Collection"), ("DIRECTOR", "Unknown")]),
            (targetType: 50, trackUID: nil, simple: [("director", "Marc Forster"), ("DATE_RELEASED", "2008-10-31")]),
            (targetType: nil, trackUID: 1, simple: [("BPS", "12000000"), ("GENRE", "Track tag")]),
            (targetType: nil, trackUID: nil, simple: [("GENRE", "Action")]),
        ]
        let session = try open(fixture)
        XCTAssertEqual(session.title, "Quantum of Solace")
        let tags = try session.readTags()
        XCTAssertEqual(tags["DIRECTOR"], "Marc Forster", "the movie-level tag wins over the collection's")
        XCTAssertEqual(tags["TITLE"], "Bond Collection", "a name only the collection has is kept")
        XCTAssertEqual(tags["DATE_RELEASED"], "2008-10-31")
        XCTAssertEqual(tags["GENRE"], "Action")
        XCTAssertNil(tags["BPS"])
        // Reading the Tags leaves frames reading from the start.
        XCTAssertEqual(try frames(session).count, try frames(open(standardFixture())).count)
    }

    private func subtitleFixture() -> MatroskaFixture {
        var fixture = standardFixture()
        fixture.clusters[1].blocks.append(.init(track: 3, time: 10, frames: [Data("world".utf8)]))
        fixture.cues.append((1010, 3, 1))
        fixture.relativeCuePositions = true
        return fixture
    }

    func testCuedSubtitlePayloadsReadOnlyTheCuedBlocksAndKeepTheReadPosition() throws {
        let session = try open(subtitleFixture())
        let first = try session.nextFrame()
        XCTAssertTrue(session.hasCuedBlocks(track: 3))
        XCTAssertFalse(session.hasCuedBlocks(track: 1), "only subtitle tracks are kept")
        let payloads = try session.cuedSubtitlePayloads(track: 3, byteLimit: .max)
        XCTAssertEqual(payloads.map { String(decoding: $0, as: UTF8.self) }, ["hello", "world"])
        XCTAssertEqual(try session.cuedSubtitlePayloads(track: 3, byteLimit: 1).count, 1, "stops at the byte limit")
        let rest = try frames(session)
        XCTAssertEqual(first.map { [$0] + rest }?.count, try frames(open(subtitleFixture())).count)
    }

    func testCuedSubtitlePayloadsAreInflated() throws {
        var fixture = subtitleFixture()
        fixture.zlibSubtitles = true
        let payloads = try open(fixture).cuedSubtitlePayloads(track: 3, byteLimit: .max)
        XCTAssertEqual(payloads.map { String(decoding: $0, as: UTF8.self) }, ["hello", "world"])
    }

    func testCuesWithoutRelativePositionsLocateNoBlocks() throws {
        var fixture = subtitleFixture()
        fixture.relativeCuePositions = false
        let session = try open(fixture)
        XCTAssertTrue(session.hasCues(track: 3))
        XCTAssertFalse(session.hasCuedBlocks(track: 3))
        XCTAssertEqual(try session.cuedSubtitlePayloads(track: 3, byteLimit: .max), [])
    }

    func testFileWithoutTitleOrTagsReadsEmpty() throws {
        let session = try open(standardFixture())
        XCTAssertNil(session.title)
        XCTAssertEqual(try session.readTags(), [:])
    }

    func testSeekLandsOnTheCueAndDropsEarlierAudioAndVideoButNotSubtitles() throws {
        let session = try open(standardFixture())
        XCTAssertEqual(try session.seek(toNanoseconds: 1_020_000_000, track: 1), 1_000_000_000)
        let after = try frames(session)
        // The audio block at 990 ms precedes the cue and is dropped.
        XCTAssertEqual(after.map(\.trackNumber), [1, 2, 1])
        XCTAssertEqual(after.first?.timestampNanoseconds, 1_000_000_000)
        XCTAssertEqual(after.first?.isKeyframe, true)

        // A target before the first cue yields the first cue from the start.
        XCTAssertEqual(try session.seek(toNanoseconds: -5, track: 1), 0)
        let start = try frames(session)
        XCTAssertEqual(start.first?.trackNumber, 1)
        XCTAssertTrue(start.contains { $0.trackNumber == 3 })
    }

    func testSeekKeepsSubtitlesThatPrecedeTheCue() throws {
        var fixture = standardFixture()
        fixture.clusters[1].blocks.insert(.init(track: 3, time: -20, frames: [Data("still".utf8)], duration: 500), at: 0)
        let session = try open(fixture)
        try session.seek(toNanoseconds: 1_000_000_000, track: 1)
        let subtitles = try frames(session).filter { $0.trackNumber == 3 }
        XCTAssertEqual(try subtitles.map { try payload(session, $0) }, [Data("still".utf8)])
    }

    func testHeaderStrippingPrefixesEveryFrame() throws {
        var fixture = standardFixture()
        fixture.strippedHeader = Data([0x00, 0x00, 0x01])
        let session = try open(fixture)
        let video = try frames(session).filter { $0.trackNumber == 1 }
        XCTAssertEqual(video.first?.size, 43)
        XCTAssertEqual(try payload(session, video[0]), Data([0, 0, 1]) + bytes(0xa0, 40))
    }

    func testFilesWithoutCuesAreIndexedFromClusterKeyframes() throws {
        var fixture = standardFixture()
        fixture.includeCues = false
        let session = try open(fixture)
        XCTAssertTrue(session.isIndexedByScan)
        // Video keyframes at the start of each Cluster; audio at every Cluster; no subtitles.
        XCTAssertEqual(session.cueTimes(track: 1), [0, 1_000_000_000])
        XCTAssertEqual(session.cueTimes(track: 2), [0, 1_000_000_000])
        XCTAssertFalse(session.hasCues(track: 3))

        XCTAssertEqual(try session.seek(toNanoseconds: 1_020_000_000, track: 1), 1_000_000_000)
        let after = try frames(session)
        XCTAssertEqual(after.map(\.trackNumber), [1, 2, 1])
        XCTAssertEqual(after.first?.isKeyframe, true)
    }

    func testCueLessIndexSkipsClustersWithoutAVideoKeyframeAndWalksUnknownSizes() throws {
        var fixture = standardFixture()
        fixture.includeCues = false
        fixture.clusters[0].unknownSize = true
        fixture.clusters.append(.init(time: 2000, blocks: [
            .init(track: 1, time: 0, keyframe: false, frames: [bytes(0xa4, 20)]),
            .init(track: 2, time: 0, frames: [bytes(0xb3, 10)]),
        ]))
        let session = try open(fixture)
        XCTAssertEqual(session.cueTimes(track: 1), [0, 1_000_000_000])
        XCTAssertEqual(session.cueTimes(track: 2), [0, 1_000_000_000, 2_000_000_000])
        // A seek past the last keyframe lands on it, not on the Cluster without one.
        XCTAssertEqual(try session.seek(toNanoseconds: 2_500_000_000, track: 1), 1_000_000_000)
        XCTAssertEqual(try frames(session).first?.timestampNanoseconds, 1_000_000_000)
    }

    func testCueLessSeekBisectsWithoutScanningAndStepsBackToAKeyframeCluster() throws {
        var fixture = standardFixture()
        fixture.includeCues = false
        fixture.clusters.append(.init(time: 2000, blocks: [
            .init(track: 1, time: 0, keyframe: false, frames: [bytes(0xa4, 20)]),
            .init(track: 2, time: 0, frames: [bytes(0xb3, 10)]),
        ]))
        for index in fixture.clusters.indices { fixture.clusters[index].leadingCRC = true }
        // Seeking first, before anything builds the scanned index.
        let session = try open(fixture)
        XCTAssertEqual(try session.seek(toNanoseconds: 1_020_000_000, track: 1), 1_000_000_000)
        XCTAssertEqual(try frames(session).first?.isKeyframe, true)
        XCTAssertEqual(try session.seek(toNanoseconds: 2_500_000_000, track: 1), 1_000_000_000)
        XCTAssertEqual(try session.seek(toNanoseconds: 2_500_000_000, track: 2), 2_000_000_000)
        XCTAssertEqual(try session.seek(toNanoseconds: 0, track: 1), 0)
        XCTAssertFalse(session.hasCues(track: 3))
    }

    /// Cues only at Cluster starts, with a keyframe mid-Cluster they do not list.
    private func sparseCueFixture() -> MatroskaFixture {
        var fixture = MatroskaFixture(clusters: [
            .init(time: 0, blocks: [
                .init(track: 1, time: 0, frames: [bytes(0xa0, 40)]),
                .init(track: 2, time: 0, frames: [bytes(0xb0, 10)]),
                .init(track: 1, time: 500, keyframe: false, frames: [bytes(0xa1, 20)]),
                .init(track: 1, time: 1500, frames: [bytes(0xa2, 40)]),
                .init(track: 2, time: 1500, frames: [bytes(0xb1, 10)]),
                .init(track: 1, time: 2000, keyframe: false, frames: [bytes(0xa3, 20)]),
            ]),
            .init(time: 4000, blocks: [
                .init(track: 1, time: 0, frames: [bytes(0xa4, 40)]),
                .init(track: 2, time: 0, frames: [bytes(0xb2, 10)]),
            ]),
        ])
        fixture.cues = [(0, 1, 0), (4000, 1, 1)]
        return fixture
    }

    func testSeekScansHeadersForAKeyframeTheCuesMiss() throws {
        let session = try open(sparseCueFixture())
        XCTAssertEqual(session.cueTimes(track: 1), [0, 4_000_000_000])
        // 1.8 s past the cue: a header-only scan finds the keyframe at 1.5 s.
        let before = MKVDemuxByteCounts.current.payload
        XCTAssertEqual(try session.seek(toNanoseconds: 1_800_000_000, track: 1), 1_500_000_000)
        XCTAssertEqual(MKVDemuxByteCounts.current.payload, before, "the scan reads no payloads")
        let first = try XCTUnwrap(session.nextFrame())
        XCTAssertEqual(first.trackNumber, 1)
        XCTAssertEqual(first.timestampNanoseconds, 1_500_000_000)
        XCTAssertTrue(first.isKeyframe)
        XCTAssertEqual(session.cueTimes(track: 1), [0, 1_500_000_000, 4_000_000_000])
        // Within a second of a known keyframe, no scan is needed.
        XCTAssertEqual(try session.seek(toNanoseconds: 4_300_000_000, track: 1), 4_000_000_000)
        XCTAssertEqual(try session.seek(toNanoseconds: 1_700_000_000, track: 1), 1_500_000_000)
    }

    func testCompleteCuesAreNotScanned() throws {
        // Keyframes 2 s apart, each cued: once two are read in a row, seeks trust the Cues.
        var fixture = MatroskaFixture(clusters: [0, 2000, 4000].map { time in
            .init(time: UInt64(time), blocks: [
                .init(track: 1, time: 0, frames: [bytes(0xa0, 40)]),
                .init(track: 1, time: 1000, keyframe: false, frames: [bytes(0xa1, 20)]),
            ])
        })
        fixture.cues = [(0, 1, 0), (2000, 1, 1), (4000, 1, 2)]
        let session = try open(fixture)
        _ = try session.nextFrame()
        _ = try session.nextFrame()
        _ = try session.nextFrame()
        let readBefore = MKVDemuxByteCounts.current.read
        XCTAssertEqual(try session.seek(toNanoseconds: 5_500_000_000, track: 1), 4_000_000_000)
        XCTAssertEqual(MKVDemuxByteCounts.current.read, readBefore, "no scan, and the target window not yet read")
    }

    func testKeyframesReadDuringPlaybackJoinTheIndex() throws {
        let session = try open(sparseCueFixture())
        _ = try frames(session)
        XCTAssertEqual(session.cueTimes(track: 1), [0, 1_500_000_000, 4_000_000_000])
        XCTAssertEqual(session.cueTimes(track: 2), [], "audio keeps its own cues")
    }

    func testZlibCompressedFramesAreInflated() throws {
        var fixture = standardFixture()
        fixture.zlibSubtitles = true
        let session = try open(fixture)
        let subtitles = try frames(session).filter { $0.trackNumber == 3 }
        XCTAssertEqual(subtitles.count, 1)
        XCTAssertEqual(subtitles.first?.size, 5)
        XCTAssertEqual(try payload(session, subtitles[0]), Data("hello".utf8))
    }

    func testBlockAdditionsReachTheBlocksFirstFrameOnly() throws {
        let t35 = Data([0xb5, 0x00, 0x3c, 0x00, 0x01, 0x04, 0x01])
        let fixture = MatroskaFixture(clusters: [
            .init(time: 0, blocks: [
                .init(track: 1, time: 0, frames: [bytes(0xa0, 8)], duration: 40, additions: [(4, t35), (nil, Data([9]))]),
                .init(track: 2, time: 0, frames: [bytes(0xb0, 4), bytes(0xb1, 4)], lacing: 2, duration: 20,
                      additions: [(4, Data([7]))]),
                .init(track: 1, time: 40, keyframe: false, frames: [bytes(0xa1, 8)]),
            ]),
        ])
        let all = try frames(try open(fixture))
        XCTAssertEqual(all.count, 4)
        XCTAssertEqual(all[0].additions, [MKVBlockAddition(id: 4, data: t35), MKVBlockAddition(id: 1, data: Data([9]))])
        XCTAssertEqual(try payload(try open(fixture), all[0]), bytes(0xa0, 8))
        XCTAssertEqual(all[1].additions, [MKVBlockAddition(id: 4, data: Data([7]))])
        XCTAssertEqual(all[2].additions, [])
        XCTAssertEqual(all[3].additions, [])
    }

    func testZlibIsRejectedForTheMediaExtensionReader() throws {
        var fixture = standardFixture()
        fixture.zlibSubtitles = true
        let tracks = fixture.tracks()
        let payload = tracks.dropFirst(4 + 8)
        let descriptors = try EBMLTrackParser().parseTracks(data: Data(payload))
        XCTAssertEqual(descriptors.map(\.trackNumber), [1, 2])
        let engine = try EBMLTrackParser(allowsZlibCompression: true).parseTracks(data: Data(payload))
        XCTAssertEqual(engine.map(\.isZlibCompressed), [false, false, true])
    }

    func testChaptersAndAttachments() throws {
        var fixture = standardFixture()
        fixture.chapters = [(7, 1_500_000_000, "Second"), (3, 0, "First")]
        fixture.attachments = [("font.ttf", "application/x-truetype-font", bytes(0xf0, 32))]
        let session = try open(fixture)
        XCTAssertEqual(session.chapters.map(\.title), ["First", "Second"])
        XCTAssertEqual(session.chapters.map(\.uid), [3, 7])
        XCTAssertEqual(session.attachments.first?.name, "font.ttf")
        XCTAssertEqual(session.attachments.first?.data, bytes(0xf0, 32))
    }

    func testAbortInterruptsReadsUntilCleared() throws {
        let session = try open(standardFixture())
        session.requestAbort()
        XCTAssertThrowsError(try session.nextFrame()) { error in
            guard case MKVDemuxError.interrupted = error else { return XCTFail("\(error)") }
        }
        session.clearAbort()
        XCTAssertEqual(try session.nextFrame()?.trackNumber, 1)
    }

    /// More, larger Clusters than the read windows hold, so headers after the first frame need a real read.
    private func largeClusterFixture(firstFrame: Int = 40_000) -> MatroskaFixture {
        MatroskaFixture(clusters: (0..<10).map {
            .init(time: UInt64($0) * 1000, blocks: [.init(track: 1, time: 0, frames: [bytes(7, $0 == 0 ? firstFrame : 40_000)])])
        }, includeCues: false)
    }

    func testAFailedReadThrowsInsteadOfEndingTheStream() throws {
        let session = try open(largeClusterFixture())
        XCTAssertNotNil(try session.nextFrame())
        let handle = try FileHandle(forWritingTo: try XCTUnwrap(urls.last))
        try handle.truncate(atOffset: 45_000)
        try handle.close()
        XCTAssertThrowsError(try frames(session)) { error in
            guard case MKVDemuxError.io = error else { return XCTFail("\(error)") }
        }
    }

    func testAnExpiredDeadlineThrowsInsteadOfEndingTheStream() throws {
        let session = try open(largeClusterFixture())
        XCTAssertNotNil(try session.nextFrame())
        session.setReadDeadline(seconds: 1e-9)
        XCTAssertThrowsError(try frames(session)) { error in
            guard case MKVDemuxError.interrupted = error else { return XCTFail("\(error)") }
        }
        session.setReadDeadline(seconds: 0)
        XCTAssertEqual(try frames(session).count, 9)
    }

    func testATimedOutRefinementLandsOnTheCueAndLeavesTheCuesUnjudged() throws {
        // Opening reads the first 16 MB, so a first frame past that leaves the other keyframes unseen.
        var fixture = largeClusterFixture(firstFrame: 17 << 20)
        fixture.includeCues = true
        fixture.cues = [(0, 1, 0)]
        let session = try open(fixture)
        session.setReadDeadline(seconds: 1e-9)
        XCTAssertEqual(try session.seek(toNanoseconds: 5_000_000_000, track: 1), 0)
        XCTAssertNil(session.cuesListEveryKeyframe[1])
        session.setReadDeadline(seconds: 0)
        XCTAssertEqual(try session.seek(toNanoseconds: 5_000_000_000, track: 1), 5_000_000_000)
    }

    func testAnInterruptedClusterScanIsNotCached() throws {
        let session = try open(largeClusterFixture())
        session.setReadDeadline(seconds: 1e-9)
        XCTAssertThrowsError(try session.cueIndex())
        session.setReadDeadline(seconds: 0)
        XCTAssertEqual(try session.cueIndex()[1]?.count, 10)
    }

    func testAnInterruptedSubtitleIndexIsReadAgain() throws {
        var fixture = largeClusterFixture()
        fixture.clusters[0].blocks.append(.init(track: 3, time: 5, frames: [Data("hello".utf8)], duration: 900))
        fixture.includeCues = true
        fixture.cuesAtEnd = false
        fixture.relativeCuePositions = true
        fixture.cues = [(5, 3, 0)]
        let session = try open(fixture)
        session.setReadDeadline(seconds: 1e-9)
        XCTAssertFalse(session.hasCuedBlocks(track: 3))
        session.setReadDeadline(seconds: 0)
        XCTAssertTrue(session.hasCuedBlocks(track: 3))
    }

    func testExtremeTimestampsSaturateInsteadOfTrapping() throws {
        for time in [UInt64(Int64.max) / 1_000_000, UInt64(Int64.max), .max] {
            var fixture = MatroskaFixture(clusters: [
                .init(time: 0, blocks: [.init(track: 1, time: -5, frames: [bytes(1, 4)])]),
                .init(time: time, blocks: [.init(track: 2, time: 32_767, frames: Array(repeating: bytes(2, 2), count: 4), lacing: 2)]),
            ])
            fixture.includeCues = false
            let session = try open(fixture)
            let all = try frames(session)
            XCTAssertEqual(all.count, 5)
            XCTAssertEqual(all.last?.timestampNanoseconds, MKVDemuxSession.timestampLimit)
            for target in [Int64.min, .max] { _ = try session.seek(toNanoseconds: target, track: 1) }
        }
    }

    func testTruncatedTailEndsTheStream() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("demux-\(UUID().uuidString).mkv")
        urls.append(url)
        // Keep the Cues reachable by placing them first, then cut into the last cluster.
        var fixture = standardFixture()
        fixture.cuesAtEnd = false
        let inline = fixture.build()
        try inline.prefix(inline.count - 15).write(to: url)
        let session = try MKVDemuxSession(url: url)
        let read = try frames(session)
        XCTAssertEqual(read.count, 7)
    }
}
