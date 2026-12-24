import XCTest
import MediaCore
import CoreMedia
import AudioToolbox
import MediaExtension
@testable import MKV

extension ReaderTests {
    private func chromaLocations(
        _ metadata: MKVVideoBitstreamMetadata, defaultsToLeft: Bool = false
    ) throws -> (top: String?, bottom: String?) {
        let extensions = MKVVideoFormatDescriptionSupport.videoExtensions(
            from: metadata, includeHDRMetadata: false, defaultsToLeftChromaSiting: defaultsToLeft)
        var output: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_HEVC, width: 64, height: 64,
            extensions: extensions as CFDictionary, formatDescriptionOut: &output), noErr)
        let format = try XCTUnwrap(output)
        return (CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ChromaLocationTopField) as? String,
                CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ChromaLocationBottomField) as? String)
    }

    func testMatroskaVideoFormatFallsBackToBitstreamChromaLocation() throws {
        let expected: [CFString] = [
            kCMFormatDescriptionChromaLocation_Left, kCMFormatDescriptionChromaLocation_Center,
            kCMFormatDescriptionChromaLocation_TopLeft, kCMFormatDescriptionChromaLocation_Top,
            kCMFormatDescriptionChromaLocation_BottomLeft, kCMFormatDescriptionChromaLocation_Bottom
        ]
        for (type, location) in expected.enumerated() {
            var metadata = MKVVideoBitstreamMetadata(confidence: .definitive)
            metadata.chromaFormat = 1
            metadata.bitstreamChromaLocationTop = type
            metadata.bitstreamChromaLocationBottom = type
            let tags = try chromaLocations(metadata)
            XCTAssertEqual(tags.top, location as String)
            XCTAssertEqual(tags.bottom, location as String)
        }

        var untagged = MKVVideoBitstreamMetadata(confidence: .definitive)
        XCTAssertNil(try chromaLocations(untagged).top, "no siting anywhere stays untagged")
        untagged.bitstreamChromaLocationTop = 6
        XCTAssertNil(try chromaLocations(untagged).top, "reserved codes are ignored")
        untagged.bitstreamChromaLocationTop = 0
        untagged.chromaFormat = 2
        XCTAssertNil(try chromaLocations(untagged).top, "siting is only meaningful for 4:2:0")

        var unsignalled = MKVVideoBitstreamMetadata(confidence: .definitive)
        unsignalled.chromaFormat = 1
        XCTAssertEqual(try chromaLocations(unsignalled, defaultsToLeft: true).top,
                       kCMFormatDescriptionChromaLocation_Left as String, "unsignalled H.264/HEVC 4:2:0 is left sited")
        XCTAssertNil(try chromaLocations(unsignalled).top, "other codecs keep no default")
        unsignalled.chromaFormat = nil
        XCTAssertNil(try chromaLocations(unsignalled, defaultsToLeft: true).top, "unknown chroma format gets no default")
    }

    func testMatroskaChromaSitingElementsOverrideBitstreamChromaLocation() throws {
        var metadata = MKVVideoBitstreamMetadata(confidence: .definitive)
        metadata.chromaFormat = 1
        metadata.bitstreamChromaLocationTop = 0
        metadata.bitstreamChromaLocationBottom = 0
        metadata.chromaSitingHorz = 2
        metadata.chromaSitingVert = 2
        let tags = try chromaLocations(metadata)
        XCTAssertEqual(tags.top, kCMFormatDescriptionChromaLocation_Center as String)
        XCTAssertEqual(tags.bottom, kCMFormatDescriptionChromaLocation_Center as String)
    }

    func testMatroskaVideoFormatEmitsColourTagsAndGammaLevel() throws {
        var metadata = MKVVideoBitstreamMetadata(confidence: .definitive)
        metadata.colorPrimariesCode = 5
        metadata.transferCharacteristicsCode = 5
        metadata.matrixCoefficientsCode = 7
        let extensions = MKVVideoFormatDescriptionSupport.videoExtensions(from: metadata, includeHDRMetadata: false)
        var output: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_H264, width: 64, height: 64,
            extensions: extensions as CFDictionary, formatDescriptionOut: &output), noErr)
        let format = try XCTUnwrap(output)
        func tag(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(format, extensionKey: key) as? String }
        XCTAssertEqual(tag(kCMFormatDescriptionExtension_ColorPrimaries),
                       kCMFormatDescriptionColorPrimaries_EBU_3213 as String)
        XCTAssertEqual(tag(kCMFormatDescriptionExtension_TransferFunction),
                       kCMFormatDescriptionTransferFunction_UseGamma as String)
        XCTAssertEqual(tag(kCMFormatDescriptionExtension_YCbCrMatrix),
                       kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995 as String)
        XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_GammaLevel)
                       as? Double, 2.8)
    }

    func testAudioTrackCadenceUsesMP3VersionAndExplicitSBROutputRate() throws {
        func element(_ id: [UInt8], _ data: Data) -> Data {
            Data(id) + Data([0x80 | UInt8(data.count)]) + data
        }
        func float(_ value: Float) -> Data {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { Data($0) }
        }
        func track(_ codec: String, rate: Float, outputRate: Float? = nil, cookie: Data? = nil) throws -> EBMLTrackParser.TrackDescriptor {
            var audio = element([0xb5], float(rate))
            if let outputRate { audio += element([0x78, 0xb5], float(outputRate)) }
            var entry = element([0xd7], Data([1])) + element([0x83], Data([2]))
                + element([0x86], Data(codec.utf8)) + element([0xe1], audio)
            if let cookie { entry += element([0x63, 0xa2], cookie) }
            return try XCTUnwrap(EBMLTrackParser().parseTracks(data: element([0xae], entry)).first)
        }
        XCTAssertEqual(try track("A_PCM/INT/LIT", rate: 44_100).channels, 1, "An omitted Channels means mono")
        for rate: Float in [8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000] {
            let mp3 = try track("A_MPEG/L3", rate: rate)
            XCTAssertEqual(mp3.samplesPerFrame, rate <= 24_000 ? 576 : 1152, "Rate \(rate)")
        }

        // AOT 5, 24 kHz core, stereo, 48 kHz output, AAC LC with 1024 core samples.
        let cookie = Data([0x2b, 0x11, 0x88, 0x00])
        for outputRate: Float? in [nil, 48_000] {
            let aac = try track("A_AAC", rate: 24_000, outputRate: outputRate, cookie: cookie)
            XCTAssertEqual(aac.sampleRate, 48_000)
            XCTAssertEqual(aac.samplesPerFrame, 2048)
        }
        let synthesized = try XCTUnwrap(AACAudioSpecificConfigParser.synthesize(
            codecName: "A_AAC/MPEG4/LC/SBR", sampleRateValue: 48_000, channelsValue: 2))
        XCTAssertEqual(synthesized, cookie)
    }

    func testImplausibleSampleRatesCountAsMissing() throws {
        func element(_ id: [UInt8], _ data: Data) -> Data { Data(id) + Data([0x80 | UInt8(data.count)]) + data }
        for rate in [1e300, 1e-300, Double(Int64.max), .infinity, .nan] {
            let bits = withUnsafeBytes(of: rate.bitPattern.bigEndian) { Data($0) }
            let audio = element([0xb5], bits) + element([0x78, 0xb5], bits)
            let entry = element([0xd7], Data([1])) + element([0x83], Data([2]))
                + element([0x86], Data("A_AAC".utf8)) + element([0xe1], audio)
            let track = try XCTUnwrap(EBMLTrackParser().parseTracks(data: element([0xae], entry)).first)
            XCTAssertNil(track.sampleRate)
            XCTAssertNil(track.samplingFrequency)
        }
        XCTAssertNotNil(AACAudioSpecificConfigParser.synthesize(
            codecName: "A_AAC", sampleRateValue: 1e300, channelsValue: 2))
    }

    func testSegmentDurationUsesTimestampScaleInEitherOrder() async throws {
        func element(_ id: [UInt8], _ data: Data) -> Data {
            Data(id) + Data([0x80 | UInt8(data.count)]) + data
        }
        let ebml = element([0x1a, 0x45, 0xdf, 0xa3], element([0x42, 0x82], Data("matroska".utf8)))
        let entry = element([0xd7], Data([1])) + element([0x83], Data([2]))
            + element([0x86], Data("A_AC3".utf8))
        let tracks = element([0x16, 0x54, 0xae, 0x6b], element([0xae], entry))
        let cluster = element([0x1f, 0x43, 0xb6, 0x75],
            element([0xe7], Data([0])) + element([0xa3], Data([0x81, 0, 0, 0x80, 1])))
        let duration = element([0x44, 0x89], withUnsafeBytes(of: Float(500).bitPattern.bigEndian) { Data($0) })
        let scale = element([0x2a, 0xd7, 0xb1], Data([0x3d, 0x09, 0x00])) // 4 ms per tick
        for contents in [duration + scale, scale + duration] {
            let info = element([0x15, 0x49, 0xa9, 0x66], contents)
            let file = ebml + element([0x18, 0x53, 0x80, 0x67], info + tracks + cluster)
            let source = SparseByteSource(length: Int64(file.count), segments: [(0, file)])
            let snapshot = try await MKVUnifiedIndexer().load(byteSource: source, context: .init(intent: .header))
            XCTAssertEqual(snapshot.containerMetadata.durationSeconds, 2)
        }
    }

    func testInvisibleVideoKeepsDecodeSamplesAndSuppressesDisplay() async throws {
        // One visible frame followed by an invisible fixed-size lace.
        let payload = Data([0xe7, 0x81, 0, 0xa3, 0x85, 0x81, 0, 0, 0x80, 1,
                            0xa3, 0x87, 0x81, 0, 40, 0x0c, 1, 2, 3])
        let execution = EBMLSampleExecutionContext(timecodeScale: 1_000_000,
            trackInfo: [1: .init(type: .video, isAAC: false, frameDuration: 40_000_000,
                                sampleRate: nil, samplesPerFrame: nil, codec: "V_VP9")],
            streamingBufferSize: 1, indexingContext: nil, clusterMetadataCache: EBMLClusterMetadataCache())
        var raw: [MKVSampleModel] = []
        try await EBMLClusterExecutor(execution: execution).parseClusterData(payload, absoluteStart: 0) { _, sample in
            raw.append(sample)
        }
        XCTAssertEqual(raw.map(\.isInvisible), [false, true, true])
        let video = model(raw, depth: 0)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: video, atEnd: true, atHead: true)
        let current = cursor(MKVTrackReader(trackModel: video, revision: 1), samples: records)
        let view = try XCTUnwrap(current.preparedView)
        XCTAssertEqual(view.projection.records.map(\.customDelivery), [false, true, true])

        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264,
            width: 1920, height: 1080, extensions: nil, formatDescriptionOut: &format), noErr)
        let buffer = try MKVAudioSampleBufferBuilder.makeCompressedBuffer(
            packets: records, data: Data([1, 2, 3]), format: XCTUnwrap(format), timescale: 1_000_000_000)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[String: Bool]])
        XCTAssertEqual(attachments.map { $0[kCMSampleAttachmentKey_DoNotDisplay as String] ?? false }, [false, true, true])
    }

    func testInlineDurationHeadersRemainIndependentAcrossAllLacingModes() async throws {
        func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + Data([UInt8(payload.count) | 0x80]) + payload }
        for opus in [true, false] {
            let first = opus ? Data([0, 0xaa]) : Data([0x0b, 0x77, 0, 7, 0, 0x80]) + Data(count: 10)
            let second = opus ? Data([8, 0xbb]) : Data([0x0b, 0x77, 0, 7, 0x30, 0x80]) + Data(count: 10)
            for mode in 1...3 {
                let lace = Data([1]) + (mode == 2 ? Data() : Data([UInt8(first.count) | (mode == 3 ? 0x80 : 0)]))
                let block = Data([0x81, 0, 0, UInt8(0x80 | mode << 1)]) + lace + first + second
                let payload = element([0xe7], Data([0])) + element([0xa3], block)
                let execution = EBMLSampleExecutionContext(timecodeScale: 1_000_000,
                    trackInfo: [1: .init(type: .audio, isAAC: false, frameDuration: nil,
                        sampleRate: 48_000, samplesPerFrame: nil, codec: opus ? "A_OPUS" : "A_EAC3")],
                    streamingBufferSize: 1, indexingContext: nil, clusterMetadataCache: EBMLClusterMetadataCache())
                var resident: [MKVSampleModel] = []
                try await EBMLClusterExecutor(execution: execution).parseClusterData(payload, absoluteStart: 0) { _, sample in resident.append(sample) }
                let source = SparseByteSource(length: Int64(payload.count), segments: [(0, payload)])
                let streamed = try await EBMLClusterExecutor(execution: execution).parseClusterDescriptor(
                    .init(elementOffset: 0, payloadOffset: 0, payloadSize: payload.count), byteSource: source)
                XCTAssertEqual(streamed[1], resident)
                XCTAssertEqual(resident.count, 2)
                XCTAssertEqual(resident[0].duration ?? 0, opus ? 0.010 : 256.0 / 48_000, accuracy: 1e-9)
                XCTAssertEqual(resident[1].duration ?? 0, opus ? 0.020 : 0.032, accuracy: 1e-9)
                XCTAssertEqual(resident[1].pts, resident[0].duration ?? 0, accuracy: 1e-9)
            }
        }
    }

    func testUnifiedParserRejectsTimestampOverflowAndTruncatedHeaders() async throws {
        func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + Data([UInt8(payload.count) | 0x80]) + payload }
        let execution = EBMLSampleExecutionContext(timecodeScale: 1_000_000,
            trackInfo: [1: .init(type: .audio, isAAC: false, frameDuration: 40_000_000,
                sampleRate: nil, samplesPerFrame: nil, codec: "A_AC3")],
            streamingBufferSize: 1, indexingContext: nil, clusterMetadataCache: EBMLClusterMetadataCache())
        let executor = EBMLClusterExecutor(execution: execution)
        for timecode in [Data(repeating: 0xff, count: 8), Data([0x7f]) + Data(repeating: 0xff, count: 7)] {
            let payload = element([0xe7], timecode) + element([0xa3], Data([0x81, 0, 1, 0x80, 1]))
            await assertThrowsAsync { try await executor.parseClusterData(payload, absoluteStart: 0) { _, _ in XCTFail("Invalid sample must remain private") } }
        }
        for header in [Data(), Data([0x81]), Data([0x81, 0]), Data([0x81, 0, 0])] {
            let payload = element([0xe7], Data([0])) + element([0xa3], header)
            await assertThrowsAsync { try await executor.parseClusterData(payload, absoluteStart: 0) { _, _ in XCTFail("Truncated block must remain private") } }
        }
        let overflowingLace = Data([0x81, 0, 0, 0x86, 255, 0x01]) + Data(repeating: 0xff, count: 7)
            + Data(repeating: 0x81, count: 254) + Data([1])
        // Large lace declarations fail bounds validation without allocating their payload sizes.
        let source = SparseByteSource(length: Int64(overflowingLace.count), segments: [(0, overflowingLace)])
        let reader = EBMLStreamingRangeReader(byteSource: source, start: 4, length: overflowingLace.count - 4, bufferSize: 1)
        await assertThrowsAsync { _ = try await EBMLBlockParsingHelpers.splitFrameSizesStreaming(reader: reader,
            payloadEnd: Int64(overflowingLace.count), lacingMode: 3) }
    }

    func testReusableMetadataMergeKeepsIndependentRecoveryAndBuilderOwnership() async throws {
        let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: "hevc-closed", withExtension: "mkv"))
        let data = try Data(contentsOf: url)
        let source = SparseByteSource(length: Int64(data.count), segments: [(0, data)])
        let indexer = MKVUnifiedIndexer()
        _ = try await indexer.load(byteSource: source, context: .init(intent: .header))
        let initial = try XCTUnwrap(indexer.exportReusableState(for: source))
        var completed = initial.ebmlState
        completed.trackBuilders = completed.trackBuilders.mapValues { $0.structuralClone() }
        let recovered = try XCTUnwrap(completed.trackBuilders.values.first)
        recovered.videoMetadata = MKVVideoBitstreamMetadata(confidence: .definitive)
        recovered.effectiveExtradata = Data([1, 2, 3])
        recovered.codecConfigSource = .bitstreamHydrated
        let merged = initial.mergingMetadata(from: .init(ebmlState: completed))
        let track = try XCTUnwrap(merged.ebmlState.trackBuilders.values.first)
        XCTAssertNotNil(track.videoMetadata)
        XCTAssertEqual(track.effectiveExtradata, Data([1, 2, 3]))
        XCTAssertEqual(track.codecConfigSource, .bitstreamHydrated)
        XCTAssertNil(initial.ebmlState.trackBuilders.values.first?.videoMetadata)
        track.effectiveExtradata = Data([4])
        XCTAssertEqual(recovered.effectiveExtradata, Data([1, 2, 3]))
    }

    func testChunkValidationRejectsUnorderedOffsetsAndWindowKeepsImmutableIdentity() throws {
        let raw = samples([0, 0.04, 0.08])
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true)
        let unordered = [canonical[2], canonical[0], canonical[1], canonical[1]]
        let chunk = MKVSampleChunk(source: .parsed,
            tracks: [.init(trackIndex: 0, samples: unordered, reachesTrackHead: true, reachesTrackTail: true)])
        XCTAssertThrowsError(try MKVSampleTimingValidation.validateChunk(chunk))
        let valid = MKVSampleChunk(source: .parsed,
            tracks: [.init(trackIndex: 0, samples: canonical, reachesTrackHead: true, reachesTrackTail: true)])
        try MKVSampleTimingValidation.validateChunk(valid)
        let store = MKVCursorWindowStore()
        store.ingest(valid, requestedTrackIndex: 0)
        let window = try XCTUnwrap(store.contiguousWindow(for: 0, around: 0, timeline: .decode))
        XCTAssertEqual(window.samplesByOffset, canonical)
        XCTAssertTrue(window.records === valid.tracks[0].records)
        store.ingest(valid, requestedTrackIndex: 0)
        let repeated = try XCTUnwrap(store.contiguousWindow(for: 0, around: 0, timeline: .decode))
        XCTAssertTrue(repeated.records === window.records)
    }

    func testCanonicalOverlapRejectsPayloadSyncAndConfigurationChangesAtomically() throws {
        let raw = samples([0, 0.04, 0.08, 0.12])
        var track = model(raw, depth: 0)
        track.extradata = Data([1, 2]); track.effectiveExtradata = nil
        let input = snapshot(track, range: 0..<1000, head: true, tail: true)
        let page = try MKVCanonicalTimelineStore.prepare(input, trackIndex: 0)
        let store = MKVCanonicalTimelineStore()
        let published = try store.install(page)
        let originalBytes = store.residentBytes
        for field in 0..<3 {
            var changed = page.chunk
            switch field {
            case 0: changed.tracks[0].samples[1].size += 1
            case 1: changed.tracks[0].samples[1].keyframe.toggle()
            default: changed.tracks[0].samples[1].hasCanonicalTiming = false
            }
            XCTAssertThrowsError(try store.install(.init(raw: page.raw, chunk: changed)))
            XCTAssertEqual(store.resolutionCount, 1)
            XCTAssertEqual(store.residentBytes, originalBytes)
            XCTAssertEqual(try store.cachedChunk(for: 0..<1000, trackIndex: 0)?.tracks[0].samples, published.tracks[0].samples)
        }
        var changed = input
        changed.tracks[0].extradata = Data([3, 4])
        XCTAssertThrowsError(try store.ingest(changed, trackIndex: 0))
        XCTAssertEqual(store.resolutionCount, 1)
    }

    func testImmutableAnalysisIdentityIncludesSliceAndContentLifetime() throws {
        let raw = samples((0..<16).map { Double($0) * 0.04 })
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true)
        let records = MKVSampleRecords(samples: canonical)
        let cache = MKVCursorAnalysisCache(maximumBytes: 100_000, maximumEntries: 2)
        let full = cache.analysis(records: records)
        XCTAssertTrue(full === cache.analysis(records: records))
        let partial = cache.analysis(records: records, range: 2..<8)
        XCTAssertTrue(partial === cache.analysis(records: records, range: 2..<8))
        XCTAssertEqual(partial.samples, Array(canonical[2..<8]))
        var changed = canonical
        changed[6].size += 1
        let replacement = cache.analysis(records: MKVSampleRecords(samples: changed))
        XCTAssertFalse(full === replacement)
        XCTAssertEqual(replacement.samples, changed)
        XCTAssertEqual(full.samples, canonical) // Eviction cannot invalidate live analysis.
        var slice = MKVSampleChunk.TrackSlice(trackIndex: 0, samples: canonical)
        let originalIdentity = slice.records
        slice.samples[6].trimEndNanoseconds = 1
        XCTAssertFalse(originalIdentity === slice.records)
        XCTAssertEqual(originalIdentity.samples, canonical)
        let changedAnalysis = cache.analysis(records: slice.records)
        XCTAssertEqual(changedAnalysis.samples[6].trimEndNanoseconds, 1)
    }

    func testRawHydrationWarmsCanonicalMetadataWithoutPublishingTiming() async throws {
        let fixture = try await sequentialClusterFixture(count: 3)
        let base = ControlledMetadataSource(data: fixture.data)
        let source = MKVBufferedByteSource(base: base, maximumBytes: 0)
        let coordinator = MKVFormatReader.IndexingCoordinator(byteSource: source, asyncEnabled: true, probeBudget: .default)
        let range: Range<Int64> = 0..<source.fileLength
        let raw = try await coordinator.requestTrackMetadata(range, trackIndex: 0)
        XCTAssertEqual(raw.tracks[0].samples, fixture.samples)
        XCTAssertTrue(raw.tracks[0].samples.allSatisfy { !$0.hasCanonicalTiming && $0.dts == nil })
        let before = base.requests().count
        let initialStats = await coordinator.refillCacheState()
        XCTAssertEqual(initialStats.resolutions, 0)
        let chunk = try await coordinator.requestCanonicalChunk(range, trackIndex: 0)
        XCTAssertTrue(chunk.tracks[0].samples.allSatisfy(\.hasCanonicalTiming))
        XCTAssertEqual(chunk.tracks[0].samples.map(\.pts), fixture.samples.map(\.pts))
        XCTAssertEqual(base.requests().count, before)
        await coordinator.cancelAll()
    }

    func testHEVCMetadataRecoveryPrecedesCanonicalPublication() async throws {
        let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: "hevc-closed", withExtension: "mkv"))
        let fixture = try Data(contentsOf: url)
        let originalSource = SparseByteSource(length: Int64(fixture.count), segments: [(0, fixture)])
        let header = try await MKVUnifiedIndexer().load(byteSource: originalSource, context: .init(intent: .header))
        let config = try XCTUnwrap(header.tracks.first?.extradata)
        var packet = Data(), position = 23
        for _ in 0..<Int(config[22]) {
            let type = config[position] & 63
            let count = Int(config[position + 1]) << 8 | Int(config[position + 2]); position += 3
            for _ in 0..<count {
                let length = Int(config[position]) << 8 | Int(config[position + 1]); position += 2
                if [32, 33, 34].contains(type) {
                    packet.append(contentsOf: [0, 0, UInt8(length >> 8), UInt8(length & 255)])
                    packet.append(config.subdata(in: position..<(position + length)))
                }
                position += length
            }
        }
        func bytes(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        func element(_ id: [UInt8], _ payload: Data) -> Data {
            Data(id) + bytes(UInt64(payload.count) | (UInt64(1) << 56), 8) + payload
        }
        var incomplete = Data(config.prefix(23)); incomplete[22] = 0; incomplete[21] |= 3
        let entry = element([0xd7], Data([1])) + element([0x83], Data([1]))
            + element([0x86], Data("V_MPEGH/ISO/HEVC".utf8)) + element([0x63, 0xa2], incomplete)
            + element([0x23, 0xe3, 0x83], bytes(40_000_000, 8))
        let tracks = element([0x16, 0x54, 0xae, 0x6b], element([0xae], entry))
        var payload = element([0xe7], Data([0]))
        for index in 0..<16 {
            payload += element([0xa3], Data([0x81]) + bytes(UInt64(index * 40), 2) + Data([0x80]) + packet)
        }
        let file = element([0x1a, 0x45, 0xdf, 0xa3], element([0x42, 0x82], Data("matroska".utf8)))
            + element([0x18, 0x53, 0x80, 0x67], tracks + element([0x1f, 0x43, 0xb6, 0x75], payload))
        let source = SparseByteSource(length: Int64(file.count), segments: [(0, file)])
        let coordinator = MKVFormatReader.IndexingCoordinator(byteSource: source, asyncEnabled: true, probeBudget: .default)
        let range: Range<Int64> = 0..<source.fileLength
        await assertThrowsAsync { _ = try await coordinator.requestCanonicalChunk(range, trackIndex: 0) }
        let hydrated = try await coordinator.requestTrackMetadata(range, trackIndex: 0)
        let track = try XCTUnwrap(hydrated.tracks.first)
        XCTAssertTrue(MKVCodecReadinessPolicy.hasCompleteHEVCParameterSets(extradata: track.effectiveExtradata))
        XCTAssertNotNil(track.maxReorderFrames)
        XCTAssertTrue(track.samples.allSatisfy { !$0.hasCanonicalTiming && $0.dts == nil })
        let chunk = try await coordinator.requestCanonicalChunk(range, trackIndex: 0)
        XCTAssertFalse(chunk.tracks[0].samples.isEmpty)
        XCTAssertTrue(chunk.tracks[0].samples.allSatisfy(\.hasCanonicalTiming))
        await coordinator.cancelAll()
    }

    func testPCMPayloadDurationAndUnqualifiedOpusDuration() throws {
        var raw = samples([0, 0.01, 0.03])
        for i in raw.indices { raw[i].duration = nil; raw[i].size = [2880, 5760, 1440][i] }
        var track = model(raw, depth: 0, type: .audio)
        track.codec = "A_PCM/INT/LIT"; track.frameDuration = nil
        track.sampleRate = 48000; track.channels = 2; track.audioBitDepth = 24
        let resolved = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true)
        XCTAssertEqual(resolved.map(\.duration), [0.01, 0.02, 0.005])
        raw[2].size = 1439
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true))
        XCTAssertNil(MKVAudioFormatPolicy.samplesPerFrame(codecID: "A_OPUS", sampleRate: nil, aacConfig: nil))
        XCTAssertNil(MKVAudioFormatPolicy.samplesPerFrame(codecID: "A_PCM/INT/LIT", sampleRate: nil, aacConfig: nil))
        track.codec = "A_OPUS"; track.samplesPerFrame = 960
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true))
    }

    func testSignedPaddingNeverFailsAClusterAndTrimsOnlyOpus() async throws {
        func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + Data([UInt8(payload.count) | 0x80]) + payload }
        for codec in ["A_AAC", "A_AC3", "A_OPUS"] {
            for padding: Int64 in [-5_000_000, 5_000_000] {
                let encoded = Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: UInt64(bitPattern: padding) >> ($0 * 8)) })
                // BlockDuration excludes the padding, as FFmpeg writes it.
                let group = element([0xA0], element([0xA1], Data([0x81, 0, 0, 0, 0x08]))
                    + element([0x9B], Data([15])) + element([0x75, 0xA2], encoded))
                let payload = element([0xE7], Data([0])) + group
                let cluster = element([0x1F, 0x43, 0xB6, 0x75], payload)
                let source = SparseByteSource(length: Int64(cluster.count), segments: [(0, cluster)])
                let execution = EBMLSampleExecutionContext(timecodeScale: 1_000_000,
                    trackInfo: [1: .init(type: .audio, isAAC: codec == "A_AAC", frameDuration: nil,
                                        sampleRate: 48000, samplesPerFrame: 960, codec: codec)],
                    streamingBufferSize: 16384, indexingContext: nil, clusterMetadataCache: EBMLClusterMetadataCache())
                let executor = EBMLClusterExecutor(execution: execution)
                for path in 0..<3 {
                    var samples: [MKVSampleModel] = []
                    switch path {
                    case 0:
                        let reader = EBMLReader(byteSource: source); reader.seek(to: 5)
                        try await executor.parseBufferedCluster(reader: reader, size: payload.count) { samples.append($1) }
                    case 1:
                        let parsed = try await executor.parseClusterDescriptor(
                            .init(elementOffset: 0, payloadOffset: 5, payloadSize: payload.count), byteSource: source)
                        samples = parsed[1] ?? []
                    default:
                        _ = try await executor.parseUnknownSizedClusterStreaming(clusterDataStart: 5, byteSource: source) { samples.append($1) }
                    }
                    XCTAssertEqual(samples.count, 1, "\(codec) path \(path)")
                    XCTAssertEqual(samples.first?.duration, 0.02, "\(codec) path \(path)")
                    let trimmed: Int64 = codec == "A_OPUS" ? 5_000_000 : 0
                    XCTAssertEqual(samples.first?.trimStartNanoseconds, padding < 0 ? trimmed : 0)
                    XCTAssertEqual(samples.first?.trimEndNanoseconds, padding > 0 ? trimmed : 0)
                }
            }
        }
    }

    func testTrackContentEncodingAcceptsHeaderStrippingAndSkipsIncompatibleTracks() throws {
        func element(_ id: [UInt8], _ payload: Data) -> Data {
            Data(id) + Data([UInt8(payload.count) | 0x80]) + payload
        }
        let base = element([0xD7], Data([1])) + element([0x83], Data([2])) +
            element([0x86], Data("A_AC3".utf8))
        let header = Data([0x0b, 0x77])
        let compression = element([0x50, 0x34],
            element([0x42, 0x54], Data([3])) + element([0x42, 0x55], header))
        func encoding(_ fields: Data) -> Data { element([0x62, 0x40], fields) }
        func track(_ encodings: Data) -> Data {
            element([0xAE], base + element([0x6D, 0x80], encodings))
        }

        let parser = EBMLTrackParser()
        let video = element([0xAE], element([0xD7], Data([2])) + element([0x83], Data([1])) +
            element([0x86], Data("V_MPEG4/ISO/AVC".utf8)))
        XCTAssertEqual(try parser.parseTracks(data: track(encoding(compression))).first?.strippedHeader, header)
        for unsupported in [
            encoding(element([0x50, 0x34], Data())), // Default algorithm is zlib.
            encoding(element([0x50, 0x33], Data([1])) + element([0x50, 0x35], Data())),
            encoding(element([0x50, 0x32], Data([3])) + compression),
            encoding(compression) + encoding(compression)
        ] {
            let incompatible = track(unsupported)
            XCTAssertEqual(try parser.parseTracks(data: incompatible + video).map(\.trackNumber), [2])
            XCTAssertThrowsError(try parser.parseTracks(data: incompatible)) {
                guard case MKVProviderError.unsupported = $0 else {
                    return XCTFail("Expected unsupported ContentEncoding, got \($0)")
                }
            }
        }
    }

    /// Fuzzer regression (Scripts/Fuzz): out-of-range Video integers trapped on conversion.
    func testOutOfRangeVideoIntegersAreRejectedNotTrapped() throws {
        func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + Data([UInt8(payload.count) | 0x80]) + payload }
        let huge = Data(repeating: 0xFF, count: 8)
        for field in [[0xB0], [0xBA], [0x9A], [0x9D]] as [[UInt8]] {  // width, height, interlaced, field order
            let entry = element([0xAE], element([0xD7], Data([1])) + element([0x83], Data([1]))
                + element([0x86], Data("V_MPEGH/ISO/HEVC".utf8)) + element([0xE0], element(field, huge)))
            do {
                let tracks = try EBMLTrackParser().parseTracks(data: entry)
                XCTAssertTrue(tracks.isEmpty, "field \(field) accepted an out-of-range value")
            } catch MKVProviderError.invalidData {
            }
        }
    }

    func testOpusPrerollAcceptedAndOtherCodecPrerollRejected() throws {
        func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + Data([UInt8(payload.count) | 0x80]) + payload }
        let base = element([0xD7], Data([1])) + element([0x83], Data([2])) + element([0x86], Data("A_OPUS".utf8))
        let valid = element([0xAE], base)
        XCTAssertEqual(try EBMLTrackParser().parseTracks(data: valid).count, 1)
        let preroll = element([0xAE], base + element([0x56, 0xBB], Data([1])))
        // An otherwise valid track must not cause the affected track to disappear silently.
        XCTAssertEqual(try EBMLTrackParser().parseTracks(data: valid + preroll).count, 2)
        let other = element([0xAE], element([0xD7], Data([1])) + element([0x83], Data([2])) + element([0x86], Data("A_AAC".utf8))
                            + element([0x56, 0xBB], Data([1])))
        XCTAssertThrowsError(try EBMLTrackParser().parseTracks(data: valid + other))
        var track = model(samples([0, 0.04]), depth: 0, type: .audio); track.seekPreRoll = 0.08
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: track.samples, model: track, atEnd: true))
        for delay in [Double.nan, .infinity, -0.01, 1e20] {
            track.seekPreRoll = nil; track.codecDelay = delay
            XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: track.samples, model: track, atEnd: true))
        }
    }

    func testOpusTOCDurationsAndInvalidCounts() throws {
        for config in 0..<32 {
            let milliseconds: Double = config >= 16 ? 2.5 * Double(1 << (config & 3))
                : config >= 12 ? Double(10 << (config & 1)) : [10, 20, 40, 60][config & 3]
            for (code, count) in [(0, 1), (1, 2), (2, 2), (3, 2)] {
                XCTAssertEqual(try EBMLBlockParsingHelpers.opusDuration(header: Data([UInt8(config << 3 | code), UInt8(count)])),
                               milliseconds * Double(count) / 1000)
            }
        }
        for bytes: [UInt8] in [[], [3], [3, 0], [3, 63], [UInt8(3 << 3 | 3), 3]] {
            XCTAssertThrowsError(try EBMLBlockParsingHelpers.opusDuration(header: Data(bytes)))
        }
    }

    func testOpusPaddingAcrossLacesAndHeadPriming() throws {
        var raw = samples([0, 0.020, 0.030])
        for i in raw.indices { raw[i].duration = [0.020, 0.010, 0.040][i]; raw[i].keyframe = true }
        let start = try EBMLBlockParsingHelpers.applyingPadding(-25_000_000, to: raw)
        XCTAssertEqual(start.map(\.trimStartNanoseconds), [20_000_000, 5_000_000, 0])
        let end = try EBMLBlockParsingHelpers.applyingPadding(45_000_000, to: raw)
        XCTAssertEqual(end.map(\.trimEndNanoseconds), [0, 5_000_000, 40_000_000])
        XCTAssertEqual(end.map(\.duration), raw.map(\.duration))
        for padding: Int64 in [Int64.min, 70_000_001, -70_000_001] {
            XCTAssertThrowsError(try EBMLBlockParsingHelpers.applyingPadding(padding, to: raw))
        }
        var track = model(raw, depth: 0, type: .audio)
        track.codec = "A_OPUS"; track.codecDelay = 0.0065; track.seekPreRoll = 0.08
        let head = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        XCTAssertEqual(head.map(\.trimStartNanoseconds), [6_500_000, 0, 0])
        XCTAssertEqual(head.map(\.duration), raw.map(\.duration))
        XCTAssertEqual(head.map(\.pts), [-0.0065, 0.0135, 0.0235])
        var padded = raw; padded[0].trimStartNanoseconds = 20_000_000
        let combined = try MKVAudioTimingPolicy.addingInitialTrim(6_500_000, to: padded)
        XCTAssertEqual(combined.map(\.trimStartNanoseconds), [20_000_000, 6_500_000, 0])
        let middle = try MKVCanonicalTimelineStore.resolve(samples: Array(raw.dropFirst()), model: track, atEnd: true)
        XCTAssertEqual(middle.map(\.trimStartNanoseconds), [0, 0])
        let reader = MKVTrackReader(trackModel: track, revision: 1)
        let first = cursor(reader, samples: head)
        let second = cursor(reader, samples: head, index: 1)
        XCTAssertTrue(first.syncInfo.sampleIsFullSync.boolValue)
        XCTAssertTrue(second.syncInfo.sampleIsFullSync.boolValue) // Native Opus seek refresh is best effort.
        XCTAssertEqual(second.presentationTimeStamp.value, Int64((0.0135 * Double(second.presentationTimeStamp.timescale)).rounded()))
    }

    func testPresentationDelayGivesBackCoreMediaPriming() {
        func delay(_ codecDelay: Double?, _ codec: String, rate: Double = 48_000) -> Double {
            MKVAudioTimingPolicy.presentationDelay(codecDelay: codecDelay, codec: codec, sampleRate: rate, extradata: nil)
        }
        XCTAssertEqual(delay(1024 / 48_000, "A_AAC"), (1024 - 2112) / 48_000, accuracy: 1e-12)
        XCTAssertEqual(delay(256 / 48_000, "A_AC3"), 0, accuracy: 1e-12)
        XCTAssertEqual(delay(256 / 48_000, "A_EAC3"), 0, accuracy: 1e-12)
        XCTAssertEqual(delay(1105 / 48_000, "A_MPEG/L3"), 576 / 48_000, accuracy: 1e-12)
        // Nothing declared, or no Core Media compensation: publish as before.
        XCTAssertEqual(delay(nil, "A_AAC"), 0)
        XCTAssertEqual(delay(0, "A_AC3"), 0)
        XCTAssertEqual(delay(0.088, "A_AAC", rate: 24_000), 0.088)
        XCTAssertEqual(delay(0.044, "A_AAC/MPEG4/LC/SBR"), 0.044)
        XCTAssertEqual(delay(0.0065, "A_OPUS"), 0.0065)
    }

    func testNativeOpusBufferPreservesBytesPacketFramesAndDecodedTrims() throws {
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var format: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &format), noErr)
        var packets = samples([-0.0065, 0.0135])
        for i in packets.indices { packets[i].size = 3; packets[i].duration = 0.02 }
        packets[0].trimStartNanoseconds = 6_500_000
        packets[1].trimEndNanoseconds = 18_833_333
        let bytes = Data([0xfc, 0xff, 0xfe, 0xfc, 0xff, 0xfe])
        let buffer = try MKVAudioSampleBufferBuilder.makeOpusBuffer(packets: packets, data: bytes, format: XCTUnwrap(format))
        XCTAssertEqual(CMSampleBufferGetNumSamples(buffer), 2)
        XCTAssertEqual(CMSampleBufferGetSampleSize(buffer, at: 0), 3)
        XCTAssertEqual(CMSampleBufferGetSampleSize(buffer, at: 1), 3)
        XCTAssertEqual(CMSampleBufferGetDuration(buffer).seconds, 0.04, accuracy: 1e-9)
        XCTAssertEqual(CMSampleBufferGetOutputPresentationTimeStamp(buffer).seconds, 0, accuracy: 1e-9)
        XCTAssertEqual(CMTimeConvertScale(CMSampleBufferGetOutputDuration(buffer), timescale: 48_000, method: .roundHalfAwayFromZero).value, 704)
        let attachment = CMGetAttachment(buffer, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, attachmentModeOut: nil)
        XCTAssertEqual(CMTimeMakeFromDictionary((try XCTUnwrap(attachment) as! CFDictionary)).value, 904)
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
        var copied = Data(count: bytes.count)
        XCTAssertEqual(copied.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0,
            dataLength: bytes.count, destination: $0.baseAddress!) }, noErr)
        XCTAssertEqual(copied, bytes)
        XCTAssertThrowsError(try MKVAudioSampleBufferBuilder.makeOpusBuffer(packets: packets, data: Data(), format: XCTUnwrap(format)))
        var laced = samples([0, 0.02, 0.04]); for i in laced.indices { laced[i].duration = 0.02 }
        laced[0].trimStartNanoseconds = 20_000_000; laced[1].trimStartNanoseconds = 5_000_000
        XCTAssertEqual(try MKVAudioSampleBufferBuilder.trims(for: laced).start, 25_000_000)
        laced[2].trimStartNanoseconds = 1
        XCTAssertThrowsError(try MKVAudioSampleBufferBuilder.trims(for: laced))
        laced[2].trimStartNanoseconds = 0; laced[0].duration = .nan
        XCTAssertThrowsError(try MKVAudioSampleBufferBuilder.trims(for: laced))
    }

    func testOpusTrimMetadataAgreesAcrossClusterExecutors() async throws {
        func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + Data([UInt8(payload.count) | 0x80]) + payload }
        for padding: Int64 in [-5_000_000, 0, 5_000_000] {
            let encoded = Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: UInt64(bitPattern: padding) >> ($0 * 8)) })
            let group = element([0xA0], element([0xA1], Data([0x81, 0, 0, 0, 0xfc, 0xff, 0xfe])) + element([0x75, 0xA2], encoded))
            let payload = element([0xE7], Data([0])) + group
            let cluster = element([0x1F, 0x43, 0xB6, 0x75], payload)
            let source = SparseByteSource(length: Int64(cluster.count), segments: [(0, cluster)])
            let execution = EBMLSampleExecutionContext(timecodeScale: 1_000_000,
                trackInfo: [1: .init(type: .audio, isAAC: false, frameDuration: 40_000_000,
                                    sampleRate: 48000, samplesPerFrame: 960, codec: "A_OPUS")],
                streamingBufferSize: 16384, indexingContext: nil, clusterMetadataCache: EBMLClusterMetadataCache())
            let executor = EBMLClusterExecutor(execution: execution)
            var buffered: [MKVSampleModel] = []
            let reader = EBMLReader(byteSource: source); reader.seek(to: 5)
            try await executor.parseBufferedCluster(reader: reader, size: payload.count) { _, sample in buffered.append(sample) }
            var unknown: [MKVSampleModel] = []
            _ = try await executor.parseUnknownSizedClusterStreaming(clusterDataStart: 5, byteSource: source) { _, sample in unknown.append(sample) }
            let streamed = try await executor.parseClusterDescriptor(.init(elementOffset: 0, payloadOffset: 5, payloadSize: payload.count), byteSource: source)
            XCTAssertEqual(buffered, unknown)
            XCTAssertEqual(buffered, streamed[1])
            let sample = try XCTUnwrap(buffered.first)
            XCTAssertEqual(sample.duration, 0.020) // TOC wins over nominal track duration.
            XCTAssertEqual(sample.trimStartNanoseconds, max(0, -padding))
            XCTAssertEqual(sample.trimEndNanoseconds, max(0, padding))
        }
    }

    func testFractionalVariableDurationDelayedStartAndTerminalProfile() throws {
        for defaultDuration: Int64? in [nil, 41_708_333] {
            var raw = samples([-0.5, -0.458291667, -0.400, 10.0])
            let durations = [1001.0 / 24000, 0.058291667, 0.083416667, 0.020]
            for i in raw.indices { raw[i].duration = durations[i] }
            var track = model(raw, depth: 0); track.frameDuration = defaultDuration
            let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true)
            XCTAssertEqual(full.map(\.pts), raw.map(\.pts)); XCTAssertEqual(full.map(\.duration), raw.map(\.duration))
            XCTAssertEqual(full.map(\.dts), raw.map { Optional($0.pts) })
            raw[3].duration = nil
            let partial = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: false)
            XCTAssertEqual(partial.count, 3)
            if defaultDuration == nil { XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true)) }
            raw[2].pts = raw[1].pts
            XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true))
        }
    }

    func testInvalidSeedFailsDuringAsyncBootstrapBeforeAnalysis() async throws {
        let raw = samples([0, 0.04, 0.08])
        let track = model(raw, depth: 0)
        var invalid = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true)
        invalid[1].dts = .infinity
        let provider = FixtureChunkProvider(samples: invalid, provenTail: true)
        let map = SeekMap(fileLength: 1000, durationSeconds: 0.12, anchorsByTrack: [:], statsByTrack: [:], revision: 1)
        let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: 1000,
                                  chunkProvider: provider, seededSamples: invalid)
        do {
            _ = try await session.bootstrap(.init(trackIndex: 0, timeline: .presentation, targetSeconds: 0,
                snapshotAnchorSeconds: 0, forceReload: false, continuationDirection: nil))
            XCTFail("Invalid seeds must not reach synchronous analysis")
        } catch MKVProviderError.invalidData { }
    }

    func testAudioConfigurationChangesRejectWithoutReplacingPublishedPage() throws {
        let raw = samples([0, 0.04, 0.08])
        var track = model(raw, depth: 0, type: .audio); track.codec = "A_AAC"
        track.sampleRate = 48000; track.channels = 2; track.audioBitDepth = 16
        let original = snapshot(track, range: 0..<1000, head: true, tail: true)
        let store = MKVCanonicalTimelineStore()
        let first = try store.ingest(original, trackIndex: 0)
        for field in 0..<4 {
            var changed = original
            switch field {
            case 0: changed.tracks[0].channels = 1
            case 1: changed.tracks[0].audioBitDepth = 24
            case 2: changed.tracks[0].sampleRate = 44100
            default: changed.tracks[0].codecDelay = 0.025
            }
            let prepared = try MKVCanonicalTimelineStore.prepare(changed, trackIndex: 0)
            XCTAssertThrowsError(try store.install(prepared))
            XCTAssertEqual(store.resolutionCount, 1)
            XCTAssertEqual(try store.cachedChunk(for: 0..<1000, trackIndex: 0)?.tracks[0].samples, first.tracks[0].samples)
        }
    }

    func testTrackFormatPolicyAndPCMFormatConstruction() throws {
        var audio = model([])
        audio.type = .audio; audio.codec = "A_EAC3"; audio.samplesPerFrame = nil
        audio.extradata = nil; audio.effectiveExtradata = nil
        XCTAssertTrue(MKVTrackFormatPolicy.hydrationRequirement(model: audio, mediaType: kCMMediaType_Audio).requireAudioSampleHydration)
        audio.samplesPerFrame = 1536
        XCTAssertFalse(MKVTrackFormatPolicy.hydrationRequirement(model: audio, mediaType: kCMMediaType_Audio).requireAudioSampleHydration)
        audio.samplesPerFrame = nil; audio.extradata = Data([1, 2])
        XCTAssertFalse(MKVTrackFormatPolicy.hydrationRequirement(model: audio, mediaType: kCMMediaType_Audio).requireAudioSampleHydration)
        audio.extradata = nil; audio.samples = samples([0])
        XCTAssertFalse(MKVTrackFormatPolicy.hydrationRequirement(model: audio, mediaType: kCMMediaType_Audio).requireAudioSampleHydration)
        audio.codec = "A_AC3"; audio.samples = []; audio.samplesPerFrame = 1536
        XCTAssertTrue(MKVTrackFormatPolicy.hydrationRequirement(model: audio, mediaType: kCMMediaType_Audio).requireAudioSampleHydration)
        audio.codec = "A_AAC"; audio.samples = []
        XCTAssertFalse(MKVTrackFormatPolicy.hydrationRequirement(model: audio, mediaType: kCMMediaType_Audio).requireAudioSampleHydration)
        var video = model([]); video.codec = "V_MPEGH/ISO/HEVC"; video.extradata = nil; video.effectiveExtradata = nil
        let videoNeeds = MKVTrackFormatPolicy.hydrationRequirement(model: video, mediaType: kCMMediaType_Video)
        XCTAssertTrue(videoNeeds.requireVideoHydration)
        XCTAssertTrue(videoNeeds.requireInBandHEVCParameterHydration)
        XCTAssertFalse(videoNeeds.requireAudioSampleHydration)

        audio.codec = "A_PCM/INT/LIT"; audio.fourcc = "lpcm"; audio.audioBitDepth = 24
        let format = try MKVCodecFormatBuilder.makeAudioFormatDescription(from: .init(
            model: audio, codecName: audio.codec, extradata: nil, parsedAACSampleRate: nil,
            eac3SampleEntryData: nil, sampleRateValue: 48000, channelsValue: 2,
            samplesPerFrameValue: 0, samples: [], rawMagicCookie: nil, wrappedMagicCookie: nil))
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        XCTAssertEqual(asbd.mSampleRate, 48000)
        XCTAssertEqual(asbd.mChannelsPerFrame, 2)
        XCTAssertEqual(asbd.mBitsPerChannel, 24)
        XCTAssertEqual(asbd.mFramesPerPacket, 1)
        XCTAssertEqual(asbd.mBytesPerFrame, 6)
        XCTAssertEqual(asbd.mBytesPerPacket, 6)
        XCTAssertEqual(asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger, kAudioFormatFlagIsSignedInteger)
    }

    func testEAC3PacketDurationAndVariableLacing() async throws {
        func frame(_ code: UInt8, stream: UInt8 = 0) -> Data {
            Data([0x0b, 0x77, stream, 7, code, 0x80]) + Data(repeating: 0, count: 10)
        }
        func duration(_ packet: Data, rate: Double? = nil) async -> Double? {
            await EBMLBlockParsingHelpers.eac3Duration(packetSize: packet.count, sampleRate: rate) { offset in
                packet.dropFirst(offset).prefix(6).reduce(0) { ($0 << 8) | UInt64($1) }
            }
        }
        for (code, blocks) in [1, 2, 3, 6].enumerated() {
            let value = await duration(frame(UInt8(code << 4)), rate: 48_000)
            XCTAssertEqual(value, Double(blocks * 256) / 48_000)
        }
        let halfRate = await duration(frame(0xc0), rate: 24_000)
        XCTAssertEqual(halfRate, 0.064)
        let primary = frame(0x20)
        let dependent = frame(0x20, stream: 0x40)
        let alternateProgram = frame(0x20, stream: 0x08)
        let multiple = await duration(primary + dependent + alternateProgram + primary + dependent)
        XCTAssertEqual(multiple, 0.032)
        for invalid in [Data(), Data(repeating: 0, count: 16), dependent, frame(0xf0),
                        primary + dependent.dropLast(), primary + frame(0x30, stream: 0x40),
                        primary + Data([0])] {
            let value = await duration(invalid)
            XCTAssertNil(value)
        }
        let mismatchedRate = await duration(primary, rate: 44_100)
        XCTAssertNil(mismatchedRate)
        let parsed = ParsedBlockPayload(trackNumber: 1, basePTS: 1, flags: 0, isSimpleBlock: true,
            frameSizes: [16, 16], firstFrameDataOffset: 100)
        let info = EBMLClusterTrackInfo(type: .audio, isAAC: false, frameDuration: nil,
            sampleRate: 48_000, samplesPerFrame: nil, codec: "A_EAC3")
        var result: [MKVSampleModel] = []
        try EBMLBlockParsingHelpers.appendSamples(parsed: parsed, info: info, blockDurationTimecodeTicks: nil,
            timecodeScale: 1_000_000, referenceBlocks: [], discardPaddingNanoseconds: nil,
            packetDurations: [256.0 / 48_000, 0.032], appendSample: { _, sample in result.append(sample) })
        XCTAssertEqual(result.map(\.pts), [1, 1.005333333])
        XCTAssertEqual(result.map(\.duration), [0.005333333, 0.032])
    }

    func testAACSyncExtensionRequiresSBRPresentFlagAndOutputRate() throws {
        let absent = try XCTUnwrap(AACAudioSpecificConfigParser.parse(makeAACSyncExtensionCookie(sbrPresent: false)))
        XCTAssertFalse(absent.hasSBR)
        XCTAssertNil(absent.outputSampleRate)
        XCTAssertEqual(absent.samplesPerFrame, 1024)

        let cookie = makeAACSyncExtensionCookie(sbrPresent: true)
        let present = try XCTUnwrap(AACAudioSpecificConfigParser.parse(cookie))
        XCTAssertTrue(present.hasSBR)
        XCTAssertEqual(present.sampleRate, 24_000)
        XCTAssertEqual(present.outputSampleRate, 48_000)
        XCTAssertEqual(present.samplesPerFrame, 2048)

        let truncated = try XCTUnwrap(AACAudioSpecificConfigParser.parse(cookie.dropLast()))
        XCTAssertFalse(truncated.hasSBR)
        XCTAssertNil(truncated.outputSampleRate)
    }

    func testALACDurationValidatesShiftBitsIndependentlyOfEscapeFlag() {
        XCTAssertEqual(EBMLBlockParsingHelpers.alacDuration(
            header: 0x20_00_06, count: 3, frameLength: 4096, sampleRate: 48_000), 4096.0 / 48_000)
        XCTAssertNil(EBMLBlockParsingHelpers.alacDuration(
            header: 0x20_00_0c, count: 3, frameLength: 4096, sampleRate: 48_000))
    }

    func testAudioIndexerResolvesTerminalAndLacedPacketDurations() async throws {
        func bytes(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        func element(_ id: [UInt8], _ data: Data) -> Data {
            Data(id) + bytes(UInt64(data.count) | (UInt64(1) << 56), 8) + data
        }
        func packet(_ header: [UInt8], size: Int) -> Data {
            Data(header) + Data(repeating: 0, count: size - header.count)
        }
        let ac3 = packet([0x0b, 0x77, 0, 0, 0, 0x40], size: 128)
        let eac3 = packet([0x0b, 0x77, 0, 7, 0x20, 0x80], size: 16)
            + packet([0x0b, 0x77, 0x40, 7, 0x20, 0x80], size: 16)
        let flac = packet([0xff, 0xf8, 0xaa, 8, 0, 0xed], size: 16)
        let shortFLAC = packet([0xff, 0xf8, 0x7a, 8, 0xc2, 0x80, 1, 0x2b, 0x12], size: 16)
        let mp3 = packet([0xff, 0xf3, 0x84, 0], size: 192) // MPEG-2 Layer III, 64 kbps at 24 kHz.
        let bluRayDDPlus = ac3 + packet([0x0b, 0x77, 0x40, 7, 0x30, 0x80], size: 16)
        let alac = Data([0x20, 0, 0, 0, 0, 0, 0])
        let partialALAC = Data([0x20, 0, 0x10, 0, 0, 0x07, 0xd0]) // 1000 samples.
        let alacConfig = bytes(4096, 4) + Data([0, 16, 40, 10, 14, 2]) + Data(count: 10) + bytes(48_000, 4)
        let alacCookie = bytes(36, 4) + Data("alac".utf8) + Data(count: 4) + alacConfig
        let heAAC = makeAACSyncExtensionCookie(sbrPresent: true)
        let cases: [(String, Double, Data, Data, Int, Int, Data?, Int64?)] = [
            ("A_AC3", 48_000.0, ac3, ac3, 1536, 1536, nil, nil),
            ("A_EAC3", 48_000.0, eac3, eac3 + eac3, 768, 1536, nil, nil),
            ("A_EAC3", 48_000, bluRayDDPlus, bluRayDDPlus, 1536, 1536, nil, nil),
            ("A_FLAC", 48_000.0, flac, shortFLAC, 1024, 300, nil, nil),
            ("A_MPEG/L3", 24_000.0, mp3, mp3, 576, 576, nil, nil),
            ("A_AAC", 24_000, Data([1, 2, 3]), Data([1, 2, 4]), 1024, 1024, heAAC, nil),
            ("A_ALAC", 48_000, alac, partialALAC, 4096, 1000, alacCookie, nil),
            ("A_ALAC", 48_000, alac, partialALAC, 4096, 1000, alacCookie, 85_333_333)
        ]

        for (codec, rate, first, last, firstSamples, lastSamples, cookie, defaultDuration) in cases {
            let ebml = element([0x1a, 0x45, 0xdf, 0xa3], element([0x42, 0x82], Data("matroska".utf8)))
            let audio = element([0xe1], element([0xb5], bytes(rate.bitPattern, 8)))
            let prefix = first.prefix(2)
            let compression = element([0x50, 0x34],
                element([0x42, 0x54], Data([3])) + element([0x42, 0x55], prefix))
            let encodings = element([0x6d, 0x80], element([0x62, 0x40], compression))
            var entry = element([0xd7], Data([1])) + element([0x83], Data([2]))
                + element([0x86], Data(codec.utf8)) + audio + encodings
            if let cookie { entry += element([0x63, 0xa2], cookie) }
            if let defaultDuration { entry += element([0x23, 0xe3, 0x83], bytes(UInt64(defaultDuration), 8)) }
            let tracks = element([0x16, 0x54, 0xae, 0x6b], element([0xae], entry))
            let stored = first.dropFirst(prefix.count)
            let expected = Double(firstSamples) / rate
            // A deliberately quantized timestamp gap makes codec evidence observable.
            let terminalTick = UInt8((2 * expected * 1000).rounded()) + 1
            let payload = element([0xe7], Data([0]))
                + element([0xa3], Data([0x81, 0, 0, 0x84, 1]) + stored + stored)
                + element([0xa3], Data([0x81, 0, terminalTick, 0x80]) + last.dropFirst(prefix.count))
            let cluster = element([0x1f, 0x43, 0xb6, 0x75], payload)
            let file = ebml + element([0x18, 0x53, 0x80, 0x67], tracks + cluster)
            let source = SparseByteSource(length: Int64(file.count), segments: [(0, file)])
            let indexer = MKVUnifiedIndexer()
            let header = try await indexer.load(byteSource: source, context: .init(intent: .header))
            if codec == "A_AAC" {
                XCTAssertEqual(header.tracks.first?.sampleRate, 48_000)
                XCTAssertEqual(header.tracks.first?.samplesPerFrame, 2048)
            }
            let range: Range<Int64> = 0..<source.fileLength
            let result = try await indexer.load(byteSource: source,
                context: .init(intent: .canonicalRangeProbe(range, trackIndex: 0)))
            let resolved = try MKVCanonicalTimelineStore.prepare(result, trackIndex: 0)
                .chunk.tracks[0].samples
            guard resolved.count == 3 else { XCTFail("Expected all packets for \(codec)"); continue }
            XCTAssertEqual(resolved[1].pts, expected, accuracy: 1e-9, codec)
            XCTAssertEqual(resolved[2].pts, Double(terminalTick) / 1000, accuracy: 1e-9, codec)
            for (sample, duration) in zip(resolved, [expected, expected, Double(lastSamples) / rate]) {
                XCTAssertEqual(try XCTUnwrap(sample.duration), duration, accuracy: 1e-9, codec)
            }

            let timingSamples = codec == "A_AAC" ? 1024 :
                MKVAudioFormatPolicy.samplesPerFrame(codecID: codec, sampleRate: rate, aacConfig: nil)
            var copied: [MKVSampleModel] = []
            let parser = ClusterFixtureParser(timecodeScale: 1_000_000,
                trackInfo: { _ in .init(type: .audio, isAAC: codec == "A_AAC", frameDuration: defaultDuration,
                    sampleRate: rate, samplesPerFrame: timingSamples,
                    codec: codec, strippedHeader: prefix, alacFrameLength: codec == "A_ALAC" ? 4096 : nil) },
                appendSample: { _, sample in copied.append(sample) })
            try await parser.parseCluster(clusterData: payload, clusterAbsoluteStart: 0)
            XCTAssertEqual(copied.map(\.pts), resolved.map(\.pts), codec)
            XCTAssertEqual(copied.map(\.duration), resolved.map(\.duration), codec)
        }
    }

    func testFLACCodecPrivateBecomesCoreAudioCookie() throws {
        // 24-bit mono at 48 kHz in 1024-frame blocks, followed by a second metadata block that the cookie drops.
        var streamInfo = [UInt8](repeating: 0, count: 34)
        streamInfo.replaceSubrange(0..<4, with: [0x04, 0x00, 0x04, 0x00])
        streamInfo.replaceSubrange(10..<14, with: [0x0b, 0xb8, 0x01, 0x70])
        let codecPrivate = Data("fLaC".utf8) + Data([0x00, 0, 0, 34] + streamInfo + [0x81, 0, 0, 1, 0])
        let configuration = try XCTUnwrap(MediaAudioFormatPolicy.flacConfiguration(codecPrivate))
        XCTAssertEqual(configuration.framesPerPacket, 1024)
        XCTAssertEqual(configuration.formatFlags, kAppleLosslessFormatFlag_24BitSourceData)
        XCTAssertEqual(configuration.cookie, Data([0, 0, 0, 50] + Array("dfLa".utf8) + [0, 0, 0, 0, 0x80, 0, 0, 34] + streamInfo))
        XCTAssertNil(MediaAudioFormatPolicy.flacConfiguration(codecPrivate.prefix(41)))
    }

    func testChannelLayoutsFollowEachCodecsChannelOrder() {
        func tag(_ format: AudioFormatID, _ channels: UInt32) -> AudioChannelLayoutTag {
            MediaAudioFormatPolicy.channelLayoutTag(for: format, channels: channels)
        }
        XCTAssertEqual(tag(kAudioFormatLinearPCM, 4), kAudioChannelLayoutTag_WAVE_4_0_B)
        XCTAssertEqual(tag(kAudioFormatLinearPCM, 8), kAudioChannelLayoutTag_WAVE_7_1)
        XCTAssertEqual(tag(kAudioFormatAppleLossless, 6), kAudioChannelLayoutTag_MPEG_5_1_D)
        XCTAssertEqual(tag(kAudioFormatMPEG4AAC, 2), kAudioChannelLayoutTag_Stereo)
        XCTAssertEqual(MediaAudioFormatPolicy.vorbisChannelLayoutTag(channels: 6), kAudioChannelLayoutTag_Ogg_5_1)
        XCTAssertNil(MediaAudioFormatPolicy.vorbisChannelLayoutTag(channels: 2))
    }

    func testAC3SampleEntryDescribesTheFramesSpeakers() throws {
        // A 48 kHz 2/2 frame header: acmod 6 and no LFE.
        let frame = Data([0x0B, 0x77, 0, 0, 0x14, 0x40, 0xC0, 0, 0, 0])
        let entry = try XCTUnwrap(EAC3.ac3SampleEntry(accessUnit: frame))
        XCTAssertEqual(entry.subdata(in: 4..<8), Data("ac-3".utf8))
        XCTAssertEqual(entry.suffix(11).prefix(8), Data([0, 0, 0, 11]) + Data("dac3".utf8))
        XCTAssertEqual(entry.suffix(3), Data([0x10, 0x31, 0x40]))
        XCTAssertNil(EAC3.ac3SampleEntry(accessUnit: Data([0, 1, 2, 3, 4, 5, 6, 7])))
    }

    func testFLACChannelLayoutFollowsTheFormatAndItsChannelMask() throws {
        func word(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
        func codecPrivate(mask: String?) -> Data {
            var data = Data("fLaC".utf8) + Data([mask == nil ? 0x80 : 0, 0, 0, 34]) + Data(count: 34)
            if let mask {
                let comment = Data("WaveFormatExtensible_Channel_Mask=\(mask)".utf8)
                let block = word(0) + word(1) + word(comment.count) + comment
                data += Data([0x84, 0, 0, UInt8(block.count)]) + block
            }
            return data
        }
        func tag(_ channels: UInt32, mask: String? = nil) -> AudioChannelLayoutTag? {
            MediaAudioFormatPolicy.flacChannelLayout(codecPrivate(mask: mask), channels: channels)?.tag
        }
        XCTAssertEqual(tag(4), kAudioChannelLayoutTag_WAVE_4_0_B)
        XCTAssertEqual(tag(6), kAudioChannelLayoutTag_MPEG_5_1_A)
        XCTAssertEqual(tag(7), kAudioChannelLayoutTag_WAVE_6_1)
        XCTAssertEqual(tag(8), kAudioChannelLayoutTag_WAVE_7_1)
        XCTAssertNil(tag(9))
        XCTAssertEqual(tag(4, mask: "0x0603"), kAudioChannelLayoutTag_ITU_2_2)
        // A mask naming the wrong number of speakers is ignored.
        XCTAssertEqual(tag(4, mask: "0x3"), kAudioChannelLayoutTag_WAVE_4_0_B)
        let centre = try XCTUnwrap(MediaAudioFormatPolicy.flacChannelLayout(codecPrivate(mask: "0x107"), channels: 4))
        XCTAssertEqual(centre.tag, kAudioChannelLayoutTag_UseChannelBitmap)
        XCTAssertEqual(centre.bitmap.rawValue, 0x107)
    }

    func testFLACPacketTimesLandOnTheSampleClock() throws {
        func time(_ container: Double, number: Int, samples: Bool = false, block: Int? = 1024,
                  tick: Double = 0.001) -> Double? {
            EBMLBlockParsingHelpers.flacPresentationTime(
                container: container, frame: .init(samples: 1024, sampleRate: 48_000, number: number,
                                                   numbersSamples: samples),
                fixedBlockSize: block, tick: tick).map { ($0 * 48_000).rounded() }
        }
        XCTAssertEqual(time(0.021, number: 1), 1024)
        XCTAssertEqual(time(0.022, number: 1), 1024, "Truncating and re-rounding muxers can be a tick out")
        // Frame numbers that survive a trimmed head move by whole blocks.
        XCTAssertEqual(time(0.021, number: 344), 1024)
        // A gap or delayed start is kept, and stays contiguous from packet to packet.
        XCTAssertEqual(time(0.521, number: 1), 1024 + 24_000)
        XCTAssertEqual(time(0.543, number: 2), 2048 + 24_000)
        // Finer ticks do not make a millisecond-rounded source any more precise.
        XCTAssertEqual(time(0.021, number: 1, tick: 0.000_020_832), 1024)
        XCTAssertEqual(time(0.021, number: 1024, samples: true, block: nil), 1024)
        XCTAssertNil(time(0.021, number: 1, block: nil))
        // The number is coded like UTF-8 and the header ends in its CRC-8.
        let header = Data([0xff, 0xf8, 0x6a, 8, 0xc2, 0x80, 0x7f, 0x62])
        XCTAssertEqual(EBMLBlockParsingHelpers.flacFrame(header: header, sampleRate: nil)?.number, 128)
    }

    func testPCMAndALACPacketTimesLandOnThePacketGrid() {
        func time(_ container: Double, origin: Double = 0, grid: Int? = 4096) -> Double {
            (EBMLBlockParsingHelpers.gridPresentationTime(container: container, origin: origin, gridFrames: grid,
                                                          sampleRate: 44_100, tick: 0.001) * 44_100).rounded()
        }
        XCTAssertEqual(time(0.093), 4096)
        XCTAssertEqual(time(1.950), 86_016, "A short last packet still starts on the grid")
        XCTAssertEqual(time(0.593, origin: 0.5), 22_050 + 4096, "A delayed start moves the grid with it")
        XCTAssertEqual(time(0.720), (0.720 * 44_100).rounded(), "A gap keeps its timestamp")
        XCTAssertEqual(time(0.093, grid: nil), (0.093 * 44_100).rounded())
    }

    func testFLACAndMP3FrameHeaderValidation() {
        let flac = Data([0xff, 0xf8, 0x6a, 8, 0xc2, 0x80, 0x7f, 0x62])
        XCTAssertEqual(EBMLBlockParsingHelpers.flacDuration(header: flac, sampleRate: nil), 128.0 / 48_000)
        XCTAssertNil(EBMLBlockParsingHelpers.flacDuration(header: flac.dropLast(), sampleRate: 48_000))
        XCTAssertNil(EBMLBlockParsingHelpers.flacDuration(header: flac, sampleRate: 44_100))
        XCTAssertNil(EBMLBlockParsingHelpers.flacDuration(header: flac.dropLast() + Data([0]), sampleRate: 48_000))

        XCTAssertEqual(EBMLBlockParsingHelpers.mp3Duration(header: 0xfffb9400, packetSize: 384, sampleRate: 48_000),
            1152.0 / 48_000)
        XCTAssertEqual(EBMLBlockParsingHelpers.mp3Duration(header: 0xffe38400, packetSize: 384, sampleRate: 12_000),
            576.0 / 12_000)
        XCTAssertNil(EBMLBlockParsingHelpers.mp3Duration(header: 0xfffb9400, packetSize: 383, sampleRate: 48_000))
        XCTAssertNil(EBMLBlockParsingHelpers.mp3Duration(header: 0xfffd9400, packetSize: 384, sampleRate: 48_000))
        XCTAssertNil(EBMLBlockParsingHelpers.mp3Duration(header: 0xfffb9400, packetSize: 384, sampleRate: 44_100))
    }

    private func videoHeader(codec: String, mapping: Data = Data()) async throws -> MKVTrackModel {
        func bytes(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        func element(_ id: [UInt8], _ data: Data) -> Data {
            Data(id) + bytes(UInt64(data.count) | (UInt64(1) << 56), 8) + data
        }
        let ebml = element([0x1a, 0x45, 0xdf, 0xa3], element([0x42, 0x82], Data("matroska".utf8)))
        let video = element([0xe0], element([0xb0], bytes(1920, 2)) + element([0xba], bytes(1080, 2)))
        let entry = element([0xd7], Data([1])) + element([0x83], Data([1]))
            + element([0x86], Data(codec.utf8)) + video + mapping
        let tracks = element([0x16, 0x54, 0xae, 0x6b], element([0xae], entry))
        let cluster = element([0x1f, 0x43, 0xb6, 0x75],
            element([0xe7], Data([0])) + element([0xa3], Data([0x81, 0, 0, 0x80, 0, 0, 0, 1, 0x26])))
        let file = ebml + element([0x18, 0x53, 0x80, 0x67], tracks + cluster)
        let source = SparseByteSource(length: Int64(file.count), segments: [(0, file)])
        let snapshot = try await MKVUnifiedIndexer().load(byteSource: source, context: .init(intent: .header))
        return try XCTUnwrap(snapshot.tracks.first)
    }

    func testPrivateVideoDecoderSubtypesKeepStandardConfiguration() async throws {
        let cases: [(String, String, String, String?)] = [
            ("V_AV1", "av01", "VCA1", "av1C"),
            ("V_VP8", "vp08", "vp08", nil),
            ("V_VP9", "vp09", "VC09", "vpcC")
        ]
        for (codec, standard, subtype, atom) in cases {
            let track = try await videoHeader(codec: codec)
            XCTAssertTrue(MKVFormatReaderHostHelpers.isSupportedVideoCodecForHost(track))
            XCTAssertEqual(track.fourcc, standard)
            XCTAssertEqual(track.maxReorderFrames, 0)
            let config = codec == "V_AV1" ? Data([0x81, 0, 0x0c, 0]) : nil
            let description = try MKVCodecFormatBuilder.makeVideoFormatDescription(
                from: .init(model: track, extradata: config, width: 1920, height: 1080))
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), subtype.fourCharCode)
            let atoms = CMFormatDescriptionGetExtension(description,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Data]
            guard let atom else {
                XCTAssertNil(atoms?["vpcC"])
                continue
            }
            let record = try XCTUnwrap(atoms?[atom])
            XCTAssertFalse(record.isEmpty)
            if let config { XCTAssertEqual(record, config) }
        }
    }

    func testDolbyVisionMappingSelectsSampleEntryAndConfigurationBox() async throws {
        func bytes(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        func element(_ id: [UInt8], _ data: Data) -> Data {
            Data(id) + bytes(UInt64(data.count) | (UInt64(1) << 56), 8) + data
        }
        func header(type: String, configuration: DolbyVisionConfiguration) async throws -> MKVTrackModel {
            let mapping = element([0x41, 0xe4],
                element([0x41, 0xe7], Data(type.utf8)) + element([0x41, 0xed], configuration.record))
            return try await videoHeader(codec: "V_MPEGH/ISO/HEVC", mapping: mapping)
        }
        func atoms(_ track: MKVTrackModel) throws -> [String: Data] {
            let description = try MKVCodecFormatBuilder.makeVideoFormatDescription(
                from: .init(model: track, extradata: nil, width: 1920, height: 1080))
            let value = CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            return (value as? [String: Data]) ?? [:]
        }

        // Profile 8 maps its record as dvvC, and Core Media must see it under that key.
        let p81 = try await header(type: "dvvC", configuration: .init(profile: 8, level: 6, compatibilityID: 1))
        XCTAssertEqual(p81.fourcc, "dvh1")
        XCTAssertNotNil(try atoms(p81)["dvvC"])
        XCTAssertNil(try atoms(p81)["dvcC"])

        let p5 = try await header(type: "dvcC", configuration: .init(profile: 5, level: 6, compatibilityID: 0))
        XCTAssertEqual(p5.fourcc, "dvh1")
        XCTAssertNotNil(try atoms(p5)["dvcC"])

        // Profile 8.2 and dual-layer profile 7 expose their HEVC base layer.
        let p82 = try await header(type: "dvvC", configuration: .init(profile: 8, level: 6, compatibilityID: 2))
        XCTAssertEqual(p82.fourcc, "hvc1")
        let p7 = try await header(
            type: "dvcC", configuration: .init(profile: 7, level: 6, enhancementLayerPresent: true, compatibilityID: 6))
        XCTAssertEqual(p7.fourcc, "hvc1")
        XCTAssertTrue(try atoms(p7).isEmpty)
    }

    func testReorderDepthParserCodecDefaults() throws {
        XCTAssertEqual(MKVReorderDepthParser.parse(codecID: "V_AV1", extradata: nil).maxReorderFrames, 0)
        XCTAssertEqual(MKVReorderDepthParser.parse(codecID: "V_VP9", extradata: nil).maxReorderFrames, 0)
        XCTAssertEqual(MKVReorderDepthParser.parse(codecID: "V_MPEG2", extradata: nil).maxReorderFrames, 2)
        XCTAssertNil(MKVReorderDepthParser.parse(codecID: "V_UNKNOWN", extradata: nil).maxReorderFrames)
    }
}
