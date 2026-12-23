import CoreMedia
import MediaCore
import XCTest
@testable import MKV

extension ReaderTests {
    func testBufferedLRUMatchesReferenceAcrossRepeatedEviction() async throws {
        let base = ControlledMetadataSource(data: Data((0..<128).map { UInt8($0) }))
        let source = MKVBufferedByteSource(base: base, blockSize: 8, maximumBytes: 32)
        var random = SeededReaderRandom(seed: 8271), resident: [Int] = [], misses = 0
        for _ in 0..<256 {
            let block = random.next(16)
            if let index = resident.firstIndex(of: block) { resident.remove(at: index) }
            else { misses += 1 }
            resident.append(block)
            if resident.count > 4 { resident.removeFirst() }
            let data = try await source.readData(length: 8, from: Int64(block * 8))
            XCTAssertEqual(data, Data((block * 8..<(block * 8 + 8)).map { UInt8($0) }))
            XCTAssertEqual(base.requests().count, misses)
            XCTAssertLessThanOrEqual(source.storageState.bytes, 32)
        }
    }

    func testRawAnalysisDoesNotInventDecodeEvidence() {
        let raw = samples([0, 0.12, 0.04, 0.08])
        let analysis = MKVCursorSampleAnalysis(samples: raw)
        XCTAssertFalse(analysis.hasCanonicalTiming)
        XCTAssertEqual(analysis.decodeTimelineByDecodeIndex, raw.map(\.pts))
        XCTAssertFalse(analysis.navigationEvidence.provesTraversal(from: 0, to: 3))
    }

    func testHEVCConfigurationReadsStaticSEIAfterUnknownMessageAndStopsOnEmptyMessage() async throws {
        let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: "hevc-closed", withExtension: "mkv"))
        let file = try Data(contentsOf: url)
        let source = SparseByteSource(length: Int64(file.count), segments: [(0, file)])
        let header = try await MKVUnifiedIndexer().load(byteSource: source, context: .init(intent: .header))
        let track = try XCTUnwrap(header.tracks.first { $0.type == .video })
        let original = try XCTUnwrap(track.effectiveExtradata ?? track.extradata)
        let resolver = BitstreamVideoMetadataResolver()
        let baseline = try await resolver.resolve(codecID: track.codec, codecPrivate: original,
            samples: [], byteSource: source, containerFallback: nil)

        for hasEmptyMessage in [false, true] {
            var nal = Data([0x4E, 1, 128, 1, 0x42])
            if hasEmptyMessage { nal.append(contentsOf: [5, 0]) }
            nal.append(contentsOf: [144, 4, 0x03, 0xE8, 0x01, 0x90, 0x80])
            var config = original
            config[22] += 1
            config.append(contentsOf: [39, 0, 1, 0, UInt8(nal.count)])
            config.append(nal)

            let resolved = try await resolver.resolve(codecID: track.codec, codecPrivate: config,
                samples: [], byteSource: source, containerFallback: nil)
            if hasEmptyMessage {
                XCTAssertEqual(resolved.metadata.contentLight, baseline.metadata.contentLight)
            } else {
                XCTAssertEqual(resolved.metadata.contentLight?.maxCLL, 1000)
                XCTAssertEqual(resolved.metadata.contentLight?.maxFALL, 400)
            }
        }
    }

    func testMetadataHydrationAgreesForAnnexBAndLengthPrefixedPacketsWithLargeSlices() async throws {
        for (fixture, hevc) in [("avc-open", false), ("hevc-closed", true)] {
            let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: fixture, withExtension: "mkv"))
            let file = try Data(contentsOf: url)
            let source = SparseByteSource(length: Int64(file.count), segments: [(0, file)])
            let header = try await MKVUnifiedIndexer().load(byteSource: source, context: .init(intent: .header))
            let track = try XCTUnwrap(header.tracks.first { $0.type == .video })
            let config = try XCTUnwrap(track.effectiveExtradata ?? track.extradata)
            var nals: [Data] = []
            var preservedArrays = Data(), preservedArrayCount: UInt8 = 0
            var offset = hevc ? 23 : 6
            func readNAL() -> Data {
                let length = Int(config[offset]) << 8 | Int(config[offset + 1])
                offset += 2
                defer { offset += length }
                return config.subdata(in: offset..<(offset + length))
            }
            if hevc {
                for _ in 0..<Int(config[22]) {
                    let arrayStart = offset
                    let type = config[offset] & 0x3F
                    let count = Int(config[offset + 1]) << 8 | Int(config[offset + 2])
                    offset += 3
                    for _ in 0..<count {
                        let nal = readNAL()
                        if [32, 33, 34].contains(type) { nals.append(nal) }
                    }
                    if ![32, 33, 34].contains(type) {
                        preservedArrays.append(config.subdata(in: arrayStart..<offset))
                        preservedArrayCount += 1
                    }
                }
            } else {
                for _ in 0..<Int(config[5] & 0x1F) { nals.append(readNAL()) }
                let count = Int(config[offset]); offset += 1
                for _ in 0..<count { nals.append(readNAL()) }
            }
            var empty = Data(config.prefix(hevc ? 23 : 6))
            if hevc {
                empty[22] = preservedArrayCount; empty[21] = (empty[21] & 0xFC) | 3
                empty.append(preservedArrays)
            }
            else { empty[4] = (empty[4] & 0xFC) | 3; empty[5] = 0xE0; empty.append(0) }
            let resolver = BitstreamVideoMetadataResolver()
            let expected = try await resolver.resolve(codecID: track.codec, codecPrivate: config,
                samples: [], byteSource: source, containerFallback: nil)
            var lengthPrefixedConfig: Data?
            let slice = Data([hevc ? 0x26 : 0x65, 1]) + Data(repeating: 0x55, count: 256 * 1024)
            for annexB in [false, true] {
                var packet = Data()
                for (index, nal) in ([slice] + nals).enumerated() {
                    if annexB { packet.append(contentsOf: index % 2 == 0 ? [0, 0, 1] : [0, 0, 0, 1]) }
                    else {
                        let length = UInt32(nal.count)
                        packet.append(contentsOf: [UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
                            UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)])
                    }
                    packet.append(nal)
                }
                let packets = SparseByteSource(length: Int64(packet.count), segments: [(0, packet)])
                let sample = MKVSampleModel(pts: 0, dts: nil, duration: 0.04, offset: 0, size: packet.count, keyframe: true)
                let hydrated = try await resolver.resolve(codecID: track.codec, codecPrivate: empty,
                    samples: [sample], byteSource: packets, containerFallback: nil)
                if let lengthPrefixedConfig { XCTAssertEqual(hydrated.hydratedCodecPrivate, lengthPrefixedConfig) }
                else { lengthPrefixedConfig = hydrated.hydratedCodecPrivate }
                XCTAssertEqual(hydrated.metadata.profileIDC, expected.metadata.profileIDC)
                XCTAssertEqual(hydrated.metadata.codedWidth, expected.metadata.codedWidth)
                XCTAssertEqual(hydrated.metadata.codedHeight, expected.metadata.codedHeight)
                XCTAssertEqual(hydrated.foundVPS, expected.foundVPS)
                XCTAssertEqual(hydrated.foundSPS, expected.foundSPS)
                XCTAssertEqual(hydrated.foundPPS, expected.foundPPS)
                XCTAssertEqual(hydrated.packetsScanned, 1)
            }
        }
    }

    func testWindowFloorSelectionMatchesSortedReferenceWithDuplicateAndReorderedPTS() {
        var records = samples((0..<2200).map { Double(($0 * 71) % 97) * 0.04 })
        for index in records.indices { records[index].dts = Double(index) * 0.01 }
        var window = MKVSampleWindow()
        window.update(with: records, maxSamples: records.count)
        for timeline in [MKVSampleCoverageTimeline.decode, .presentation] {
            func time(_ index: Int) -> Double { timeline == .decode ? records[index].dts! : records[index].pts }
            let order = records.indices.sorted { time($0) == time($1) ? records[$0].offset < records[$1].offset : time($0) < time($1) }
            for target in [-1.0, 0, 0.04, 0.05, 1, 3.84, 100] {
                let expected = order.last { time($0) <= target } ?? order.first
                XCTAssertEqual(window.bestAnchorIndex(around: target, timeline: timeline), expected)
            }
        }
    }

    func testCachedSingleBlockSubrangeHasZeroBasedIndicesAndParses() async throws {
        let bytes = Data([0, 0, 0x81, 0x82, 0x12, 0x34, 0, 0])
        let base = SparseByteSource(length: Int64(bytes.count), segments: [(0, bytes)])
        let source = MKVBufferedByteSource(base: base, blockSize: 8, maximumBytes: 8)
        func read(_ length: Int, at offset: Int64) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                source.read(length: length, from: offset) { data, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: data!) }
                }
            }
        }
        _ = try await read(8, at: 0)
        let cached = try await read(4, at: 2)
        XCTAssertEqual(cached.startIndex, 0)
        var parser = EBMLDataReader(data: cached)
        XCTAssertEqual(try parser.readVINT().rawID, 0x81)
        XCTAssertEqual(try parser.readVINT().value, 2)
        XCTAssertEqual(try parser.readUInt(size: 2), 0x1234)
        XCTAssertEqual(base.bytesRead, 8)
    }

    func testTrackBuilderClonesShareConfigurationButKeepSamplesAndChangesIndependent() {
        let builder = TrackBuilder(index: 0, type: .video, codec: "V_MPEG2", languageTag: "en", title: "Video",
            width: 1920, height: 1080, extradata: nil, dolbyVisionConfigurationData: nil, fourcc: nil,
            timescale: 1_000_000_000, nominalFPS: 25, frameDuration: 40_000_000, sampleRate: nil,
            channels: nil, audioBitDepth: nil, samplesPerFrame: nil, codecDelaySeconds: nil,
            seekPreRollSeconds: nil, isEnabledTrack: true, isDefaultTrack: true,
            containerVideoMetadata: nil)
        builder.samples = samples([0, 0.04])
        XCTAssertEqual(builder.build().maxReorderFrames, 2)
        let clone = builder.structuralClone()
        XCTAssertTrue(clone.samples.isEmpty)
        XCTAssertEqual(clone.build().maxReorderFrames, 2)
        clone.codec = "V_VP9"; clone.width = 640
        XCTAssertEqual(clone.build().maxReorderFrames, 0)
        XCTAssertEqual(builder.build().maxReorderFrames, 2)
        XCTAssertEqual(builder.build().width, 1920)
        XCTAssertEqual(builder.build().samples.count, 2)
        XCTAssertEqual(clone.build().metadata.language, "en")
    }

    func testInvalidTimingConversionIsRepresentableAndRejectedBeforeResolution() throws {
        for value in [Double.nan, .infinity, -.infinity, Double.greatestFiniteMagnitude, 1e20, -1e20] {
            for field in 0..<3 {
                var raw = samples([0, 0.04, 0.08])
                switch field {
                case 0: raw[1].pts = value; XCTAssertFalse(raw[1].pts.isFinite)
                case 1: raw[1].dts = value; XCTAssertNotNil(raw[1].dts); XCTAssertFalse(raw[1].dts!.isFinite)
                default: raw[1].duration = value; XCTAssertNotNil(raw[1].duration); XCTAssertFalse(raw[1].duration!.isFinite)
                }
                for depth in [0, 2] {
                    XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: depth), atEnd: true))
                }
            }
        }
        var sample = samples([-2])[0]
        XCTAssertEqual(sample.pts, -2)
        sample.duration = .nan; sample.duration = nil
        XCTAssertNil(sample.duration)
        sample.dts = .infinity; sample.dts = -2
        XCTAssertEqual(sample.dts, -2)
        XCTAssertTrue(sample.keyframe)
        var overflowTrack = model([], depth: 0)
        overflowTrack.codecDelay = 9e9
        let overflow = [MKVSampleModel(pts: -9e9, dts: nil, duration: 0.04, offset: 100, size: 10, keyframe: true)]
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: overflow, model: overflowTrack, atEnd: true))
    }

    func testCanonicalAudioCodecDelayAndPacketDurationsPreserveAuthoredTiming() throws {
        let raw = [
            MKVSampleModel(pts: 0.019, dts: nil, duration: 1024.0 / 48000, offset: 100, size: 10, keyframe: true),
            MKVSampleModel(pts: 0.040, dts: nil, duration: 1024.0 / 48000, offset: 200, size: 10, keyframe: true),
            MKVSampleModel(pts: 2.0, dts: nil, duration: 512.0 / 48000, offset: 300, size: 10, keyframe: true)
        ]
        var track = model(raw, depth: 0, type: .audio)
        track.codec = "A_AAC"; track.frameDuration = nil
        track.codecDelay = 0.025; track.sampleRate = 48000; track.samplesPerFrame = 1024
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true)
        // CodecDelay is subtracted and Core Media's 2112-sample AAC priming given back.
        XCTAssertEqual(canonical.map(\.pts), [0.038, 0.059, 2.019])
        XCTAssertEqual(canonical.map(\.duration), raw.map(\.duration))
        for start in raw.indices {
            let partial = try MKVCanonicalTimelineStore.resolve(samples: Array(raw[start...]), model: track, atEnd: true)
            XCTAssertEqual(partial, Array(canonical[start...]))
        }
    }

    func testRoundedAACCursorUsesDecodeIntervalAcrossSlicedViews() throws {
        var raw = samples([0, 0.021, 0.043, 0.064])
        for index in raw.indices { raw[index].duration = 1024.0 / 48_000 }
        var track = model(raw, depth: 0, type: .audio)
        track.codec = "A_AAC"
        track.frameDuration = nil
        track.sampleRate = 48_000
        track.samplesPerFrame = 1024
        let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        let partial = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: false, atHead: true)
        XCTAssertEqual(partial, Array(full.dropLast()))
        XCTAssertEqual(full.map(\.duration), raw.map(\.duration))
        var conflicting = full
        conflicting[1].dts = 0.020
        XCTAssertFalse(MKVCursorNavigationEvidence(samples: conflicting).provesTraversal(from: 0, to: 1))
        let reader = MKVTrackReader(trackModel: track, revision: 1)
        for (index, record) in full.enumerated() {
            let current = cursor(reader, samples: [record])
            let expected = index < full.count - 1 ? full[index + 1].dts! - record.dts! : record.duration!
            XCTAssertEqual(current.currentSampleDuration.seconds, expected, accuracy: 1e-9)
        }
    }

    func testResidentAndStreamingClusterParsingAgreeAndCancelBeforeReading() async throws {
        func element(_ id: [UInt8], _ payload: Data) -> Data {
            precondition(payload.count < 127)
            return Data(id) + Data([UInt8(payload.count) | 0x80]) + payload
        }
        let payload = element([0xE7], Data([0]))
            + element([0xA3], Data([0x81, 0, 0, 0x80, 11]))
            + element([0xA3], Data([0x81, 0, 40, 0x80, 22]))
        let cluster = element([0x1F, 0x43, 0xB6, 0x75], payload)
        let source = SparseByteSource(length: Int64(cluster.count), segments: [(0, cluster)])
        let descriptor = ClusterDescriptor(elementOffset: 0, payloadOffset: 5, payloadSize: payload.count)
        let token = IndexingCancellationToken()
        let context = EBMLSampleExecutionContext(timecodeScale: 1_000_000,
            trackInfo: [1: .init(type: .audio, isAAC: false, frameDuration: 40_000_000,
                                sampleRate: nil, samplesPerFrame: nil, codec: "A_PCM/INT/LIT")],
            streamingBufferSize: 16_384,
            indexingContext: .init(intent: .canonicalRangeProbe(0..<source.fileLength, trackIndex: 0), cancellationToken: token),
            clusterMetadataCache: EBMLClusterMetadataCache())
        let streamed = try await EBMLClusterExecutor(execution: context).parseClusterDescriptor(descriptor, byteSource: source)
        let reader = EBMLReader(byteSource: source)
        reader.seek(to: descriptor.payloadOffset)
        var buffered: [Int: [MKVSampleModel]] = [:]
        try await EBMLClusterExecutor(execution: context).parseBufferedCluster(reader: reader, size: payload.count) {
            buffered[$0, default: []].append($1)
        }
        var unknown: [Int: [MKVSampleModel]] = [:]
        let end = try await EBMLClusterExecutor(execution: context).parseUnknownSizedClusterStreaming(
            clusterDataStart: descriptor.payloadOffset, byteSource: source) {
                unknown[$0, default: []].append($1)
            }
        XCTAssertEqual(buffered[1], streamed[1])
        XCTAssertEqual(unknown[1], streamed[1])
        XCTAssertEqual(end, source.fileLength)
        XCTAssertEqual(streamed[1]?.map(\.pts), [0, 0.04])
        XCTAssertEqual(streamed[1]?.map(\.offset), [14, 21])
        token.cancel()
        let before = source.bytesRead
        do {
            _ = try await EBMLClusterExecutor(execution: context).parseClusterDescriptor(descriptor, byteSource: source)
            XCTFail("A cache hit must still observe cancellation")
        } catch { }
        XCTAssertEqual(source.bytesRead, before)
    }

    func testGeneratedTimingPartitionsAndOperationProgress() throws {
        for seed: UInt64 in [1, 123, 456, 0xC0FFEE, 0xDEADBEEF, 0x5EED] {
            var random = SeededReaderRandom(seed: seed)
            var raw: [MKVSampleModel] = []
            var boundaries = [0]
            var pts = 0.0, offset: Int64 = 100
            for _ in 0..<18 {
                let length = 3 + random.next(35)
                var slots: [Double] = []
                let irregular = seed % 2 == 1
                for _ in 0..<length {
                    slots.append((pts * 1000).rounded() / 1000)
                    pts += irregular ? (slots.count % 2 == 0 ? 0.03 : 0.05) : 0.04
                }
                // Reorder adjacent pictures within the independently known depth.
                for i in stride(from: 1, to: slots.count - 1, by: 2) where random.next(2) == 0 {
                    slots.swapAt(i, i + 1)
                }
                for i in slots.indices {
                    let bytes = 10 + random.next(1_000_000)
                    raw.append(.init(pts: slots[i], dts: nil, duration: 0.04, offset: offset,
                                     size: bytes, keyframe: i == 0))
                    offset += Int64(bytes) + 32
                }
                boundaries.append(raw.count)
            }
            let baseline = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw), atEnd: true, atHead: true)
            let byOffset = Dictionary(uniqueKeysWithValues: baseline.map { ($0.offset, $0) })
            var queries = Array(2..<16)
            for i in queries.indices { queries.swapAt(i, random.next(queries.count)) }
            for unit in queries {
                let lower = boundaries[unit - 2], upper = boundaries[unit + 2]
                let page = try MKVCanonicalTimelineStore.resolve(samples: Array(raw[lower..<upper]),
                    model: model(raw), atEnd: false, atHead: lower == 0)
                XCTAssertFalse(page.isEmpty, "seed=\(seed) unit=\(unit)")
                for sample in page { XCTAssertEqual(sample, byOffset[sample.offset], "seed=\(seed) offset=\(sample.offset)") }
                let view = MKVCursorSnapshotBuilder.makeSnapshot(samples: page, revision: unit)
                for timeline: MKVSampleCoverageTimeline in [.decode, .presentation] {
                    let ordered = timeline == .decode ? page : page.sorted { $0.pts < $1.pts }
                    for direction: SeekContinuationDirection in [.backward, .forward] {
                        for position in [0, ordered.count / 2, ordered.count - 1] {
                            let anchor = ordered[position]
                            let request = SeekRequest(trackIndex: 0, timeline: timeline, targetSeconds: anchor.pts,
                                snapshotAnchorSeconds: anchor.pts, forceReload: false,
                                continuationDirection: direction, anchorOffset: anchor.offset,
                                remainingCount: direction == .forward ? Int64.max : Int64.min)
                            let outcome = SeekOperationEvaluator().evaluate(request: request, snapshot: view,
                                reorderDepth: 2, loadedRange: page.first!.offset..<page.last!.offset)
                            if case .satisfied(let proof) = outcome {
                                // Independent oracle: drop two uncertain presentation edge positions, then require a distinct reachable rank.
                                let first = timeline == .presentation ? 2 : 0
                                let last = timeline == .presentation ? ordered.count - 3 : ordered.count - 1
                                XCTAssertTrue(position >= first && position <= last && (direction == .forward ? position < last : position > first), "seed=\(seed) unit=\(unit) timeline=\(timeline) direction=\(direction) position=\(position) count=\(ordered.count) bounds=\(first)...\(last) anchor=\(anchor.offset) pts=\(anchor.pts)")
                                XCTAssertEqual(proof.snapshot.samples, page)
                                XCTAssertEqual(proof.request.remainingCount, request.remainingCount)
                            }
                        }
                    }
                }
            }
        }
    }

    func testGeneratedVariableGOPRepairWithCueLayoutsAndBothDirections() async throws {
        let mib: Int64 = 1024 * 1024
        for seed: UInt64 in [123, 456] {
            var random = SeededReaderRandom(seed: seed)
            var raw = samples((0..<2100).map { 70 + Double($0) / 30 })
            var offset = 70 * mib
            var nextSync = 0
            for i in raw.indices {
                raw[i].offset = offset; raw[i].size = 12_000 + random.next(48_000)
                offset += Int64(raw[i].size) + 32
                raw[i].duration = nil
                raw[i].keyframe = i == nextSync
                if i == nextSync { nextSync += 120 + random.next(241) }
            }
            var track = model(raw); track.codec = "V_MPEG2"; track.frameDuration = nil
            let provider = LongGOPChunkProvider(model: track)
            let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
            let anchor = canonical[canonical.count / 2]
            for cueMode in 0..<4 {
                let cues: [SeekMap.Anchor] = cueMode == 0 ? [] : stride(from: 70, through: 140, by: cueMode == 1 ? 20 : 1).map { second in
                    .init(timeSeconds: Double(second), clusterOffset: Int64(second + (cueMode == 3 ? 120 : 0)) * mib, isKeyframeAligned: true)
                }
                let map = SeekMap(fileLength: 512 * mib, durationSeconds: 512,
                    anchorsByTrack: cues.isEmpty ? [:] : [0: cues, -1: cues],
                    statsByTrack: [0: .init(medianStepSeconds: 1 / 30, p95StepSeconds: 1 / 30,
                    estimatedGOPSeconds: 10, maxReorderFrames: 2)], revision: 1)
                for timeline: MKVSampleCoverageTimeline in [.presentation, .decode] {
                    for direction: SeekContinuationDirection in [.backward, .forward] {
                        let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
                        let time = timeline == .presentation ? anchor.pts : anchor.dts!
                        let result = try await session.expand(.init(trackIndex: 0, timeline: timeline, targetSeconds: time,
                            snapshotAnchorSeconds: time, forceReload: false,
                            continuationDirection: direction, anchorOffset: anchor.offset))
                        XCTAssertTrue(result.snapshot.samples.contains { $0.offset == anchor.offset }, "seed=\(seed) cues=\(cueMode)")
                        XCTAssertLessThanOrEqual(result.loadedRanges.reduce(Int64(0)) { $0 + $1.upperBound - $1.lowerBound }, 256 * mib)
                        for sample in result.snapshot.samples {
                            XCTAssertEqual(sample, canonical.first { $0.offset == sample.offset }, "seed=\(seed)")
                        }
                        let cached = try await session.expand(result.operationProof.request)
                        XCTAssertEqual(cached.attempts, 0)
                        XCTAssertEqual(cached.snapshot.samples, result.snapshot.samples)
                    }
                }
            }
        }
    }

    func testGeneratedCopiedCursorMovementAcrossPartialViews() async throws {
        for seed: UInt64 in [123, 456, 0x5EED] {
            var random = SeededReaderRandom(seed: seed)
            var raw = samples((0..<400).map { Double($0) * 0.04 })
            for i in raw.indices { raw[i].keyframe = i % 20 == 0 }
            for i in stride(from: 1, to: raw.count - 1, by: 4) { let time = raw[i].pts; raw[i].pts = raw[i + 1].pts; raw[i + 1].pts = time }
            let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw), atEnd: true, atHead: true)
            let track = MKVTrackReader(trackModel: model(raw), revision: 1)
            let map = SeekMap(fileLength: 1_000_000, durationSeconds: 16,
                anchorsByTrack: [0: [.init(timeSeconds: 0, clusterOffset: 0, isKeyframeAligned: true)]],
                statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 1, maxReorderFrames: 2)], revision: 1)
            for presentation in [false, true] {
                let provider = PagedChunkProvider(samples: all)
                let session = MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0,
                    fileLength: map.fileLength, chunkProvider: provider), trackIndex: 0)
                let original = MKVSampleCursor(trackReader: track, startIndex: 0, cursorSession: session,
                    initialCache: MKVCursorSnapshotBuilder.makeSnapshot(samples: Array(all.prefix(12)), revision: 1, reachesTrackHead: true))
                let copy = try XCTUnwrap(original.copy() as? MKVSampleCursor)
                let cursors = [original, copy]
                var positions = [0, 0]
                let ordered = presentation ? all.sorted { $0.pts < $1.pts } : all
                for _ in 0..<40 {
                    let selected = random.next(2), requested = random.next(241) - 120
                    let destination = min(all.count - 1, max(0, positions[selected] + requested))
                    let movement = await step(cursors[selected], count: Int64(requested), presentation: presentation)
                    XCTAssertNil(movement.1, "seed=\(seed) presentation=\(presentation)")
                    XCTAssertEqual(movement.0, Int64(destination - positions[selected]), "seed=\(seed)")
                    positions[selected] = destination
                    for i in cursors.indices {
                        XCTAssertEqual(cursors[i].presentationTimeStamp.seconds, ordered[positions[i]].pts,
                                       accuracy: 2e-9, "seed=\(seed) copy=\(i)")
                    }
                }
                XCTAssertTrue(provider.requests().allSatisfy { $0.anchorOffset != nil && $0.operationID != nil })
            }
        }
    }

    func testCompletedClusterReuseAcrossIndependentProviders() async throws {
        let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: "avc-open", withExtension: "mkv"))
        let data = try Data(contentsOf: url)
        let source = SparseByteSource(length: Int64(data.count), segments: [(0, data)])
        let header = MKVUnifiedIndexer()
        _ = try await header.load(byteSource: source, context: .init(intent: .header))
        let state = try XCTUnwrap(header.exportReusableState(for: source))
        let range: Range<Int64> = 0..<source.fileLength
        func probe(_ token: IndexingCancellationToken = IndexingCancellationToken()) async throws -> MKVIndexSnapshot {
            let provider = MKVUnifiedIndexer(); provider.importReusableState(state)
            return try await provider.load(byteSource: source, context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0), cancellationToken: token))
        }
        let start = source.bytesRead
        let first = try await probe()
        let parsedBytes = source.bytesRead - start
        let beforeReuse = source.bytesRead
        let reused = try await probe()
        XCTAssertLessThan(source.bytesRead - beforeReuse, parsedBytes)
        XCTAssertEqual(first.tracks[0].samples, reused.tracks[0].samples)
        XCTAssertEqual(first.parsedCoverage?.range, reused.parsedCoverage?.range)
        let coldSource = SparseByteSource(length: source.fileLength, segments: [(0, data)])
        let coldProvider = MKVUnifiedIndexer()
        _ = try await coldProvider.load(byteSource: coldSource, context: .init(intent: .header))
        let cold = try await coldProvider.load(byteSource: coldSource, context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
        let a = try MKVCanonicalTimelineStore.prepare(reused, trackIndex: 0)
        let b = try MKVCanonicalTimelineStore.prepare(cold, trackIndex: 0)
        XCTAssertEqual(a.chunk.tracks[0].samples, b.chunk.tracks[0].samples)
        let cancelled = IndexingCancellationToken(); cancelled.cancel()
        do { _ = try await probe(cancelled); XCTFail("Cache hits must respect cancellation") } catch { }
    }

    func testClusterMetadataCacheKeyIsolationEvictionAndValueCopies() throws {
        let cache = EBMLClusterMetadataCache(maximumBytes: 4096, maximumEntries: 1)
        let track = EBMLClusterMetadataCache.Track(number: 1, type: "video", isAAC: false,
            frameDuration: 40_000_000, sampleRate: nil, samplesPerFrame: nil)
        let descriptor = ClusterDescriptor(elementOffset: 0, payloadOffset: 10, payloadSize: 100)
        func key(scale: UInt64 = 1_000_000, tracks: [EBMLClusterMetadataCache.Track]? = nil,
                 length: Int64 = 1000, descriptor override: ClusterDescriptor? = nil) -> EBMLClusterMetadataCache.Key {
            .init(fileName: "test", fileLength: length, descriptor: override ?? descriptor, timecodeScale: scale, tracks: tracks ?? [track])
        }
        cache.insert([1: samples([0, 0.04])], for: key())
        XCTAssertEqual(cache.descriptor(fileName: "test", fileLength: 1000, at: 0), descriptor)
        XCTAssertNil(cache.descriptor(fileName: "other", fileLength: 1000, at: 0))
        XCTAssertNil(cache.descriptor(fileName: "test", fileLength: 2000, at: 0))
        XCTAssertNil(cache.descriptor(fileName: "test", fileLength: 1000, at: 1))
        var copy = try XCTUnwrap(cache.records(for: key()))
        copy[1]![0].pts = 100
        XCTAssertEqual(cache.records(for: key())?[1]?[0].pts, 0)
        XCTAssertNil(cache.records(for: key(scale: 1)))
        XCTAssertNil(cache.records(for: key(tracks: [])))
        XCTAssertNil(cache.records(for: key(length: 2000)))
        XCTAssertNil(cache.records(for: key(descriptor: .init(elementOffset: 0, payloadOffset: 10, payloadSize: 101))))
        let changedTrack = EBMLClusterMetadataCache.Track(number: 1, type: "video", isAAC: false,
            frameDuration: 20_000_000, sampleRate: nil, samplesPerFrame: nil)
        XCTAssertNil(cache.records(for: key(tracks: [changedTrack])))
        var changedCodec = track; changedCodec.codec = "A_EAC3"
        XCTAssertNil(cache.records(for: key(tracks: [changedCodec])))
        cache.insert([1: samples([1, 1.04])], for: key(scale: 1))
        XCTAssertNil(cache.records(for: key()))
        XCTAssertNotNil(cache.records(for: key(scale: 1)))
        cache.insert([1: samples(Array(repeating: 0, count: 1000))], for: key())
        XCTAssertNil(cache.records(for: key())) // An oversized cluster is not retained.
        XCTAssertNotNil(cache.records(for: key(scale: 1)))
        let next = ClusterDescriptor(elementOffset: 200, payloadOffset: 210, payloadSize: 100)
        cache.insert([1: samples([2])], for: key(descriptor: next))
        XCTAssertNil(cache.descriptor(fileName: "test", fileLength: 1000, at: 0))
        XCTAssertEqual(cache.descriptor(fileName: "test", fileLength: 1000, at: 200), next)

        let conflicting = EBMLClusterMetadataCache(maximumBytes: 4096, maximumEntries: 2)
        conflicting.insert([1: samples([0])], for: key())
        conflicting.insert([1: samples([0])], for: key(descriptor: .init(elementOffset: 0, payloadOffset: 10, payloadSize: 101)))
        XCTAssertNil(conflicting.descriptor(fileName: "test", fileLength: 1000, at: 0))
        conflicting.insert([1: samples([2])], for: key(descriptor: next))
        XCTAssertEqual(conflicting.descriptor(fileName: "test", fileLength: 1000, at: 0)?.payloadSize, 101)

    }

    func testCrossTrackClusterMetadataCacheReuse() async throws {
        func bytes(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        func size(_ value: Int) -> Data { bytes(UInt64(value) | (UInt64(1) << 56), 8) }
        func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + size(payload.count) + payload }

        let ebml = element([0x1a, 0x45, 0xdf, 0xa3], element([0x42, 0x82], Data("matroska".utf8)))
        let info = element([0x15, 0x49, 0xa9, 0x66], element([0x2a, 0xd7, 0xb1], bytes(1_000_000, 4)))
        let videoTrack = element([0xd7], Data([1])) + element([0x83], Data([1]))
            + element([0x86], Data("V_MPEG4/ISO/AVC".utf8)) + element([0x23, 0xe3, 0x83], bytes(40_000_000, 8))
        let audioTrack = element([0xd7], Data([2])) + element([0x83], Data([2]))
            + element([0x86], Data("A_AC3".utf8)) + element([0x23, 0xe3, 0x83], bytes(32_000_000, 8))
        let tracks = element([0x16, 0x54, 0xae, 0x6b], element([0xae], videoTrack) + element([0xae], audioTrack))

        let videoFrame = Data([0x81, 0, 0, 0x80]) + Data(repeating: 0x11, count: 64 * 1024)
        let audioFrame = Data([0x82, 0, 0, 0x80]) + Data(repeating: 0x22, count: 64 * 1024)
        let clusterPayload = element([0xe7], Data([0])) + element([0xa3], videoFrame) + element([0xa3], audioFrame)
        let cluster = element([0x1f, 0x43, 0xb6, 0x75], clusterPayload)
        let segment = element([0x18, 0x53, 0x80, 0x67], info + tracks + cluster)
        let fileData = ebml + segment

        let source = SparseByteSource(length: Int64(fileData.count), segments: [(0, fileData)])
        let header = MKVUnifiedIndexer()
        _ = try await header.load(byteSource: source, context: .init(intent: .header))
        let state = try XCTUnwrap(header.exportReusableState(for: source))

        let range: Range<Int64> = 0..<source.fileLength
        func probe(trackIndex: Int) async throws -> MKVIndexSnapshot {
            let provider = MKVUnifiedIndexer()
            provider.importReusableState(state)
            return try await provider.load(
                byteSource: source,
                context: .init(intent: .canonicalRangeProbe(range, trackIndex: trackIndex))
            )
        }

        let beforeTrack0 = source.bytesRead
        let track0Snapshot = try await probe(trackIndex: 0)
        let track0Bytes = source.bytesRead - beforeTrack0

        let beforeTrack1 = source.bytesRead
        let track1Snapshot = try await probe(trackIndex: 1)
        let track1Bytes = source.bytesRead - beforeTrack1

        XCTAssertEqual(track0Snapshot.tracks[0].samples.count, 1)
        XCTAssertTrue(track0Snapshot.tracks[1].samples.isEmpty)
        XCTAssertTrue(track1Snapshot.tracks[0].samples.isEmpty)
        XCTAssertEqual(track1Snapshot.tracks[1].samples.count, 1)
        XCTAssertGreaterThan(track0Bytes, track1Bytes)
        XCTAssertLessThanOrEqual(track1Bytes, 8192)
    }

    func testInFlightClusterParseCoalescingAndCancellationIsolation() async throws {
        final class GatedClusterByteSource: MKVByteSource, @unchecked Sendable {
            let fileName = "gated.mkv"
            let fileLength: Int64
            private let payload: Data
            private let lock = NSLock()
            private var reads = 0
            private var gateContinuations: [CheckedContinuation<Void, Never>] = []
            private var arrivalContinuations: [CheckedContinuation<Void, Never>] = []
            private var gateOpen = false

            var readCount: Int { lock.lock(); defer { lock.unlock() }; return reads }

            init(payload: Data) {
                self.payload = payload
                self.fileLength = Int64(payload.count)
            }

            func resetGate(open: Bool = false) {
                lock.lock()
                gateOpen = open
                let pending = gateContinuations
                gateContinuations.removeAll()
                lock.unlock()
                for c in pending { c.resume() }
            }

            func waitForRead() async {
                let alreadyRead: Bool = {
                    lock.lock(); defer { lock.unlock() }
                    return reads > 0
                }()
                if alreadyRead { return }
                await withCheckedContinuation { continuation in
                    lock.lock()
                    if reads > 0 {
                        lock.unlock()
                        continuation.resume()
                    } else {
                        arrivalContinuations.append(continuation)
                        lock.unlock()
                    }
                }
            }

            func openGate() {
                resetGate(open: true)
            }

            func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
                let count = Int(min(Int64(length), max(0, fileLength - offset)))
                let slice = Data(payload[Int(offset)..<(Int(offset) + count)])
                Task {
                    await self.awaitGate()
                    completionHandler(slice, nil)
                }
            }

            private func awaitGate() async {
                let (arrivals, shouldWait): ([CheckedContinuation<Void, Never>], Bool) = {
                    lock.lock(); defer { lock.unlock() }
                    reads += 1
                    let pending = arrivalContinuations
                    arrivalContinuations.removeAll()
                    return (pending, !gateOpen)
                }()
                for a in arrivals { a.resume() }
                if shouldWait {
                    await withCheckedContinuation { continuation in
                        lock.lock()
                        if gateOpen {
                            lock.unlock()
                            continuation.resume()
                        } else {
                            gateContinuations.append(continuation)
                            lock.unlock()
                        }
                    }
                }
            }
        }

        func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + Data([UInt8(payload.count) | 0x80]) + payload }
        let block = Data([0x81, 0, 0, 0x80, 1, 2, 3, 4])
        let payload = element([0xe7], Data([0])) + element([0xa3], block)
        let descriptor = ClusterDescriptor(elementOffset: 0, payloadOffset: 0, payloadSize: payload.count)
        let trackInfo: [Int: EBMLClusterTrackInfo] = [
            1: .init(type: .video, isAAC: false, frameDuration: 40_000_000, sampleRate: nil, samplesPerFrame: nil, codec: "V_MPEG4/ISO/AVC")
        ]

        // 1. Concurrent callers coalesce onto a single underlying read.
        do {
            let source = GatedClusterByteSource(payload: payload)
            let cache = EBMLClusterMetadataCache()
            let exec = EBMLClusterExecutor(execution: .init(
                timecodeScale: 1_000_000, trackInfo: trackInfo, streamingBufferSize: 16384,
                indexingContext: nil, clusterMetadataCache: cache))
            let first = Task { try await exec.parseClusterDescriptor(descriptor, byteSource: source) }
            await source.waitForRead()
            let second = Task { try await exec.parseClusterDescriptor(descriptor, byteSource: source) }
            try await Task.sleep(nanoseconds: 20_000_000)
            source.openGate()
            let r1 = try await first.value
            let r2 = try await second.value
            XCTAssertEqual(source.readCount, 1)
            XCTAssertEqual(r1[1], r2[1])
            XCTAssertEqual(r1[1]?.count, 1)
        }

        // 2. Owner cancellation wakes the waiter, which retries as owner and succeeds.
        do {
            let source = GatedClusterByteSource(payload: payload)
            let cache = EBMLClusterMetadataCache()
            let ownerToken = IndexingCancellationToken()
            let ownerExec = EBMLClusterExecutor(execution: .init(
                timecodeScale: 1_000_000, trackInfo: trackInfo, streamingBufferSize: 16384,
                indexingContext: .init(intent: .header, cancellationToken: ownerToken), clusterMetadataCache: cache))
            let waiterExec = EBMLClusterExecutor(execution: .init(
                timecodeScale: 1_000_000, trackInfo: trackInfo, streamingBufferSize: 16384,
                indexingContext: nil, clusterMetadataCache: cache))
            let owner = Task { try await ownerExec.parseClusterDescriptor(descriptor, byteSource: source) }
            await source.waitForRead()
            let waiter = Task { try await waiterExec.parseClusterDescriptor(descriptor, byteSource: source) }
            try await Task.sleep(nanoseconds: 20_000_000)
            ownerToken.cancel()
            source.openGate()
            await assertThrowsAsync { _ = try await owner.value }
            let waiterResult = try await waiter.value
            XCTAssertEqual(waiterResult[1]?.count, 1)
        }

        // 3. Waiter cancellation does not affect the owner.
        do {
            let source = GatedClusterByteSource(payload: payload)
            let cache = EBMLClusterMetadataCache()
            let waiterToken = IndexingCancellationToken()
            let ownerExec = EBMLClusterExecutor(execution: .init(
                timecodeScale: 1_000_000, trackInfo: trackInfo, streamingBufferSize: 16384,
                indexingContext: nil, clusterMetadataCache: cache))
            let waiterExec = EBMLClusterExecutor(execution: .init(
                timecodeScale: 1_000_000, trackInfo: trackInfo, streamingBufferSize: 16384,
                indexingContext: .init(intent: .header, cancellationToken: waiterToken), clusterMetadataCache: cache))
            let owner = Task { try await ownerExec.parseClusterDescriptor(descriptor, byteSource: source) }
            await source.waitForRead()
            let waiter = Task { try await waiterExec.parseClusterDescriptor(descriptor, byteSource: source) }
            try await Task.sleep(nanoseconds: 20_000_000)
            waiterToken.cancel()
            await assertThrowsAsync { _ = try await waiter.value }
            source.openGate()
            let ownerResult = try await owner.value
            XCTAssertEqual(ownerResult[1]?.count, 1)
        }
    }

    func testDuplicatePresentationBootstrapParsesOnceButKeepsSessionsAndPositionsIndependent() async throws {
        do {
            let raw = samples((0..<40).map { Double($0) * 0.04 })
            let trackModel = model(raw, depth: 0)
            let track = MKVTrackReader(trackModel: trackModel, revision: 1)
            let source = NSObject()
            let key = MKVTrackCursorFactory.PresentationBootstrapKey(source: ObjectIdentifier(source), projectionSource: nil,
                sourceLength: 4_000_000, trackReader: ObjectIdentifier(track), trackIndex: 0,
                structuralRevision: 1, trackRevision: 1, targetSeconds: 0.2, scale: trackModel.timescale,
                configuration: .init(model: trackModel))
            let fixture = snapshot(trackModel, range: 0..<4_000_000, head: true, tail: true)
            let calls = ProbeCalls()
            let coordinator = MKVFormatReader.IndexingCoordinator(byteSource: SparseByteSource(length: 4_000_000, segments: []),
                asyncEnabled: true, probeBudget: .default, providerFactory: { ProbeProvider(calls: calls, fixture: fixture) })
            let provider = CoordinatorBootstrapProvider(coordinator: coordinator)
            let map = SeekMap(fileLength: 4_000_000, durationSeconds: 1.6, anchorsByTrack: [:],
                statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 1, maxReorderFrames: 0)], revision: 1)
            let analysisCache = MKVCursorAnalysisCache()
            var previous: MKVTrackCursorFactory.PresentationBootstrap?
            var sessions: [MKVCursorSession] = [], cursors: [MKVSampleCursor] = []
            for index in 0..<4 {
                let engine = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider, analysisCache: analysisCache)
                let session = MKVCursorSession(seekSession: engine, trackIndex: 0)
                let result = try await MKVTrackCursorFactory.preparePresentationBootstrap(trackReader: track, requestedPTS: 0.2,
                    key: key, previous: previous, makeSession: { session }, bootstrap: { session in
                        try await session.bootstrap(timeline: .presentation, targetSeconds: 0.2, snapshotAnchorSeconds: 0.2,
                            forceWindowReload: false)
                    })
                XCTAssertEqual(result.reused, index > 0)
                previous = result.prepared; sessions.append(result.session)
                cursors.append(MKVSampleCursor(trackReader: track, startIndex: result.prepared.startIndex,
                    cursorSession: result.session, initialCache: result.prepared.snapshot, preparedView: result.prepared.view))
            }
            let counts = await calls.counts()
            XCTAssertEqual(counts.range, 1)
            XCTAssertFalse(sessions[0] === sessions[1])
            for cursor in cursors.dropFirst() {
                XCTAssertEqual(cursor.currentIndex, 5)
            }
            let forward = await step(cursors[0], count: 3)
            XCTAssertEqual(forward.0, 3); XCTAssertNil(forward.1)
            let backward = await step(cursors[1], count: -2)
            XCTAssertEqual(backward.0, -2); XCTAssertNil(backward.1)
            XCTAssertEqual(cursors.map(\.currentIndex), [8, 3, 5, 5])
        }
    }

    func testPresentationBootstrapReuseInvalidatesInputsAndIsolatesCancellation() async throws {
        let raw = samples([0, 0.04, 0.08, 0.12])
        let model = model(raw, depth: 0)
        let track = MKVTrackReader(trackModel: model, revision: 1)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model, atEnd: true, atHead: true)
        let view = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1, reachesTrackHead: true, reachesTrackTail: true)
        let provider = FixtureChunkProvider(samples: records, provenTail: true)
        let map = SeekMap(fileLength: 1000, durationSeconds: 1, anchorsByTrack: [:], statsByTrack: [:], revision: 1)
        let source = NSObject(), otherSource = NSObject(), otherTrack = NSObject()
        func key(sourceID: ObjectIdentifier? = nil, projectionSource: ObjectIdentifier? = nil,
                 length: Int64 = 1000, trackID: ObjectIdentifier? = nil, trackIndex: Int = 0,
                 structuralRevision: Int = 1, trackRevision: Int = 1, target: Double = 0.04,
                 scale: Int? = nil, configuration: PreparedCursorViewCache.Configuration? = nil) -> MKVTrackCursorFactory.PresentationBootstrapKey {
            .init(source: sourceID ?? ObjectIdentifier(source), projectionSource: projectionSource, sourceLength: length,
                trackReader: trackID ?? ObjectIdentifier(track), trackIndex: trackIndex, structuralRevision: structuralRevision,
                trackRevision: trackRevision, targetSeconds: target, scale: scale ?? model.timescale,
                configuration: configuration ?? .init(model: model))
        }
        func prepare(_ key: MKVTrackCursorFactory.PresentationBootstrapKey?, previous: MKVTrackCursorFactory.PresentationBootstrap?) async throws
            -> (session: MKVCursorSession, prepared: MKVTrackCursorFactory.PresentationBootstrap, reused: Bool) {
            try await MKVTrackCursorFactory.preparePresentationBootstrap(trackReader: track, requestedPTS: key?.targetSeconds ?? 0.04,
                key: key, previous: previous,
                makeSession: { MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0, fileLength: 1000, chunkProvider: provider), trackIndex: 0) },
                bootstrap: { _ in view })
        }
        let initial = try await prepare(key(), previous: nil)
        var changed = model; changed.codec = "A_OPUS"
        for variant in [key(sourceID: ObjectIdentifier(otherSource)), key(projectionSource: ObjectIdentifier(otherSource)),
                        key(length: 2000), key(trackID: ObjectIdentifier(otherTrack)), key(trackIndex: 1),
                        key(structuralRevision: 2), key(trackRevision: 2), key(target: 0.08), key(scale: 1000),
                        key(configuration: .init(model: changed))] {
            let fresh = try await prepare(variant, previous: initial.prepared)
            XCTAssertFalse(fresh.reused)
            XCTAssertFalse(fresh.prepared.view === initial.prepared.view)
        }
        let uncached = try await prepare(nil, previous: initial.prepared)
        XCTAssertFalse(uncached.reused)
        var currentRevision = 1
        let changedDuringPreparation = try await MKVTrackCursorFactory.preparePresentationBootstrap(trackReader: track, requestedPTS: 0.04,
            key: key(), previous: nil,
            makeSession: { MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0, fileLength: 1000, chunkProvider: provider), trackIndex: 0) },
            currentKey: { key(structuralRevision: currentRevision) },
            bootstrap: { _ in currentRevision = 2; return view })
        XCTAssertNil(changedDuringPreparation.prepared.key)
        let freshAfterChange = try await prepare(key(structuralRevision: 2), previous: changedDuringPreparation.prepared)
        XCTAssertFalse(freshAfterChange.reused)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await prepare(key(), previous: initial.prepared)
        }
        do { _ = try await cancelled.value; XCTFail("a cancelled duplicate must fail") } catch is CancellationError { }
        let independent = try await prepare(key(), previous: initial.prepared)
        XCTAssertTrue(independent.reused)
        XCTAssertFalse(independent.session === initial.session)
    }

    func testPresentationBootstrapSchedulerPreservesOrderReentrancyAndQueueLocalLifetime() async throws {
        let scheduler = MKVTrackCursorFactory.PresentationCursorRequestScheduler()
        let identity = NSObject()
        let key = MKVTrackCursorFactory.PresentationCursorRequestScheduler.Key(formatReaderID: ObjectIdentifier(identity), trackIndex: 0)
        let gate = ControlledProbeCalls(); await gate.blockNextRange()
        let first = expectation(description: "active request"), newest = expectation(description: "newest pending")
        let oldest = expectation(description: "oldest pending"), reentrant = expectation(description: "reentrant request")
        let fresh = expectation(description: "new queue")
        let value = MKVTrackCursorFactory.PresentationBootstrap(key: nil,
            snapshot: MKVCursorSnapshotBuilder.makeSnapshot(samples: [], revision: 1), startIndex: 0, view: nil)
        await scheduler.enqueue(key: key) { previous in
            XCTAssertNil(previous)
            await gate.started(0..<1)
            first.fulfill()
            return value
        }
        await gate.waitForRangeCount(1)
        await scheduler.enqueue(key: key) { previous in
            XCTAssertNotNil(previous)
            oldest.fulfill()
            await scheduler.enqueue(key: key) { previous in
                XCTAssertNotNil(previous)
                reentrant.fulfill()
                return value
            }
            return value
        }
        await scheduler.enqueue(key: key) { previous in
            XCTAssertNotNil(previous)
            newest.fulfill()
            return value
        }
        await gate.release()
        await fulfillment(of: [first, newest, oldest, reentrant], timeout: 5, enforceOrder: true)
        for _ in 0..<10_000 { if await scheduler.isIdle(for: key) { break }; await Task.yield() }
        let idle = await scheduler.isIdle(for: key)
        XCTAssertTrue(idle)
        await scheduler.enqueue(key: key) { previous in
            XCTAssertNil(previous)
            fresh.fulfill()
            return nil
        }
        await fulfillment(of: [fresh], timeout: 5)
    }

    func testDefaultTrackSnapshotRejectsStaleInteriorAnalysisAfterUpdate() {
        let raw = samples([0, 0.04, 0.08])
        let track = MKVTrackReader(trackModel: model(raw, depth: 0), revision: 1)
        let old = track.cursorCacheSnapshot()
        var changed = raw; changed[1].keyframe.toggle()
        track.applyTrackModelUpdate(model(changed, depth: 0), revision: 2)
        let updated = track.cursorCacheSnapshot()
        XCTAssertEqual(updated.samples, changed)
        XCTAssertEqual(updated.revision, 2)
        XCTAssertEqual(old.samples, raw)
    }

    func testAnalysisReuseChecksAllRecordsAndKeepsBoundaryFlagsIndependent() {
        let cache = MKVCursorAnalysisCache(maximumBytes: 4096, maximumEntries: 1)
        var records = samples([0, 0.08, 0.04])
        for i in records.indices { records[i].dts = Double(i) * 0.04 - 0.04; records[i].hasCanonicalTiming = true }
        let head = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1,
            reachesTrackHead: true, analysisCache: cache)
        let tail = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 2,
            reachesTrackTail: true, analysisCache: cache)
        XCTAssertEqual(head.presentationOrderDecodeIndices, tail.presentationOrderDecodeIndices)
        XCTAssertTrue(head.reachesTrackHead); XCTAssertFalse(tail.reachesTrackHead)
        XCTAssertFalse(head.reachesTrackTail); XCTAssertTrue(tail.reachesTrackTail)
        var changed = records; changed[1].pts = 0.02
        let revised = cache.analysis(samples: changed)
        XCTAssertEqual(revised.samples, changed)
        XCTAssertEqual(revised.presentationOrderDecodeIndices, [0, 1, 2])
        let restored = cache.analysis(samples: records)
        XCTAssertEqual(restored.presentationOrderDecodeIndices, [0, 2, 1])
        XCTAssertEqual(head.samples, records)
    }

    func testCanonicalPageAccountingProtectsOwnersAndRetainsLiveViews() throws {
        let raw = samples((0..<300).map { Double($0) * 0.04 })
        let store = MKVCanonicalTimelineStore(maximumSamples: 128)
        func prepare(_ indices: Range<Int>) throws -> MKVCanonicalTimelineStore.PreparedPage {
            let part = Array(raw[indices])
            let range = part.first!.offset..<(part.last!.offset + 10)
            return try MKVCanonicalTimelineStore.prepare(snapshot(model(part, depth: 0), range: range,
                head: indices.lowerBound == 0, tail: indices.upperBound == raw.count), trackIndex: 0)
        }
        let first = try prepare(0..<80), overlapping = try prepare(40..<120), remote = try prepare(170..<191)
        let initial = try store.install(first)
        let live = MKVCursorSnapshotBuilder.makeSnapshot(samples: initial.tracks[0].samples, revision: 1)
        store.protect(trackIndex: 0, offsets: [raw[0].offset, raw[60].offset])
        _ = try store.install(overlapping)
        XCTAssertEqual(store.pageCount, 2) // Both owners of offset 60 are protected.
        XCTAssertEqual(store.residentSamples, first.chunk.tracks[0].samples.count + overlapping.chunk.tracks[0].samples.count)
        var invalid = overlapping.chunk; invalid.tracks[0].samples[0].duration = 0.05
        XCTAssertThrowsError(try store.install(.init(raw: overlapping.raw, chunk: invalid)))
        XCTAssertEqual(store.pageCount, 2, "a rejected page changes nothing")
        store.protect(trackIndex: 0, offsets: [])
        _ = try store.install(remote)
        XCTAssertEqual(store.pageCount, 2)
        XCTAssertEqual(store.residentSamples, overlapping.chunk.tracks[0].samples.count + remote.chunk.tracks[0].samples.count)
        XCTAssertNil(store.adjacentChunk(trackIndex: 0, anchorOffset: raw[0].offset, direction: .forward))
        XCTAssertNotNil(store.adjacentChunk(trackIndex: 0, anchorOffset: raw[60].offset, direction: .forward))
        let fourth = try prepare(210..<290)
        _ = try store.install(fourth)
        XCTAssertNil(store.adjacentChunk(trackIndex: 0, anchorOffset: raw[60].offset, direction: .forward))
        // The adjacent lookup touched the overlapping page, so LRU evicts remote first, then overlapping to meet budget.
        XCTAssertEqual(store.residentSamples, fourth.chunk.tracks[0].samples.count)
        XCTAssertEqual(live.samples, initial.tracks[0].samples)
        XCTAssertTrue(live.analysis.navigationEvidence.provesTraversal(from: 0, to: live.samples.count - 1))
        // Raw-only context does not protect a page without a published owner.
        let rawProtected = MKVCanonicalTimelineStore(maximumSamples: 128)
        _ = try rawProtected.install(first)
        rawProtected.protect(trackIndex: 0, offsets: [raw[79].offset])
        _ = try rawProtected.install(overlapping)
        XCTAssertEqual(rawProtected.pageCount, 1)
        // The final page remains resident even if it exceeds the retention target.
        let oversized = MKVCanonicalTimelineStore(maximumBytes: 1024)
        _ = try oversized.install(first)
        XCTAssertEqual(oversized.pageCount, 1)
    }

    func testAnalysisCacheConcurrentReplacementPreservesExactRecordsAndLiveAnalysis() {
        let cache = MKVCursorAnalysisCache(maximumBytes: 8192, maximumEntries: 1)
        var base = samples((0..<16).map { Double($0) * 0.04 })
        for i in base.indices { base[i].dts = base[i].pts; base[i].hasCanonicalTiming = true }
        let live = cache.analysis(samples: base)
        let records = base
        let lock = NSLock()
        nonisolated(unsafe) var failures = 0
        DispatchQueue.concurrentPerform(iterations: 128) { iteration in
            var variant = records
            variant[8].size += iteration % 8
            variant[8].trimStartNanoseconds = Int64(iteration % 8)
            let result = cache.analysis(samples: variant)
            if result.samples != variant { lock.lock(); failures += 1; lock.unlock() }
        }
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(live.samples, base)
        XCTAssertEqual(cache.analysis(samples: base).samples, base)
    }

    func testExactCursorOffsetLookupHandlesEmptyMissingAndExtremeEndpoints() {
        XCTAssertNil(MKVCursorPositionMath.decodeIndex(forDecodeOrderKey: 0, in: []))
        var records = samples([0, 0.04, 0.08])
        records[0].offset = .min; records[1].offset = 0; records[2].offset = .max
        for (index, record) in records.enumerated() {
            XCTAssertEqual(MKVCursorPositionMath.decodeIndex(forDecodeOrderKey: record.offset, in: records), index)
        }
        for offset: Int64 in [-1, 1, Int64.min + 1, Int64.max - 1] {
            XCTAssertNil(MKVCursorPositionMath.decodeIndex(forDecodeOrderKey: offset, in: records))
        }
    }

    func testStructuralSeekMapReuseAndInvalidation() {
        var state = MKVStructuralState.fromSnapshot(snapshot(model(), range: 0..<1000, head: true, tail: true),
            revision: 1, exposedTracks: [model()])
        var cache = MKVStructuralSeekMapCache()
        XCTAssertFalse(cache.map(for: state, fileLength: 1000).reused)
        XCTAssertTrue(cache.map(for: state, fileLength: 1000).reused)
        state.revision = 2
        XCTAssertFalse(cache.map(for: state, fileLength: 1000).reused)
        XCTAssertFalse(cache.map(for: state, fileLength: 2000).reused)
        // Publication can change relevant metadata without incrementing revision.
        state.planningHints.durationSeconds = 12
        cache.invalidate()
        let replacement = cache.map(for: state, fileLength: 2000)
        XCTAssertFalse(replacement.reused)
        XCTAssertEqual(replacement.map.durationSeconds, 12)
    }

    func testSharedStructuralSeekMapEnrichmentIsSessionLocal() {
        let state = MKVStructuralState.fromSnapshot(snapshot(model(), range: 0..<1000, head: true, tail: true),
            revision: 1, exposedTracks: [model()])
        var cache = MKVStructuralSeekMapCache()
        let first = cache.map(for: state, fileLength: 1000).map
        let second = cache.map(for: state, fileLength: 1000).map
        let enriched = SeekMapBuilder().enrich(first,
            with: snapshot(model(samples([0, 0.04])), range: 0..<1000, head: true, tail: true), revision: 2)
        XCTAssertEqual(enriched.anchorsByTrack[0]?.count, 1)
        XCTAssertTrue(second.anchorsByTrack[0]?.isEmpty == true)
        XCTAssertEqual(second.revision, 1)
        XCTAssertTrue(cache.map(for: state, fileLength: 1000).map.anchorsByTrack[0]?.isEmpty == true)
    }

    func testCanonicalTimingIsPartitionAndQueryOrderInvariant() throws {
        var raw = samples((0..<40).flatMap { group in [0.0, 0.12, 0.04, 0.08].map { $0 + Double(group) * 0.16 } })
        for i in raw.indices { raw[i].keyframe = i % 4 == 0 }
        let trackModel = model(raw)
        let expected = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        XCTAssertEqual(Array(expected.prefix(4)).map(\.dts), [-0.081001, -0.041001, -0.001001, 0.038999])
        for reverse in [false, true] {
            let store = MKVCanonicalTimelineStore(maximumSamples: 128)
            let ranges = [0..<50, 40..<100, 90..<160]
            var published: [Int64: MKVSampleModel] = [:]
            for indices in reverse ? ranges.reversed().map({ $0 }) : ranges {
                var partial = trackModel; partial.samples = Array(raw[indices])
                let byteRange = (indices.lowerBound == 0 ? 0 : raw[indices.lowerBound].offset)..<(raw[indices.upperBound - 1].offset + 100)
                let chunk = try store.ingest(snapshot(partial, range: byteRange, head: indices.lowerBound == 0, tail: indices.upperBound == 160), trackIndex: 0)
                for record in chunk.tracks[0].samples {
                    if let old = published[record.offset] { XCTAssertEqual(record.dts, old.dts); XCTAssertEqual(record.pts, old.pts); XCTAssertEqual(record.duration, old.duration) }
                    published[record.offset] = record
                }
            }
            for record in published.values {
                let reference = try XCTUnwrap(expected.first { $0.offset == record.offset })
                XCTAssertEqual(record.dts, reference.dts); XCTAssertEqual(record.duration, reference.duration)
                let sliced = MKVCursorSnapshotBuilder.makeSnapshot(samples: [record], revision: 9)
                XCTAssertEqual(sliced.decodeTimelineByDecodeIndex, [try XCTUnwrap(record.dts)])
            }
            // Fresh reconstruction after eviction uses the same rule.
            let rebuilt = try MKVCanonicalTimelineStore.resolve(samples: Array(raw[40..<100]), model: trackModel, atEnd: false)
            for record in rebuilt { XCTAssertEqual(record.dts, expected.first { $0.offset == record.offset }?.dts) }
        }
    }

    func testMillisecondQuantizationDoesNotRejectReorderedVideo() throws {
        let step = 1.001 / 24
        var raw = samples((0..<6).flatMap { group in [0, 3, 1, 2].map { (Double(group * 4 + $0) * step * 1000).rounded() / 1000 } })
        for i in raw.indices { raw[i].keyframe = i % 4 == 0; raw[i].duration = step }
        var track = model(raw, depth: 1); track.frameDuration = 41_708_333
        let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        XCTAssertEqual(full.count, raw.count)
        for sample in full { XCTAssertLessThanOrEqual(try XCTUnwrap(sample.dts), sample.pts) }
        let independent = try MKVCanonicalTimelineStore.resolve(samples: Array(raw[4..<20]), model: track, atEnd: false)
        for sample in independent { XCTAssertEqual(sample.dts, full.first { $0.offset == sample.offset }?.dts) }
    }

    func testMPEG2TelecineAndAbsentDefaultDuration() throws {
        var raw = samples((0..<8).flatMap { group in [0.067, 0.0, 0.033, 0.167, 0.117, 0.15].map { $0 + Double(group) * 0.25 } })
        for i in raw.indices { raw[i].keyframe = i % 6 == 0; raw[i].duration = nil }
        var track = model(raw); track.codec = "V_MPEG2"; track.frameDuration = nil
        let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        XCTAssertEqual(full.count, raw.count)
        let partial = try MKVCanonicalTimelineStore.resolve(samples: Array(raw[6..<36]), model: track, atEnd: false)
        XCTAssertFalse(partial.isEmpty)
        for sample in partial {
            let reference = try XCTUnwrap(full.first { $0.offset == sample.offset })
            XCTAssertEqual(sample.dts, reference.dts); XCTAssertEqual(sample.duration, reference.duration)
        }
    }

    func testProvenDelayedTrackHeadCoversPositiveEarlierTarget() throws {
        let raw = samples([14.366, 14.398, 14.430])
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: false, atHead: true)
        let request = SeekRequest(trackIndex: 0, timeline: .presentation, targetSeconds: 10,
                                  snapshotAnchorSeconds: 10, forceReload: false,
                                  continuationDirection: nil)
        let evaluator = SeekOperationEvaluator()
        let head = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1, reachesTrackHead: true)
        if case .satisfied(let proof) = evaluator.evaluate(request: request, snapshot: head, reorderDepth: 0, loadedRange: 0..<500) {
            XCTAssertEqual(proof.coverage.status, .boundaryPinned)
        } else { XCTFail("a proven track head must explain a target earlier than every record") }
        let unproven = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 2)
        if case .needsReconstruction(.predecessorContext) = evaluator.evaluate(request: request, snapshot: unproven, reorderDepth: 0, loadedRange: 0..<500) {} else {
            XCTFail("without a proven head the earlier target must stay unresolved")
        }
    }

    func testAVCWithoutVUIUsesConservativeBound() {
        func config(profile: UInt8, constraints: UInt8) -> Data {
            var bits = ""
            func ue(_ value: Int) { let code = String(value + 1, radix: 2); bits += String(repeating: "0", count: code.count - 1) + code }
            ue(0) // seq_parameter_set_id precedes profile-specific syntax
            if profile == 100 { ue(1); ue(0); ue(0); bits += "00" }
            ue(0); ue(0); ue(0); ue(1); bits += "0"; ue(119); ue(67)
            bits += "11001" // frame-only, direct inference, no crop, no VUI, trailing bit
            while bits.count % 8 != 0 { bits += "0" }
            let chars = Array(bits)
            var sps: [UInt8] = [0x67, profile, constraints, 30]
            for i in stride(from: 0, to: chars.count, by: 8) { sps.append(UInt8(String(chars[i..<i+8]), radix: 2)!) }
            let avcc: [UInt8] = [1, profile, constraints, 30, 255, 225, UInt8(sps.count >> 8), UInt8(sps.count & 255)] + sps + [0]
            return Data(avcc)
        }
        XCTAssertEqual(MKVReorderDepthParser.parse(codecID: "V_MPEG4/ISO/AVC", extradata: config(profile: 66, constraints: 0)).maxReorderFrames, 16)
        XCTAssertEqual(MKVReorderDepthParser.parse(codecID: "V_MPEG4/ISO/AVC", extradata: config(profile: 100, constraints: 0x10)).maxReorderFrames, 0)
        XCTAssertNil(MKVReorderDepthParser.parse(codecID: "V_MPEG4/ISO/AVC", extradata: nil).maxReorderFrames)
    }

    func testPendingTimingEdgesAndCodecDelayAreDeterministic() throws {
        let raw = samples([0, 0.12, 0.04, 0.08])
        XCTAssertTrue(try MKVCanonicalTimelineStore.resolve(samples: Array(raw.prefix(2)), model: model(raw), atEnd: false).isEmpty)
        var audio = model([], depth: nil, type: .audio); audio.codecDelay = 0.02
        let a = try MKVCanonicalTimelineStore.resolve(samples: samples([0.03, 0.07, 0.11]), model: audio, atEnd: true, atHead: true)
        let b = try MKVCanonicalTimelineStore.resolve(samples: samples([0.07, 0.11], offset: 200), model: audio, atEnd: true, atHead: true)
        XCTAssertEqual(a[1].pts, b[0].pts); XCTAssertEqual(a[1].pts, 0.05, accuracy: 1e-9)
        XCTAssertEqual(a[1].duration, b[0].duration)
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: nil), atEnd: true, atHead: true))
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: samples([0, 0.04, -0.5, 0.08]), model: model(raw, depth: 0), atEnd: true, atHead: true))
    }

    func testIndependentProbesCoalesceWithoutCancellingOtherConsumers() async throws {
        let calls = ProbeCalls()
        let trackModel = model(samples((0..<20).map { Double($0) * 0.04 }), depth: 0)
        let fixture = snapshot(trackModel, range: 0..<4_000_000, head: true, tail: true)
        let coordinator = MKVFormatReader.IndexingCoordinator(byteSource: SparseByteSource(length: 4_000_000, segments: []), asyncEnabled: true, probeBudget: .default, providerFactory: { ProbeProvider(calls: calls, fixture: fixture) })
        async let a = coordinator.requestCanonicalChunk(0..<500_000, trackIndex: 0)
        async let duplicate = coordinator.requestCanonicalChunk(0..<500_000, trackIndex: 0)
        async let b = coordinator.requestCanonicalChunk(1_000_000..<1_500_000, trackIndex: 1)
        let results = try await [a, duplicate, b]
        XCTAssertFalse(results[0].tracks[0].samples.isEmpty)
        XCTAssertEqual(results[2].tracks.first?.trackIndex, 1)
        XCTAssertEqual(results[0].tracks[0].samples.map(\.dts), results[1].tracks[0].samples.map(\.dts))
        let counts = await calls.counts()
        XCTAssertEqual(counts.header, 1); XCTAssertEqual(counts.range, 2)
        let consumer = Task { try await coordinator.requestCanonicalChunk(2_000_000..<2_500_000, trackIndex: 0) }
        let survivor = Task { try await coordinator.requestCanonicalChunk(2_000_000..<2_500_000, trackIndex: 0) }
        consumer.cancel()
        _ = try await survivor.value
        _ = await consumer.result
    }

    func testTeardownCancelsOutstandingProbes() async throws {
        let calls = ProbeCalls()
        let fixture = snapshot(model(samples([0, 0.04, 0.08]), depth: 0), range: 0..<4_000_000, head: true, tail: true)
        let coordinator = MKVFormatReader.IndexingCoordinator(byteSource: SparseByteSource(length: 4_000_000, segments: []), asyncEnabled: true, probeBudget: .default, providerFactory: { ProbeProvider(calls: calls, fixture: fixture) })
        _ = try await coordinator.requestHeader()
        let task = Task { try await coordinator.requestCanonicalChunk(0..<500_000, trackIndex: 0) }
        await calls.waitForRange()
        await coordinator.cancelAll()
        do { _ = try await task.value; XCTFail("Teardown must cancel outstanding work") } catch { }
    }

    func testFailedClusterReadCannotBecomeContiguousCoverage() async throws {
        let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: "avc-closed", withExtension: "mkv"))
        let data = try Data(contentsOf: url)
        let cluster = try XCTUnwrap(data.range(of: Data([0x1F, 0x43, 0xB6, 0x75])))
        let sizePosition = cluster.lowerBound + 4
        let payloadOffset = Int64(sizePosition + data[sizePosition].leadingZeroBitCount + 1)
        let source = FailingClusterSource(data: data, failureOffset: payloadOffset)
        let indexer = MKVUnifiedIndexer()
        _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
        let range: Range<Int64> = 0..<source.fileLength
        for _ in 0..<2 {
            do {
                _ = try await indexer.load(byteSource: source, context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
                XCTFail("A failed cluster read must fail the probe, never claim contiguous coverage")
            } catch { XCTAssertTrue(String(describing: error).contains("Injected cluster read failure")) }
        }
    }

    func testCanonicalDiscoveryConsumesEachClusterBeforeReadingAhead() async throws {
        let fixture = try await sequentialClusterFixture(count: 5)
        let base = ControlledMetadataSource(data: fixture.data)
        // Keep the production batch preference but disable byte caching so the trace exposes underlying read order.
        let source = MKVBufferedByteSource(base: base, maximumBytes: 0)
        let indexer = MKVUnifiedIndexer()
        _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
        let before = base.requests().count
        let range: Range<Int64> = 0..<source.fileLength
        let snapshot = try await indexer.load(byteSource: source,
            context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
        let requests = Array(base.requests().dropFirst(before))
        for pair in zip(fixture.descriptors, fixture.descriptors.dropFirst()) {
            let payload = try XCTUnwrap(requests.firstIndex { $0.offset == pair.0.payloadOffset })
            let nextHeader = try XCTUnwrap(requests.firstIndex { $0.offset >= pair.1.elementOffset })
            XCTAssertLessThan(payload, nextHeader, "Consume the payload before visiting a later cluster")
        }
        let records = try XCTUnwrap(snapshot.tracks.first?.samples)
        XCTAssertEqual(records, fixture.samples)
        XCTAssertEqual(snapshot.parsedCoverage?.range, range)
        XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackHead == true)
        XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackTail == true)

        // Completed cluster descriptors and metadata reuse bounded ownership; a repeated probe rereads no headers.
        let after = base.requests().count
        let repeated = try await indexer.load(byteSource: source,
            context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
        XCTAssertEqual(base.requests().count, after)
        XCTAssertEqual(repeated.tracks.first?.samples, records)
        XCTAssertEqual(repeated.parsedCoverage?.range, snapshot.parsedCoverage?.range)
        XCTAssertEqual(repeated.parsedCoverage?.reachesTrackHead, snapshot.parsedCoverage?.reachesTrackHead)
        XCTAssertEqual(repeated.parsedCoverage?.reachesTrackTail, snapshot.parsedCoverage?.reachesTrackTail)
    }

    func testCanonicalForwardDiscoveryPreservesCueContextAndUnknownSizeFallback() async throws {
        for unknownCluster in [nil, 2] as [Int?] {
            let fixture = try await sequentialClusterFixture(count: 7, unknownCluster: unknownCluster, interleaveVoid: true)
            let base = ControlledMetadataSource(data: fixture.data)
            let source = MKVBufferedByteSource(base: base, maximumBytes: 0)
            let indexer = MKVUnifiedIndexer()
            _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
            let before = base.requests().count
            let range = (fixture.descriptors[2].payloadOffset + 20)..<(fixture.descriptors[2].payloadOffset + 30)
            let snapshot = try await indexer.load(byteSource: source,
                context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
            // One preceding cue and both following boundaries retain the old context, including the closing cluster.
            let first = fixture.descriptors[1], last = fixture.descriptors[4]
            XCTAssertEqual(snapshot.parsedCoverage?.range, first.elementOffset..<last.elementDataEndOffset)
            XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackHead == false)
            XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackTail == false)
            XCTAssertEqual(snapshot.tracks.first?.samples, Array(fixture.samples[8..<40]))
            XCTAssertFalse(base.requests().dropFirst(before).contains { $0.offset >= fixture.descriptors[5].elementOffset })
        }
    }

    func testCanonicalForwardDiscoveryCancellationAndReadFailurePreserveRetries() async throws {
        let fixture = try await sequentialClusterFixture(count: 5)
        for failRead in [false, true] {
            let base = ControlledMetadataSource(data: fixture.data,
                faults: failRead ? [fixture.descriptors[2].payloadOffset: .readError] : [:])
            let source = MKVBufferedByteSource(base: base, maximumBytes: 0)
            let indexer = MKVUnifiedIndexer()
            _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
            let token = IndexingCancellationToken()
            let range: Range<Int64> = 0..<source.fileLength
            do {
                _ = try await indexer.load(byteSource: source, context: .init(
                    intent: .canonicalRangeProbe(range, trackIndex: 0), cancellationToken: token,
                    reconstructionCheckpoint: { if !failRead { token.cancel() } }))
                XCTFail("A partial forward walk must not publish coverage")
            } catch {
                if failRead { XCTAssertTrue(String(describing: error).contains("Controlled read failure")) }
                else { XCTAssertTrue(token.isCancelled) }
            }
            let retry = try await indexer.load(byteSource: source,
                context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
            XCTAssertEqual(retry.tracks.first?.samples, fixture.samples)
            XCTAssertEqual(retry.parsedCoverage?.range, range)
            XCTAssertTrue(retry.parsedCoverage?.reachesTrackTail == true)
        }
    }

    func testAVCAndHEVCFixturesAcrossIndependentProbes() async throws {
        for name in ["avc-closed", "avc-open", "hevc-closed"] {
            let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: name, withExtension: "mkv"))
            let data = try Data(contentsOf: url)
            let source = SparseByteSource(length: Int64(data.count), segments: [(0, data)])
            let structuralIndexer = MKVUnifiedIndexer()
            let structural = try await structuralIndexer.load(byteSource: source, context: .init(intent: .header))
            let reusable = try XCTUnwrap(structuralIndexer.exportReusableState(for: source))
            func probe(_ range: Range<Int64>) async throws -> MKVIndexSnapshot {
                let indexer = MKVUnifiedIndexer(); indexer.importReusableState(reusable)
                return try await indexer.load(byteSource: source, context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
            }
            let full = try await probe(0..<source.fileLength)
            let track = try XCTUnwrap(full.tracks.first)
            XCTAssertEqual(track.samples.count, 100)
            XCTAssertEqual(track.maxReorderFrames, 2)
            let expected = try MKVCanonicalTimelineStore.resolve(samples: track.samples, model: track, atEnd: true, atHead: true)
            var probeRanges = [0..<track.samples[45].offset, track.samples[25].offset..<track.samples[80].offset, track.samples[60].offset..<source.fileLength]
            let cues = structural.cueSeekPoints.sorted { $0.timeSeconds < $1.timeSeconds }
            XCTAssertGreaterThanOrEqual(cues.count, 4, name)
            if cues.count >= 4 {
                for index in 1..<(cues.count - 2) {
                    probeRanges.append(cues[index].clusterOffset..<(cues[index + 2].clusterOffset + 1))
                }
            }
            for reverse in [false, true] {
                let store = MKVCanonicalTimelineStore()
                for range in reverse ? probeRanges.reversed().map({ $0 }) : probeRanges {
                    let raw = try await probe(range)
                    let chunk = try store.ingest(raw, trackIndex: 0)
                    for sample in chunk.tracks[0].samples {
                        let reference = try XCTUnwrap(expected.first { $0.offset == sample.offset })
                        XCTAssertEqual(sample.pts, reference.pts, name)
                        XCTAssertEqual(sample.dts, reference.dts, name)
                        XCTAssertEqual(sample.duration, reference.duration, name)
                        XCTAssertEqual(sample.nextDecodeOffset, reference.nextDecodeOffset, name)
                    }
                }
            }
        }
    }

    /// Trailing bytes past a known-size Segment end are not Segment children and must not be parsed by tail probes.
    func testBytesAfterSegmentDoNotBreakTailProbes() async throws {
        for name in ["avc-closed", "hevc-closed"] {
            let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: name, withExtension: "mkv"))
            let clean = try Data(contentsOf: url)
            for trailer in [Data([0x00]), Data([0x00, 0x00, 0x00, 0x00]), Data([0xFF, 0x01])] {
                var data = clean; data.append(trailer)
                let source = SparseByteSource(length: Int64(data.count), segments: [(0, data)])
                let structuralIndexer = MKVUnifiedIndexer()
                let structural = try await structuralIndexer.load(byteSource: source, context: .init(intent: .header))
                let reusable = try XCTUnwrap(structuralIndexer.exportReusableState(for: source))
                let lastCue = try XCTUnwrap(structural.cueSeekPoints.map(\.clusterOffset).max(), name)
                for range in [lastCue..<source.fileLength, 0..<source.fileLength] {
                    for imported in [false, true] {
                        let indexer: MKVUnifiedIndexer
                        if imported { indexer = MKVUnifiedIndexer(); indexer.importReusableState(reusable) }
                        else { indexer = structuralIndexer }
                        let snapshot = try await indexer.load(byteSource: source,
                            context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
                        let samples = try XCTUnwrap(snapshot.tracks.first?.samples, name)
                        XCTAssertFalse(samples.isEmpty, name)
                        XCTAssertTrue(samples.allSatisfy { $0.offset + Int64($0.size) <= Int64(clean.count) }, name)
                        XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackTail == true, "\(name) \(range)")
                        if range.lowerBound == 0 { XCTAssertEqual(samples.count, 100, name) }
                    }
                }
            }
        }
    }

    func testCueScopedFirstProbeKeepsProofAndBroadFallback() async throws {
        let mib: Int64 = 1024 * 1024
        let raw = samples([29.96, 30, 30.04, 30.08], offset: 42 * mib + 100)
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        let cues: [SeekMap.Anchor] = [(0.0, 0), (29.0, 40), (30.0, 42), (31.0, 44), (32.0, 46), (50.0, 90)].map {
            .init(timeSeconds: $0.0, clusterOffset: Int64($0.1) * mib, isKeyframeAligned: true)
        }
        let stats = SeekMap.TimelineStats(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 1, maxReorderFrames: 0)
        let narrow = (42 * mib)..<(46 * mib + 1)
        for emptyFirst in [false, true] {
            let provider = ScopedChunkProvider(samples: canonical, emptyFirst: emptyFirst)
            let map = SeekMap(fileLength: 128 * mib, durationSeconds: 60, anchorsByTrack: [-1: cues, 0: cues], statsByTrack: [0: stats], revision: 1)
            let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
            let result = try await session.expand(.init(trackIndex: 0, timeline: .presentation, targetSeconds: 30.02, snapshotAnchorSeconds: 30.02,
                forceReload: false, continuationDirection: nil))
            XCTAssertEqual(provider.ranges().first, narrow)
            XCTAssertEqual(result.attempts, emptyFirst ? 2 : 1)
            XCTAssertNotEqual(result.proof.status, .insufficient)
            XCTAssertEqual(result.snapshot.samples, canonical)
            if emptyFirst {
                XCTAssertEqual(provider.ranges()[1].count, 16 * 1024 * 1024)
                XCTAssertTrue(provider.ranges()[1].contains(raw[1].offset))
            }
        }
        // Missing structural cues, forced probes and decode requests keep the broad planner; enriched sample anchors cannot narrow.
        for variant in 0..<3 {
            let provider = ScopedChunkProvider(samples: canonical, emptyFirst: false)
            let map = SeekMap(fileLength: 128 * mib, durationSeconds: 60,
                anchorsByTrack: variant == 0 ? [0: cues] : [-1: cues, 0: cues], statsByTrack: [0: stats], revision: 1)
            let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
            _ = try await session.expand(.init(trackIndex: 0, timeline: variant == 2 ? .decode : .presentation, targetSeconds: 30.02,
                snapshotAnchorSeconds: 30.02, forceReload: variant == 1, continuationDirection: nil))
            XCTAssertNotEqual(provider.ranges().first, narrow)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(provider.ranges().first).count, 16 * 1024 * 1024)
        }
    }

    func testSchedulerReservesDemandLanePromotesAndCancelsQueuedWork() async throws {
        let scheduler = MKVRefillScheduler()
        try await scheduler.acquire(key: "speculative", priority: 2)
        let queued = Task { try await scheduler.acquire(key: "bulk", priority: 1) }
        await waitForQueued(scheduler, key: "bulk")
        try await scheduler.acquire(key: "adjacent", priority: 0)
        var state = await scheduler.state()
        XCTAssertEqual(state.active, ["speculative", "adjacent"])
        XCTAssertEqual(state.queued, ["bulk"])
        await scheduler.release(key: "adjacent")
        await scheduler.promote(key: "bulk")
        try await queued.value
        state = await scheduler.state()
        XCTAssertTrue(state.active.contains("bulk"))
        let cancelled = Task { try await scheduler.acquire(key: "cancelled", priority: 2) }
        await waitForQueued(scheduler, key: "cancelled")
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled queue entry must throw") } catch { }
        state = await scheduler.state()
        XCTAssertFalse(state.queued.contains("cancelled"))
        await scheduler.release(key: "bulk")
        await scheduler.release(key: "speculative")
        // A promotion arriving before registration is retained.
        await scheduler.promote(key: "early")
        try await scheduler.acquire(key: "background", priority: 2)
        try await scheduler.acquire(key: "early", priority: 2)
        await scheduler.release(key: "early")
        let stopped = Task { try await scheduler.acquire(key: "stopped", priority: 2) }
        await waitForQueued(scheduler, key: "stopped")
        await scheduler.stop()
        do { try await stopped.value; XCTFail("Teardown must resume queued work") } catch { }
    }

    func testLookaheadPublishesSharedPagesWithoutMovingConsumers() async throws {
        var raw = samples((0..<500).map { Double($0) * 0.04 })
        for index in raw.indices { raw[index].offset = Int64(index) * 65_536 + 100 }
        let fixture = snapshot(model(raw, depth: 0), range: 0..<40_000_000, head: true, tail: true)
        let control = ControlledProbeCalls()
        let coordinator = MKVFormatReader.IndexingCoordinator(byteSource: SparseByteSource(length: 40_000_000, segments: []), asyncEnabled: true, probeBudget: .default,
            providerFactory: { ControlledPageProvider(control: control, fixture: fixture) })
        _ = try await coordinator.requestCanonicalChunk(0..<11_000_000, trackIndex: 0)
        let before = await coordinator.refillCacheState()
        await control.blockNextRange()
        // Nearly six seconds remain: lookahead starts before the old two-second watermark while the speculative probe suspends.
        await coordinator.observeSequential(cursorID: "playback", trackIndex: 0, offset: raw[30].offset, seconds: raw[30].pts, direction: .forward)
        await coordinator.observeSequential(cursorID: "playback", trackIndex: 0, offset: raw[31].offset, seconds: raw[31].pts, direction: .forward)
        await control.waitForRangeCount(2)
        let during = await coordinator.refillCacheState()
        XCTAssertEqual(before.resolutions, during.resolutions)
        let probeRange = await control.lastRange()
        // A demand consumer joins the entire speculative page job, including resolve/install.
        let demand = Task { try await coordinator.requestCanonicalChunk(probeRange, trackIndex: 0, priority: 0) }
        await control.release()
        let chunk = try await demand.value
        XCTAssertFalse(chunk.tracks[0].samples.isEmpty)
        await coordinator.endSequentialInterest(cursorID: "playback")
        let after = await coordinator.refillCacheState()
        XCTAssertEqual(after.resolutions, before.resolutions + 1)
        let adjacent = await coordinator.cachedAdjacentChunk(trackIndex: 0, anchorOffset: raw[31].offset, direction: .forward)
        XCTAssertGreaterThan(try XCTUnwrap(adjacent?.tracks[0].samples.last?.offset), raw[168].offset)
        let counts = await control.rangeCount()
        XCTAssertEqual(counts, 2)
        // Matching canonical queries use the published result, with no extra resolve.
        _ = try await coordinator.requestCanonicalChunk(probeRange, trackIndex: 0)
        let cached = await coordinator.refillCacheState()
        XCTAssertEqual(cached.resolutions, after.resolutions)
        await coordinator.cancelAll()
    }

    func testLookaheadStaysWithinByteCap() async throws {
        var raw = samples((0..<101).map { Double($0) * 0.04 })
        for index in raw.indices { raw[index].offset = Int64(index) * 65_536 + 100 }
        raw[100].offset = 50 * 1024 * 1024
        let fixture = snapshot(model(raw, depth: 0), range: 0..<80_000_000, head: true, tail: true)
        let control = ControlledProbeCalls()
        let coordinator = MKVFormatReader.IndexingCoordinator(
            byteSource: SparseByteSource(length: 80_000_000, segments: []),
            asyncEnabled: true, probeBudget: .default,
            providerFactory: { ControlledPageProvider(control: control, fixture: fixture) })
        _ = try await coordinator.requestCanonicalChunk(0..<8_000_000, trackIndex: 0)
        await coordinator.observeSequential(cursorID: "playback", trackIndex: 0,
            offset: raw[30].offset, seconds: raw[30].pts, direction: .forward)
        await coordinator.observeSequential(cursorID: "playback", trackIndex: 0,
            offset: raw[31].offset, seconds: raw[31].pts, direction: .forward)
        await control.waitForRangeCount(4) // Initial page and three distinct speculative probes.
        let range = await control.lastRange()
        // Speculative reads stay within the lookahead byte cap plus edge alignment.
        XCTAssertLessThanOrEqual(range.upperBound - range.lowerBound, 33 * 1024 * 1024)
        await coordinator.cancelAll()
    }

    func testClusterCheckpointsResumeWithoutDuplicateSamples() async throws {
        let (source, _) = virtualMKV()
        let indexer = MKVUnifiedIndexer()
        _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
        let checkpoints = CheckpointCount()
        let range: Range<Int64> = 0..<source.fileLength
        let snapshot = try await indexer.load(byteSource: source, context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0), reconstructionCheckpoint: { await checkpoints.increment() }))
        let records = try XCTUnwrap(snapshot.tracks.first?.samples)
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(Set(records.map(\.offset)).count, 3)
        let count = await checkpoints.count
        XCTAssertGreaterThanOrEqual(count, 1)
        XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackTail == true)
        XCTAssertLessThan(source.bytesRead, 256 * 1024)
    }

    func testPipelinedCanonicalClustersDoNotRaceRefillSchedulerCheckpoint() async throws {
        final class SlowClusterSource: MKVByteSource, @unchecked Sendable {
            let fileName = "slow-pipelined.mkv"
            let fileLength: Int64
            private let data: Data
            init(data: Data) {
                self.data = data
                self.fileLength = Int64(data.count)
            }
            func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
                let count = Int(min(Int64(length), max(0, fileLength - offset)))
                let slice = Data(data[Int(offset)..<(Int(offset) + count)])
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(4)) {
                    completionHandler(slice, nil)
                }
            }
        }

        let fixture = try await sequentialClusterFixture(count: 10)
        let source = MKVBufferedByteSource(base: SlowClusterSource(data: fixture.data),
            preferredSequentialReadSize: 1024 * 1024)
        let indexer = MKVUnifiedIndexer()
        _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
        let scheduler = MKVRefillScheduler()
        let key = "pipelined-test"
        try await scheduler.acquire(key: key, priority: 0)
        do {
            let range: Range<Int64> = 0..<source.fileLength
            let snapshot = try await indexer.load(
                byteSource: source,
                context: .init(
                    intent: .canonicalRangeProbe(range, trackIndex: 0),
                    reconstructionCheckpoint: { try await scheduler.checkpoint(key: key) }
                )
            )
            await scheduler.release(key: key)
            let records = try XCTUnwrap(snapshot.tracks.first?.samples)
            XCTAssertEqual(records, fixture.samples)
            XCTAssertEqual(snapshot.parsedCoverage?.range, range)
        } catch {
            await scheduler.release(key: key)
            throw error
        }
    }

    func testLargeClusterResumesAtMetadataByteCheckpoint() async throws {
        let source = virtualMultiBlockCluster()
        let indexer = MKVUnifiedIndexer()
        _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
        let checkpoints = CheckpointCount()
        let range: Range<Int64> = 0..<source.fileLength
        let snapshot = try await indexer.load(byteSource: source, context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0), reconstructionCheckpoint: { await checkpoints.increment() }))
        let records = try XCTUnwrap(snapshot.tracks.first?.samples)
        XCTAssertEqual(records.count, 600)
        XCTAssertEqual(Set(records.map(\.offset)).count, 600)
        XCTAssertEqual(records.first?.pts, 2)
        XCTAssertEqual(try XCTUnwrap(records.last?.pts), 2.599, accuracy: 1e-9)
        let count = await checkpoints.count
        XCTAssertGreaterThan(count, 0)
        XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackTail == true)
        XCTAssertLessThan(source.bytesRead, 3 * 1024 * 1024)
        XCTAssertGreaterThan(source.fileLength, 37 * 1024 * 1024)
    }

    func testTransientCursorCopiesCannotGrowLookaheadRegistry() async throws {
        let fixture = snapshot(model([], depth: 0), range: 0..<4_000_000, head: true, tail: true)
        let calls = ProbeCalls()
        let coordinator = MKVFormatReader.IndexingCoordinator(byteSource: SparseByteSource(length: 4_000_000, segments: []), asyncEnabled: true, probeBudget: .default,
            providerFactory: { ProbeProvider(calls: calls, fixture: fixture) })
        for index in 0..<1000 {
            await coordinator.observeSequential(cursorID: "copy-\(index)", trackIndex: 0, offset: Int64(index), seconds: Double(index) / 60, direction: .forward)
        }
        let count = await coordinator.sequentialInterestCount(trackIndex: 0)
        XCTAssertLessThanOrEqual(count, 32)
        let probes = await calls.counts()
        XCTAssertEqual(probes.range, 0)
        await coordinator.cancelAll()
    }

    func testSchedulerCheckpointGivesAgedBulkWorkItsTurn() async throws {
        let scheduler = MKVRefillScheduler()
        try await scheduler.acquire(key: "spec", priority: 2)
        let bulk = Task { try await scheduler.acquire(key: "bulk", priority: 1) }
        await waitForQueued(scheduler, key: "bulk")
        for index in 0..<8 {
            let key = "demand-\(index)"
            try await scheduler.acquire(key: key, priority: 0)
            await scheduler.release(key: key)
        }
        try await scheduler.acquire(key: "holding-demand", priority: 0)
        let fresh = Task { try await scheduler.acquire(key: "fresh-demand", priority: 0) }
        await waitForQueued(scheduler, key: "fresh-demand")
        let resumed = Task { try await scheduler.checkpoint(key: "spec") }
        await waitForQueued(scheduler, key: "spec")
        try await bulk.value
        let state = await scheduler.state()
        XCTAssertTrue(state.active.contains("bulk"))
        XCTAssertTrue(state.queued.contains("fresh-demand"))
        await scheduler.release(key: "bulk")
        try await fresh.value
        await scheduler.release(key: "fresh-demand")
        try await resumed.value
        await scheduler.release(key: "holding-demand")
        await scheduler.release(key: "spec")
    }

    func testConflictingCanonicalPageCannotRetimingPublishedRecords() throws {
        let raw = samples([0, 0.04, 0.08, 0.12])
        let store = MKVCanonicalTimelineStore()
        let original = snapshot(model(raw, depth: 0), range: 0..<1000, head: true, tail: true)
        _ = try store.ingest(original, trackIndex: 0)
        var conflict = original
        for index in conflict.tracks[0].samples.indices { conflict.tracks[0].samples[index].pts += 0.5 }
        let prepared = try MKVCanonicalTimelineStore.prepare(conflict, trackIndex: 0)
        XCTAssertThrowsError(try store.install(prepared))
        XCTAssertEqual(store.pageCount, 1)
        XCTAssertEqual(store.resolutionCount, 1)
        let cached = try XCTUnwrap(store.cachedChunk(for: 0..<1000, trackIndex: 0))
        XCTAssertEqual(cached.tracks[0].samples.map(\.pts), raw.map(\.pts))
    }

    func testExplicitVariableDurationsArePartitionInvariant() throws {
        var raw = samples([0, 0.16, 0.04, 0.10, 0.20, 0.36, 0.24, 0.30])
        let durations = [0.04, 0.04, 0.06, 0.10, 0.04, 0.04, 0.06, 0.10]
        for i in raw.indices { raw[i].duration = durations[i] }
        var track = model(raw); track.frameDuration = nil
        let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        let partial = try MKVCanonicalTimelineStore.resolve(samples: Array(raw[2...]), model: track, atEnd: true, atHead: true)
        XCTAssertEqual(Array(full.dropFirst(2)).map(\.dts), partial.map(\.dts))
        XCTAssertEqual(Array(full.dropFirst(2)), partial)
        let bounded = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: false, atHead: true)
        XCTAssertEqual(bounded, Array(full.prefix(bounded.count)))
        XCTAssertFalse(bounded.isEmpty)
        let reader = MKVTrackReader(trackModel: track, revision: 1)
        for (index, record) in bounded.enumerated() {
            let current = cursor(reader, samples: [record])
            XCTAssertEqual(current.currentSampleDuration.seconds, full[index + 1].dts! - record.dts!, accuracy: 1e-9)
        }
        var missing = raw; missing[0].duration = nil
        let inferred = try MKVCanonicalTimelineStore.resolve(samples: missing, model: track, atEnd: true, atHead: true)
        XCTAssertEqual(inferred.first?.duration, 0.04)
        XCTAssertEqual(inferred.dropFirst(), full.dropFirst())
    }

    func testMetadataScanSkipsPayloadInVirtualSeventyGBFile() async throws {
        let (source, offsets) = virtualMKV()
        let indexer = MKVUnifiedIndexer()
        _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
        let target = offsets[1]..<(offsets[1] + 1_000_000)
        let snapshot = try await indexer.load(byteSource: source, context: .init(intent: .canonicalRangeProbe(target, trackIndex: 0)))
        let track = try XCTUnwrap(snapshot.tracks.first)
        XCTAssertEqual(track.samples.count, 3)
        print("Virtual file metadata reads: \(source.bytesRead) bytes / \(source.fileLength) bytes")
        XCTAssertNotNil(snapshot.parsedCoverage)
        XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackHead ?? false)
        XCTAssertTrue(snapshot.parsedCoverage?.reachesTrackTail ?? false)
        XCTAssertLessThan(source.bytesRead, 256 * 1024)
        XCTAssertGreaterThan(source.fileLength, 70_000_000_000)
    }

    // MARK: - Extracted seek components
}
