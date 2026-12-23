import XCTest
import MediaCore
import CoreMedia
import AudioToolbox
import MediaExtension
@testable import MKV

extension ReaderTests {
    func testInlineStepsKeepReentrantCallbacksOrderedAndCopiesIndependent() throws {
        let raw = samples((0...2000).map { Double($0) * 0.04 })
        let track = model(raw, depth: 0)
        let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        let current = cursor(MKVTrackReader(trackModel: track, revision: 1), samples: all)
        let copy = try XCTUnwrap(current.copy() as? MKVSampleCursor)
        var completed = 0
        func advance() {
            current.stepInDecodeOrder(by: 1) { moved, error in
                XCTAssertEqual(moved, 1); XCTAssertNil(error)
                completed += 1
                let expected = Int64((all[completed].dts! * 1_000_000_000).rounded())
                XCTAssertEqual(current.decodeTimeStamp, CMTime(value: expected, timescale: 1_000_000_000))
                if completed < 2000 { advance() }
            }
        }
        advance()
        XCTAssertEqual(completed, 2000) // FIFO drains without a recursive callback stack.
        XCTAssertEqual(copy.decodeTimeStamp.seconds, 0)
    }

    func testFreshSessionLocalStepAndCopyKeepOrderedPositions() async throws {
        let raw = samples((0..<20).map { Double($0) * 0.04 })
        let track = model(raw, depth: 0)
        let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        let provider = HeldCursorPageProvider(samples: all, gate: ControlledProbeCalls())
        let map = SeekMap(fileLength: 1_000_000, durationSeconds: 0.8,
            anchorsByTrack: [0: [.init(timeSeconds: 0, clusterOffset: 0, isKeyframeAligned: true)]],
            statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04,
                estimatedGOPSeconds: 1, maxReorderFrames: 0)], revision: 1)
        let session = MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0,
            fileLength: 1_000_000, chunkProvider: provider), trackIndex: 0)
        let current = MKVSampleCursor(trackReader: MKVTrackReader(trackModel: track, revision: 1), startIndex: 0,
            cursorSession: session, initialCache: MKVCursorSnapshotBuilder.makeSnapshot(samples: all,
                revision: 1, reachesTrackHead: true, reachesTrackTail: true))
        var firstCompleted = false
        let second = expectation(description: "second sequential step")
        let reverse = expectation(description: "direction change follows second step")
        current.stepInDecodeOrder(by: 1) { moved, error in
            XCTAssertEqual(moved, 1); XCTAssertNil(error)
            XCTAssertEqual(current.currentIndex, 1)
            firstCompleted = true
            // Reentrant work keeps FIFO ordering while submitting advisory lookahead.
            current.stepInDecodeOrder(by: 1) { moved, error in
                XCTAssertEqual(moved, 1); XCTAssertNil(error)
                XCTAssertEqual(current.currentIndex, 2); second.fulfill()
            }
            current.stepInDecodeOrder(by: -1) { moved, error in
                XCTAssertEqual(moved, -1); XCTAssertNil(error)
                XCTAssertEqual(current.currentIndex, 1); reverse.fulfill()
            }
        }
        XCTAssertTrue(firstCompleted)
        await fulfillment(of: [second, reverse], timeout: 5, enforceOrder: true)
        let copy = try XCTUnwrap(current.copy() as? MKVSampleCursor)
        var copyCompleted = false
        copy.stepInDecodeOrder(by: 1) { moved, error in
            XCTAssertEqual(moved, 1); XCTAssertNil(error)
            XCTAssertEqual(copy.currentIndex, 2); copyCompleted = true
        }
        XCTAssertTrue(copyCompleted)
        XCTAssertEqual(current.currentIndex, 1)
    }

    func testQueuedLocalStepCannotOvertakeSuspendedRefill() async throws {
        let raw = samples((0..<100).map { Double($0) * 0.04 })
        let track = model(raw, depth: 0)
        let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        let gate = ControlledProbeCalls(); await gate.blockNextRange()
        let provider = HeldCursorPageProvider(samples: all, gate: gate)
        let map = SeekMap(fileLength: 1_000_000, durationSeconds: 4,
            anchorsByTrack: [0: [.init(timeSeconds: 0, clusterOffset: 0, isKeyframeAligned: true)]],
            statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04,
                estimatedGOPSeconds: 1, maxReorderFrames: 0)], revision: 1)
        let session = MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0,
            fileLength: 1_000_000, chunkProvider: provider), trackIndex: 0)
        let current = MKVSampleCursor(trackReader: MKVTrackReader(trackModel: track, revision: 1), startIndex: 0,
            cursorSession: session, initialCache: MKVCursorSnapshotBuilder.makeSnapshot(samples: Array(all.prefix(4)),
                revision: 1, reachesTrackHead: true))
        let first = expectation(description: "refill finishes")
        let second = expectation(description: "queued local step finishes")
        let zero = expectation(description: "queued zero step finishes")
        var zeroComplete = false
        current.stepInDecodeOrder(by: 10) { moved, error in
            XCTAssertEqual(moved, 10); XCTAssertNil(error)
            XCTAssertEqual(current.decodeTimeStamp.seconds, 0.4, accuracy: 1e-9); first.fulfill()
        }
        await gate.waitForRangeCount(1)
        current.stepInDecodeOrder(by: 1) { moved, error in
            XCTAssertEqual(moved, 1); XCTAssertNil(error)
            XCTAssertEqual(current.decodeTimeStamp.seconds, 0.44, accuracy: 1e-9); second.fulfill()
        }
        current.stepInDecodeOrder(by: 0) { moved, error in
            XCTAssertEqual(moved, 0); XCTAssertNil(error)
            XCTAssertEqual(current.currentIndex, 11); zeroComplete = true; zero.fulfill()
        }
        XCTAssertFalse(zeroComplete)
        XCTAssertEqual(current.decodeTimeStamp.seconds, 0) // Neither uncommitted step can leak.
        await gate.release()
        await fulfillment(of: [first, second, zero], timeout: 5, enforceOrder: true)
    }

    func testLargeDecodeStepsAndExtremeCounts() async throws {
        let raw = samples((0...2000).map { Double($0) * 0.04 })
        let trackModel = model(raw, depth: 0)
        let resolved = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let track = MKVTrackReader(trackModel: trackModel, revision: 1)
        let cursor = cursor(track, samples: resolved)
        var result = await step(cursor, count: 1000)
        XCTAssertEqual(result.0, 1000); XCTAssertNil(result.1)
        result = await step(cursor, count: -1000)
        XCTAssertEqual(result.0, -1000); XCTAssertNil(result.1)
        result = await step(cursor, count: Int64.max)
        XCTAssertEqual(result.0, 2000); XCTAssertNil(result.1)
        result = await step(cursor, count: Int64.min)
        XCTAssertEqual(result.0, -2000); XCTAssertNil(result.1)
        XCTAssertEqual(cursor.currentIndex, 0)
    }

    func testSparseDecodeAndPresentationStepsFailWithoutMovement() async throws {
        let raw = samples((0..<10).map { Double($0) * 0.04 })
        let trackModel = model(raw, depth: 0)
        let resolved = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let track = MKVTrackReader(trackModel: trackModel, revision: 1)
        let sparse = Array(resolved.prefix(3)) + Array(resolved.suffix(3))
        for presentation in [false, true] {
            let cursor = cursor(track, samples: sparse)
            let result = await step(cursor, count: 5, presentation: presentation)
            XCTAssertEqual(result.0, 0); XCTAssertNotNil(result.1); XCTAssertEqual(cursor.currentIndex, 0)
        }
    }

    func testUnprovenWindowEdgeIsNotEOF() async throws {
        let raw = samples([0, 0.04, 0.08])
        let trackModel = model(raw, depth: 0)
        let track = MKVTrackReader(trackModel: trackModel, revision: 1)
        let resolved = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let cursor = cursor(track, samples: resolved, tail: false)
        let result = await step(cursor, count: 10)
        XCTAssertEqual(result.0, 0); XCTAssertNotNil(result.1); XCTAssertEqual(cursor.currentIndex, 0)
    }

    func testReorderCapabilitySurvivesMetadataOnlyMerge() {
        let reader = MKVTrackReader(trackModel: model([], depth: 2), revision: 1)
        XCTAssertTrue(reader.hasNonTrivialFrameReordering)
        XCTAssertTrue(MKVTrackReader(trackModel: model([], depth: nil), revision: 1).hasNonTrivialFrameReordering)
        XCTAssertFalse(MKVTrackReader(trackModel: model([], depth: 0), revision: 1).hasNonTrivialFrameReordering)
        XCTAssertFalse(MKVTrackReader(trackModel: model([], depth: nil, type: .audio), revision: 1).hasNonTrivialFrameReordering)
        var observed = model([], depth: 0); observed.observedFrameReordering = true
        let merged = MKVSnapshotMerge.mergeTrackModel(existing: observed, incoming: model([], depth: nil), mergeSampleData: false)
        reader.applyTrackModelUpdate(merged, revision: 2)
        XCTAssertTrue(reader.hasNonTrivialFrameReordering)
        XCTAssertEqual(merged.maxReorderFrames, 0)
    }

    func testReorderSeamsAndProvenBoundaries() throws {
        let raw = samples([0, 0.12, 0.04, 0.08])
        let trackModel = model(raw)
        let resolved = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let track = MKVTrackReader(trackModel: trackModel, revision: 1)
        let full = cursor(track, samples: resolved, index: 1)
        let partial = cursor(track, samples: Array(resolved.prefix(2)), index: 1, tail: false)
        XCTAssertTrue(full.samplesWithLaterDTSsMayHaveEarlierPTSs(than: full))
        XCTAssertTrue(partial.samplesWithLaterDTSsMayHaveEarlierPTSs(than: partial))
        let head = cursor(track, samples: resolved)
        let tail = cursor(track, samples: resolved, index: 3)
        XCTAssertFalse(head.samplesWithEarlierDTSsMayHaveLaterPTSs(than: head))
        XCTAssertFalse(tail.samplesWithLaterDTSsMayHaveEarlierPTSs(than: tail))
        let unknownHead = cursor(track, samples: Array(resolved.suffix(2)), head: false)
        XCTAssertTrue(unknownHead.samplesWithEarlierDTSsMayHaveLaterPTSs(than: unknownHead))
        let copy = try XCTUnwrap(tail.copy() as? MKVSampleCursor)
        XCTAssertFalse(copy.samplesWithLaterDTSsMayHaveEarlierPTSs(than: copy))
    }

    func testIrregularDurationBackedUnitsArePartitionInvariant() throws {
        let pattern = [0.0, 0.167, 0.082, 0.042, 0.125, 0.332, 0.250, 0.207, 0.292, 0.5, 0.417, 0.375]
        var raw = samples((0..<8).flatMap { group in pattern.map { $0 + Double(group) * 0.6 } })
        for i in raw.indices { raw[i].keyframe = i % pattern.count == 0; raw[i].duration = 1.0 / 24 }
        var track = model(raw, depth: 2); track.frameDuration = 41_666_667
        let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        XCTAssertEqual(full.count, raw.count)
        for reverse in [false, true] {
            let ranges = [0..<48, 24..<72, 48..<96]
            let store = MKVCanonicalTimelineStore(maximumSamples: 24)
            for range in reverse ? Array(ranges.reversed()) : ranges {
                var page = track; page.samples = Array(raw[range])
                let bytes = raw[range.lowerBound].offset..<(raw[range.upperBound - 1].offset + 100)
                let resolved = try store.ingest(snapshot(page, range: bytes, head: range.lowerBound == 0,
                    tail: range.upperBound == raw.count), trackIndex: 0)
                XCTAssertFalse(resolved.tracks[0].samples.isEmpty)
                for sample in resolved.tracks[0].samples {
                    XCTAssertEqual(sample, full.first { $0.offset == sample.offset })
                    XCTAssertEqual(sample.pts, raw.first { $0.offset == sample.offset }?.pts)
                    XCTAssertEqual(sample.duration, raw.first { $0.offset == sample.offset }?.duration)
                }
            }
        }
        var duplicate = raw; duplicate[2].pts = duplicate[3].pts
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: duplicate, model: track, atEnd: true, atHead: true))
        var overlap = raw; overlap[12].pts = 0.49
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: overlap, model: track, atEnd: true, atHead: true))
        track.maxReorderFrames = 1
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true))
    }

    func testReorderedVideoWithoutDefaultDurationUsesPresentationSlots() throws {
        var raw = samples([0, 0.125, 0.03125, 0.09375,
                           0.25, 0.4375, 0.3125, 0.40625,
                           0.5, 0.6875, 0.53125, 0.625])
        for i in raw.indices { raw[i].keyframe = i % 4 == 0; raw[i].duration = nil }
        raw[1].duration = 0.0625
        var track = model(raw)
        track.frameDuration = nil
        let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        XCTAssertEqual(full.map(\.pts), raw.map(\.pts))
        XCTAssertEqual(full.map(\.dts), [-0.0625, -0.03125, 0, 0.03125,
                                          0.09375, 0.125, 0.25, 0.3125,
                                          0.40625, 0.4375, 0.5, 0.53125])
        XCTAssertEqual(full.map(\.duration), [0.03125, 0.0625, 0.0625, 0.03125,
                                               0.0625, 0.0625, 0.09375, 0.03125,
                                               0.03125, 0.0625, 0.09375, 0.0625])
        XCTAssertEqual(full.map(\.nextDecodeOffset), raw.dropFirst().map { Optional($0.offset) } + [nil])
        let head = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: false, atHead: true)
        XCTAssertEqual(head, Array(full.prefix(4)))
        let tail = try MKVCanonicalTimelineStore.resolve(samples: Array(raw.dropFirst(4)), model: track, atEnd: true)
        XCTAssertEqual(tail, Array(full.suffix(4)))
    }

    func testMixedCadenceAndIrregularUnitsKeepLocalClockSelection() throws {
        var raw = samples((0..<8).flatMap { group in
            let pattern = group % 3 == 1 ? [0.0, 0.12, 0.04, 0.085] : [0.0, 0.12, 0.04, 0.08]
            return pattern.map { $0 + Double(group) * 0.16 }
        })
        for i in raw.indices {
            raw[i].keyframe = i % 4 == 0
            if i / 4 % 3 == 2 { raw[i].duration = 0.045 }
        }
        let track = model(raw)
        let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        XCTAssertEqual(full.count, raw.count)
        for range in [0..<16, 4..<24, 12..<32] {
            let page = try MKVCanonicalTimelineStore.resolve(samples: Array(raw[range]), model: track,
                atEnd: range.upperBound == raw.count, atHead: range.lowerBound == 0)
            XCTAssertFalse(page.isEmpty)
            for sample in page { XCTAssertEqual(sample, full.first { $0.offset == sample.offset }) }
        }
        XCTAssertEqual(full[0].dts, -0.081001)
        XCTAssertEqual(full[8].duration, 0.045)
    }

    func testShortIrregularUnitsAccumulateBoundedPredecessorContext() throws {
        var raw = samples((0..<18).map { Double($0) * 0.043 })
        for i in raw.indices { raw[i].keyframe = true; raw[i].duration = 0.043 }
        let track = model(raw, depth: 4)
        let full = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        XCTAssertEqual(full.count, raw.count)
        let partial = try MKVCanonicalTimelineStore.resolve(samples: Array(raw[3..<15]), model: track, atEnd: false)
        XCTAssertEqual(partial.map(\.offset), Array(raw[7..<13]).map(\.offset))
        for sample in partial { XCTAssertEqual(sample, full.first { $0.offset == sample.offset }) }
        XCTAssertTrue(try MKVCanonicalTimelineStore.resolve(samples: Array(raw[3..<7]), model: track, atEnd: false).isEmpty)
    }

    func testTimingUnitPublicationWithholdsUnprovenEdges() throws {
        var raw = samples((0..<5).flatMap { group in [0.0, 0.12, 0.04, 0.08].map { $0 + Double(group) * 0.16 } })
        for i in raw.indices { raw[i].keyframe = i % 4 == 0 }
        let track = model(raw)
        let page = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: false)
        XCTAssertEqual(page.map(\.offset), Array(raw[4..<12]).map(\.offset))
        let head = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: false, atHead: true)
        XCTAssertEqual(head.map(\.offset), Array(raw[0..<12]).map(\.offset))
    }

    func testAudioSuccessorNeedsTimestampButNotUnpublishedDuration() throws {
        var raw = samples([0, 0.032, 0.064]); for i in raw.indices { raw[i].duration = nil }
        var track = model(raw, depth: 0, type: .audio); track.frameDuration = nil
        let page = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: false, atHead: true)
        XCTAssertEqual(page.count, 2); XCTAssertEqual(page.map(\.duration), [0.032, 0.032])
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true))
        raw[2].duration = 0.032
        XCTAssertEqual(try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true).count, 3)
        raw[2].pts = 0.032
        XCTAssertThrowsError(try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: false))
    }

    func testCursorContinuationAccountsForMovementAcrossWindows() async throws {
        let raw = samples((0...2000).map { Double($0) * 0.04 })
        let trackModel = model(raw, depth: 0)
        let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let provider = FixtureChunkProvider(samples: all, provenTail: true)
        let map = SeekMap(fileLength: 1_000_000, durationSeconds: 80.04,
                          anchorsByTrack: [0: [.init(timeSeconds: 0, clusterOffset: 0, isKeyframeAligned: true)]],
                          statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 1, maxReorderFrames: 0)], revision: 1)
        for presentation in [false, true] {
            let loading = SeekSession(seekMap: map, trackIndex: 0, fileLength: 1_000_000, chunkProvider: provider)
            let session = MKVCursorSession(seekSession: loading, trackIndex: 0)
            let track = MKVTrackReader(trackModel: trackModel, revision: 1)
            let cursor = MKVSampleCursor(trackReader: track, startIndex: 0, cursorSession: session,
                                         initialCache: MKVCursorSnapshotBuilder.makeSnapshot(samples: Array(all.prefix(100)), revision: 1, reachesTrackHead: true))
            let copy = try XCTUnwrap(cursor.copy() as? MKVSampleCursor)
            let forward = await step(cursor, count: 1000, presentation: presentation)
            XCTAssertEqual(forward.0, 1000); XCTAssertNil(forward.1)
            XCTAssertEqual(cursor.presentationTimeStamp.seconds, 40, accuracy: 1e-9)
            XCTAssertEqual(copy.presentationTimeStamp.seconds, 0, accuracy: 1e-9)
            let backward = await step(cursor, count: -1000, presentation: presentation)
            XCTAssertEqual(backward.0, -1000); XCTAssertNil(backward.1)
            let tail = await step(copy, count: 3000, presentation: presentation)
            XCTAssertEqual(tail.0, 2000); XCTAssertNil(tail.1)
        }
    }

    func testPageCacheUsesExactLinksWithoutResolvingOnHits() throws {
        let raw = samples((0..<300).map { Double($0) * 0.04 })
        let store = MKVCanonicalTimelineStore(maximumSamples: 128)
        func install(_ indices: Range<Int>, head: Bool = false, tail: Bool = false) throws {
            let page = Array(raw[indices])
            _ = try store.ingest(snapshot(model(page, depth: 0), range: page.first!.offset..<(page.last!.offset + 10), head: head, tail: tail),
                                 trackIndex: 0)
        }
        try install(0..<50, head: true)
        store.protect(trackIndex: 0, offsets: [raw[20].offset])
        try install(250..<300, tail: true)
        let count = store.resolutionCount
        let head = try XCTUnwrap(store.adjacentChunk(trackIndex: 0, anchorOffset: raw[20].offset, direction: .forward, limit: 10))
        XCTAssertEqual(head.tracks[0].samples.last?.offset, raw[30].offset)
        XCTAssertFalse(head.tracks[0].reachesTrackTail)
        XCTAssertNil(store.adjacentChunk(trackIndex: 0, anchorOffset: raw[48].offset, direction: .forward))
        XCTAssertEqual(store.resolutionCount, count)
        try install(50..<100)
        try install(100..<150)
        XCTAssertLessThanOrEqual(store.pageCount, 2)
        XCTAssertNotNil(store.adjacentChunk(trackIndex: 0, anchorOffset: raw[20].offset, direction: .forward))
        XCTAssertNil(store.adjacentChunk(trackIndex: 0, anchorOffset: raw[270].offset, direction: .forward))
        // Reconstruction after eviction preserves the original clock.
        try install(250..<300, tail: true)
        XCTAssertEqual(store.adjacentChunk(trackIndex: 0, anchorOffset: raw[270].offset, direction: .forward)?.tracks[0].samples.first?.dts, raw[250].pts)
    }

    func testWindowPressureKeepsExactHeadAnchorBesideRemoteTail() throws {
        let raw = samples((0..<300).map { Double($0) * 0.04 })
        let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        let store = MKVCursorWindowStore(configuration: .init(maxTracks: 1, maxSamplesPerTrack: 64))
        func ingest(_ records: [MKVSampleModel], anchor: Int64, head: Bool = false, tail: Bool = false) {
            store.ingest(.init(source: .parsed,
                               tracks: [.init(trackIndex: 0, samples: records, reachesTrackHead: head, reachesTrackTail: tail)]),
                         requestedTrackIndex: 0, anchorOffset: anchor)
        }
        ingest(Array(all.prefix(40)), anchor: raw[20].offset, head: true)
        ingest(Array(all.suffix(40)), anchor: raw[20].offset, tail: true)
        let connected = try XCTUnwrap(store.contiguousWindow(for: 0, around: 0.8, timeline: .decode, anchorOffset: raw[20].offset))
        XCTAssertEqual(connected.samplesByOffset.last?.offset, raw[39].offset)
        XCTAssertNotEqual(store.lastIngestedOffset(for: 0), connected.samplesByOffset.last?.offset)
        XCTAssertNil(store.contiguousWindow(for: 0, around: 0.8, timeline: .decode, anchorOffset: -1))
    }

    func testPositiveInfinityRetainsTailUnderWindowPressure() throws {
        let raw = samples((0..<300).map { Double($0) * 0.04 })
        let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        let store = MKVCursorWindowStore(configuration: .init(maxTracks: 1, maxSamplesPerTrack: 64))
        store.ingest(.init(source: .parsed,
            tracks: [.init(trackIndex: 0, samples: Array(all.prefix(40)), reachesTrackHead: true, reachesTrackTail: false)]))
        store.ingest(.init(source: .parsed,
            tracks: [.init(trackIndex: 0, samples: Array(all.suffix(40)), reachesTrackHead: false, reachesTrackTail: true)]), requestedTrackIndex: 0, targetSeconds: .infinity)
        let tail = try XCTUnwrap(store.contiguousWindow(for: 0, around: .infinity, timeline: .presentation))
        XCTAssertEqual(tail.samplesByOffset, Array(all.suffix(40)))
    }

    func testExactCountTraversalContinuesAcrossMoreThanThreeBoundedPages() async throws {
        let raw = samples((0..<601).map { Double($0) * 0.04 })
        let trackModel = model(raw, depth: 0)
        let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let provider = PagedChunkProvider(samples: all)
        let map = SeekMap(fileLength: 1_000_000, durationSeconds: 24.04,
                          anchorsByTrack: [0: [.init(timeSeconds: 0, clusterOffset: 0, isKeyframeAligned: true)]],
                          statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 1, maxReorderFrames: 0)], revision: 1)
        for presentation in [false, true] {
            let session = MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0, fileLength: 1_000_000, chunkProvider: provider), trackIndex: 0)
            let track = MKVTrackReader(trackModel: trackModel, revision: 1)
            let cursor = MKVSampleCursor(trackReader: track, startIndex: 0, cursorSession: session,
                initialCache: MKVCursorSnapshotBuilder.makeSnapshot(samples: Array(all.prefix(16)), revision: 1, reachesTrackHead: true))
            let copy = try XCTUnwrap(cursor.copy() as? MKVSampleCursor)
            let forward = await step(cursor, count: 500, presentation: presentation)
            XCTAssertEqual(forward.0, 500); XCTAssertNil(forward.1)
            XCTAssertEqual(cursor.presentationTimeStamp.seconds, 20, accuracy: 1e-9)
            XCTAssertEqual(copy.presentationTimeStamp.seconds, 0)
            let backward = await step(cursor, count: -500, presentation: presentation)
            XCTAssertEqual(backward.0, -500); XCTAssertNil(backward.1)
            let eof = await step(copy, count: Int64.max, presentation: presentation)
            XCTAssertEqual(eof.0, 600); XCTAssertNil(eof.1)
        }
        let requests = provider.requests()
        XCTAssertGreaterThan(requests.count, 6)
        XCTAssertTrue(requests.allSatisfy { $0.anchorOffset != nil && $0.operationID != nil && $0.remainingCount != nil })
    }

    func testEmptyCopiedSessionReconstructsBesideExactEvictedAnchor() async throws {
        let raw = samples((0..<601).map { Double($0) * 0.04 }, offset: 100_000_000)
        let all = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        let provider = PagedChunkProvider(samples: all)
        let map = SeekMap(fileLength: 1_000_000_000, durationSeconds: 1000,
                          anchorsByTrack: [0: [.init(timeSeconds: 0, clusterOffset: 0, isKeyframeAligned: true)]],
                          statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 1, maxReorderFrames: 0)], revision: 1)
        let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: 1_000_000_000, chunkProvider: provider)
        let result = try await session.expand(.init(trackIndex: 0, timeline: .decode, targetSeconds: raw[300].pts,
            snapshotAnchorSeconds: raw[300].pts, forceReload: false,
            continuationDirection: .forward, anchorOffset: raw[300].offset, operationID: "evicted-copy", remainingCount: 1))
        XCTAssertEqual(result.attempts, 1)
        XCTAssertTrue(try XCTUnwrap(provider.ranges().first).contains(raw[300].offset))
        XCTAssertTrue(result.snapshot.samples.contains { $0.offset == raw[300].offset })
    }

    func testSnapshotAssemblerSlicesLargeWindowsAndMarksProvenBounds() throws {
        let samples = (0..<4000).map { index in
            MKVSampleModel(pts: Double(index) * 0.04, dts: nil, duration: 0.04,
                           offset: Int64(index) * 100, size: 100, keyframe: index % 12 == 0)
        }
        var window = MKVSampleWindow()
        window.update(with: samples, maxSamples: 4096)
        let large = MKVSnapshotAssembler.makeSnapshot(
            window: window,
            trackBounds: .init(firstOffset: samples.first?.offset, lastOffset: samples.last?.offset),
            revision: 7, anchorSeconds: 80, anchorOffset: nil,
            timeline: .presentation, direction: nil, analysisCache: nil
        )
        XCTAssertEqual(large.revision, 7)
        XCTAssertLessThanOrEqual(large.samples.count, 2048 + 128)
        XCTAssertTrue(large.samples.contains { $0.offset == 200_000 }, "the anchor sample must be in the sliced view")
        XCTAssertFalse(large.reachesTrackHead)
        XCTAssertTrue(large.reachesTrackTail)

        var small = MKVSampleWindow()
        small.update(with: Array(samples.prefix(100)), maxSamples: 4096)
        let whole = MKVSnapshotAssembler.makeSnapshot(
            window: small,
            trackBounds: .init(firstOffset: samples[0].offset, lastOffset: samples[99].offset),
            revision: 3, anchorSeconds: 2.0, anchorOffset: nil,
            timeline: .presentation, direction: nil, analysisCache: nil
        )
        XCTAssertEqual(whole.samples.count, 100)
        XCTAssertTrue(whole.reachesTrackHead)
        XCTAssertTrue(whole.reachesTrackTail)

        let empty = MKVSnapshotAssembler.makeSnapshot(
            window: nil, trackBounds: .init(firstOffset: nil, lastOffset: nil),
            revision: 9, anchorSeconds: 1, anchorOffset: nil,
            timeline: .presentation, direction: nil, analysisCache: nil
        )
        XCTAssertTrue(empty.samples.isEmpty)
        XCTAssertEqual(empty.revision, 9)
    }

    // MARK: - Ported debug self-check invariants

    func testSnapshotMergeDeduplicatesOverlapsAndPrefersExplicitTiming() throws {
        let existing = [
            MKVSampleModel(pts: 0.0, dts: nil, duration: 0.04, offset: 100, size: 10, keyframe: true),
            MKVSampleModel(pts: 0.04, dts: nil, duration: 0.04, offset: 120, size: 10, keyframe: false)
        ]
        let incoming = [
            MKVSampleModel(pts: 0.04, dts: nil, duration: 0.04, offset: 120, size: 10, keyframe: false),
            MKVSampleModel(pts: 0.08, dts: nil, duration: 0.04, offset: 140, size: 10, keyframe: false)
        ]
        XCTAssertEqual(MKVSnapshotMerge.mergeSamples(existing: existing, incoming: incoming).map(\.offset), [100, 120, 140],
                       "shared offsets must collapse and stay ordered")

        let nilDTS = [MKVSampleModel(pts: 1.0, dts: nil, duration: 0.04, offset: 500, size: 10, keyframe: false)]
        let explicitDTS = [MKVSampleModel(pts: 1.0, dts: 0.96, duration: 0.04, offset: 500, size: 10, keyframe: false)]
        let prefersIncomingDTS = MKVSnapshotMerge.mergeSamples(existing: nilDTS, incoming: explicitDTS)
        XCTAssertEqual(prefersIncomingDTS.count, 1)
        XCTAssertEqual(prefersIncomingDTS[0].dts, 0.96, "an explicit-DTS duplicate must win over the nil-DTS record")

        let keepsExistingDTS = MKVSnapshotMerge.mergeSamples(existing: explicitDTS, incoming: nilDTS)
        XCTAssertEqual(keepsExistingDTS.count, 1)
        XCTAssertEqual(keepsExistingDTS[0].dts, 0.96, "an incoming nil-DTS duplicate must not regress explicit timing")
    }

    func testCursorPositionMathAnchorsDurationsAndGapValidation() throws {
        let raw = samples((0..<5).map { Double($0) * 0.04 })
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        let snapshot = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1)

        XCTAssertEqual(MKVCursorPositionMath.decodeIndex(forDecodeOrderKey: records[2].offset, in: records), 2)
        XCTAssertNil(MKVCursorPositionMath.decodeIndex(forDecodeOrderKey: 9_999, in: records))
        XCTAssertEqual(MKVCursorPositionMath.decodeIndexNearest(toPresentationPTS: 0.06, in: snapshot), 1)
        XCTAssertEqual(MKVCursorPositionMath.decodeIndexNearest(toDecodeSeconds: 0.10, in: snapshot), 2)
        XCTAssertEqual(MKVCursorPositionMath.decodeIndex(forDecodeAnchor: 0.06, direction: .forward, in: snapshot), 2,
                       "forward anchoring picks the first decode time at or after the target")
        XCTAssertEqual(MKVCursorPositionMath.decodeIndex(forDecodeAnchor: 0.06, direction: .backward, in: snapshot), 1)
        XCTAssertEqual(MKVCursorPositionMath.decodeIndex(forPresentationAnchor: 0.06, direction: .forward, in: snapshot), 2)
        XCTAssertEqual(MKVCursorPositionMath.decodeIndex(forPresentationAnchor: 0.06, direction: .backward, in: snapshot), 1)

        XCTAssertEqual(MKVCursorPositionMath.approximateStepDuration(
            sampleDuration: 0.02, frameDurationNanoseconds: 40_000_000, isAudio: false, samplesPerFrame: 0, sampleRate: 0),
            0.02, accuracy: 1e-9, "an explicit sample duration wins")
        XCTAssertEqual(MKVCursorPositionMath.approximateStepDuration(
            sampleDuration: nil, frameDurationNanoseconds: 40_000_000, isAudio: false, samplesPerFrame: 0, sampleRate: 0),
            0.04, accuracy: 1e-9)
        XCTAssertEqual(MKVCursorPositionMath.approximateStepDuration(
            sampleDuration: nil, frameDurationNanoseconds: 0, isAudio: true, samplesPerFrame: 1_024, sampleRate: 48_000),
            1_024.0 / 48_000.0, accuracy: 1e-9)
        XCTAssertEqual(MKVCursorPositionMath.approximateStepDuration(
            sampleDuration: nil, frameDurationNanoseconds: 0, isAudio: false, samplesPerFrame: 0, sampleRate: 0),
            0.040, accuracy: 1e-9)

        let decodeTimeline = records.map { $0.dts ?? 0 }
        XCTAssertFalse(MKVCursorPositionMath.isSuspiciousDecodeGap(
            samples: records, decodeTimeline: decodeTimeline, from: 0, to: 4, fallbackStepSeconds: 0.04))
        var broken = records
        broken[2].nextDecodeOffset = 9_999
        XCTAssertTrue(MKVCursorPositionMath.isSuspiciousDecodeGap(
            samples: broken, decodeTimeline: decodeTimeline, from: 0, to: 4, fallbackStepSeconds: 0.04),
            "a canonical chain break must be suspicious")
    }

    func testBlockedObservationDrainDoesNotBlockLocalCompletionOrGrowPending() async throws {
        let gate = ControlledProbeCalls()
        await gate.blockNextRange()
        let mailbox = SequentialObservationMailbox { _ in await gate.started(0..<1) }
        let token = SequentialObservationToken(id: "held", track: 0)
        mailbox.submit(token.event(offset: 1))
        await gate.waitForRangeCount(1)
        for offset in 2...100 { mailbox.submit(token.event(offset: Int64(offset))) }
        XCTAssertEqual(mailbox.pendingCount, 1)
        let raw = samples((0..<50).map { Double($0) * 0.04 })
        let model = model(raw, depth: 0)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model, atEnd: true, atHead: true)
        let current = cursor(MKVTrackReader(trackModel: model, revision: 1), samples: records)
        var complete = false
        current.stepInDecodeOrder(by: 30) { XCTAssertEqual($0, 30); XCTAssertNil($1); complete = true }
        XCTAssertTrue(complete)
        mailbox.stop()
        XCTAssertEqual(mailbox.pendingCount, 0)
        mailbox.submit(token.event(kind: .terminalEnd))
        XCTAssertEqual(mailbox.pendingCount, 0)
        await gate.release()
    }

    func testPreparedAudioProjectionPreservesOpusTrimDeliveryAndRounding() throws {
        var records = samples([-0.0065, 0.0135, 0.0335])
        for index in records.indices {
            records[index].dts = records[index].pts
            records[index].duration = 0.02
            records[index].hasCanonicalTiming = true
            records[index].nextDecodeOffset = index + 1 < records.count ? records[index + 1].offset : nil
        }
        records[0].trimStartNanoseconds = 6_500_000
        records[2].trimEndNanoseconds = 1_000_000
        var audio = model(records, depth: 0, type: .audio)
        audio.codec = "A_OPUS"; audio.sampleRate = 48_000; audio.timescale = 48_000
        let current = cursor(MKVTrackReader(trackModel: audio, revision: 1), samples: records)
        let view = try XCTUnwrap(current.preparedView)
        for (index, sample) in records.enumerated() {
            XCTAssertEqual(view.projection.records[index].pts, MKVAudioSampleBufferBuilder.time(seconds: sample.pts, scale: 48_000))
            XCTAssertEqual(view.projection.records[index].duration, MKVAudioSampleBufferBuilder.time(seconds: sample.duration!, scale: 48_000))
        }
        XCTAssertTrue(view.projection.records[0].customDelivery)
        XCTAssertFalse(view.projection.records[1].customDelivery)
        XCTAssertTrue(view.projection.records[2].customDelivery)
        XCTAssertThrowsError(try current.sampleLocation()) { XCTAssertEqual(($0 as NSError).code, MEError.Code.locationNotAvailable.rawValue) }
    }

    func testStrippedVideoUsesCustomDeliveryWithCanonicalTiming() async throws {
        let raw = samples([0, 0.04])
        var video = model(raw, depth: 0)
        video.strippedHeader = Data([0, 0, 0])
        var records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: video, atEnd: true, atHead: true)
        records[1].keyframe = false
        let current = cursor(MKVTrackReader(trackModel: video, revision: 1), samples: records)
        let view = try XCTUnwrap(current.preparedView)
        XCTAssertTrue(view.projection.records.allSatisfy { $0.customDelivery && $0.storageRange == nil })
        XCTAssertThrowsError(try current.sampleLocation()) {
            XCTAssertEqual(($0 as NSError).code, MEError.Code.locationNotAvailable.rawValue)
        }

        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264,
            width: 1920, height: 1080, extensions: nil, formatDescriptionOut: &format), noErr)
        records[0].size = 2
        records[1].size = 3
        let restored = try await MKVAudioSampleBufferBuilder.readPackets(
            records, restoring: XCTUnwrap(video.strippedHeader), fileLength: 1000
        ) { offset, size in
            XCTAssertEqual(size, offset == records[0].offset ? 2 : 3)
            return offset == records[0].offset ? Data([1, 0x65]) : Data([2, 0x41, 0xff])
        }
        XCTAssertEqual(restored.data, Data([0, 0, 0, 1, 0x65, 0, 0, 0, 2, 0x41, 0xff]))
        let buffer = try MKVAudioSampleBufferBuilder.makeCompressedBuffer(
            packets: restored.packets, data: restored.data, format: XCTUnwrap(format), timescale: 1_000_000_000)
        XCTAssertEqual(CMSampleBufferGetSampleSize(buffer, at: 0), 5)
        XCTAssertEqual(CMSampleBufferGetSampleSize(buffer, at: 1), 6)
        var timing = CMSampleTimingInfo()
        XCTAssertEqual(CMSampleBufferGetSampleTimingInfo(buffer, at: 1, timingInfoOut: &timing), noErr)
        XCTAssertEqual(timing.presentationTimeStamp, view.projection.records[1].pts)
        XCTAssertEqual(timing.decodeTimeStamp, view.projection.records[1].dts)
        XCTAssertEqual(timing.duration, view.projection.records[1].duration)
    }

    func testPreparedPreparationRejectsInvalidStorageAndBindsAnalysis() throws {
        let raw = samples([0, 0.04, 0.08])
        let trackModel = model(raw, depth: 0)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let track = MKVTrackReader(trackModel: trackModel, revision: 1)
        let cache = PreparedCursorViewCache()
        for defect in 0..<3 {
            var invalid = records
            switch defect {
            case 0: invalid[1].offset = -1
            case 1: invalid[1].offset = Int64.max
            default: invalid[1].duration = .infinity
            }
            let snapshot = MKVCursorSnapshotBuilder.makeSnapshot(samples: invalid, revision: 1)
            XCTAssertThrowsError(try cache.prepare(snapshot: snapshot, track: track))
        }
        let valid = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1)
        var changed = records; changed[1].keyframe.toggle()
        let snapshot = MKVCursorSnapshotBuilder.makeSnapshot(samples: changed, revision: 1)
        XCTAssertFalse(snapshot.analysis === valid.analysis)
        XCTAssertEqual(snapshot.samples, snapshot.analysis.samples)
        XCTAssertNoThrow(try cache.prepare(snapshot: snapshot, track: track))

    }

    func testSampleCursorRunsAgainstProtocolTrackWithoutMatroskaReaderTypes() async throws {
        final class MemoryTrack: SampleCursorTrack, @unchecked Sendable {
            let model: MediaTrackModel
            let snapshot: MediaCursorCacheSnapshot
            let revision = 1
            var modelIndex: Int { 0 }
            var trackID: CMPersistentTrackID { 1 }
            var mediaType: CMMediaType { kCMMediaType_Video }
            var formatDescription: CMFormatDescription? { nil }
            var latestTrackModel: MediaTrackModel { model }
            var timescaleValue: Int { model.timescale }
            var frameDurationValue: Int64 { 0 }
            var samplesPerFrameValue: Int { 0 }
            var sampleRateValue: Double { 0 }
            var hasNonTrivialFrameReordering: Bool { false }
            var cursorHost: (any SampleCursorHost)? { nil }

            init(model: MediaTrackModel, snapshot: MediaCursorCacheSnapshot) {
                self.model = model
                self.snapshot = snapshot
            }
            func cursorPreparationState() -> (model: MediaTrackModel, revision: Int) { (model, revision) }
            func cursorCacheSnapshot() -> MediaCursorCacheSnapshot { snapshot }
            func expandCursorCache(timeline: MediaSampleCoverageTimeline, targetSeconds: Double?,
                                   snapshotAnchorSeconds: Double?, forceWindowReload: Bool,
                                   continuationDirection: SeekContinuationDirection?,
                                   targetSelection: SeekTargetSelection) async throws -> MediaCursorCacheSnapshot { snapshot }
            func makeCursorSession() -> (any SampleCursorSession)? { nil }
        }

        let raw = samples([0, 0.04, 0.08, 0.12])
        let trackModel = model(raw, depth: 0)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let snapshot = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1,
                                                             reachesTrackHead: true, reachesTrackTail: true)
        let track = MemoryTrack(model: trackModel, snapshot: snapshot)
        let cursor = SampleCursor(trackReader: track, startIndex: 0,
                                  initialCache: snapshot,
                                  preparedView: try track.prepareCursorView(snapshot))
        XCTAssertNotNil(cursor.preparedView)
        let moved = await step(cursor, count: 2)
        XCTAssertEqual(moved.0, 2); XCTAssertNil(moved.1)
        XCTAssertEqual(cursor.currentIndex, 2)
        let copy = try XCTUnwrap(cursor.copy() as? SampleCursor)
        let copied = await step(copy, count: 1)
        XCTAssertEqual(copied.0, 1); XCTAssertNil(copied.1)
        XCTAssertEqual(cursor.currentIndex, 2)
        XCTAssertEqual(copy.currentIndex, 3)
    }
}
