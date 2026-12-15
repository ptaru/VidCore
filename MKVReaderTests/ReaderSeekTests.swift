import AVFoundation
import CoreMedia
import XCTest
@testable import MKV

extension ReaderTests {
    func testFloorAndCeilingProofsRequireTheirSelectedSafeRecord() throws {
        let raw = samples((0..<20).map { Double($0) * 0.04 })
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw), atEnd: true, atHead: true)
        let view = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1)
        for selection: SeekTargetSelection in [.floor, .ceiling] {
            let request = SeekRequest(trackIndex: 0, timeline: .presentation, targetSeconds: 0.075,
                snapshotAnchorSeconds: 0.075, forceReload: false,
                continuationDirection: nil, targetSelection: selection)
            let outcome = SeekOperationEvaluator().evaluate(request: request, snapshot: view, reorderDepth: 2, loadedRange: 0..<2000)
            if selection == .floor {
                if case .needsReconstruction(.targetNeighborhood) = outcome {} else { XCTFail("floor lies in unproven predecessor guard") }
            } else {
                if case .satisfied(let proof) = outcome { XCTAssertEqual(proof.request.targetSelection, .ceiling) }
                else { XCTFail("ceiling lies in safe interior") }
            }
        }
    }

    func testOperationProofRejectsMinimalNoDisplayProgressAndBrokenChains() throws {
        var records = samples([0, 5, 1, 2, 3, 4])
        for i in records.indices {
            records[i].hasCanonicalTiming = true; records[i].dts = Double(i) - 2
            records[i].nextDecodeOffset = i + 1 < records.count ? records[i + 1].offset : nil
        }
        let request = SeekRequest(trackIndex: 0, timeline: .presentation, targetSeconds: 5,
            snapshotAnchorSeconds: 5, forceReload: false,
            continuationDirection: .forward, anchorOffset: records[1].offset)
        let evaluator = SeekOperationEvaluator()
        let view = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1)
        if case .needsReconstruction(.presentationProgress) = evaluator.evaluate(request: request,
            snapshot: view, reorderDepth: 2, loadedRange: 0..<1000) {} else { XCTFail("coded successors are not presentation progress") }
        let tail = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1, reachesTrackTail: true)
        if case .satisfied(let proof) = evaluator.evaluate(request: request, snapshot: tail, reorderDepth: 2, loadedRange: 0..<1000) {
            XCTAssertEqual(proof.coverage.status, .boundaryPinned)
        } else { XCTFail("known tail must explain exhaustion") }
        records[2].nextDecodeOffset = nil
        let broken = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 2, reachesTrackTail: true)
        if case .needsReconstruction(.brokenSuccessorChain) = evaluator.evaluate(request: request,
            snapshot: broken, reorderDepth: 2, loadedRange: 0..<1000) {} else { XCTFail("boundary cannot repair a broken chain") }
        records[2].duration = nil
        let invalid = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 3)
        if case .unsupported = evaluator.evaluate(request: request, snapshot: invalid,
            reorderDepth: 2, loadedRange: 0..<1000) {} else { XCTFail("invalid records cannot supply synchronous timing") }
    }

    func testOperationProofDoesNotInferBoundaryFromByteProximityOrNearbyTimes() throws {
        let raw = samples([100, 100.04, 100.08, 100.12])
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        let view = MKVCursorSnapshotBuilder.makeSnapshot(samples: canonical, revision: 1)
        for target in [0.0, 99.99, 100.13, 200] {
            let request = SeekRequest(trackIndex: 0, timeline: .decode, targetSeconds: target,
                snapshotAnchorSeconds: target, forceReload: false, continuationDirection: nil)
            if case .satisfied = SeekOperationEvaluator().evaluate(request: request, snapshot: view,
                reorderDepth: 0, loadedRange: 0..<1000) { XCTFail("unproven boundary target=\(target)") }
        }
        let absent = SeekRequest(trackIndex: 0, timeline: .decode, targetSeconds: 100.04,
            snapshotAnchorSeconds: 100.04, forceReload: false,
            continuationDirection: .forward, anchorOffset: 9999)
        if case .needsReconstruction(.anchorAbsent) = SeekOperationEvaluator().evaluate(request: absent,
            snapshot: view, reorderDepth: 0, loadedRange: 0..<1000) {} else { XCTFail("exact identity required") }
    }

    func testPreparedEvaluatorMatchesLinearReferenceAcrossNavigationProfiles() throws {
        var canonical = samples([0, 0.12, 0.04, 0.04, 0.16, 0.20])
        for i in canonical.indices {
            canonical[i].dts = Double(i) * 0.01
            canonical[i].hasCanonicalTiming = true
            canonical[i].nextDecodeOffset = i + 1 < canonical.count ? canonical[i + 1].offset : nil
        }
        let analysis = MKVCursorSampleAnalysis(samples: canonical)
        for defect in 0..<7 {
            var records = canonical
            switch defect {
            case 1: records[2].duration = nil
            case 2: records[2].nextDecodeOffset = nil
            case 3: records[2].hasCanonicalTiming = false
            case 4: records[2].pts = .nan
            case 5: records[2].dts = .infinity
            case 6: records[2].dts = records[2].pts + 1
            default: break
            }
            for suppliedAnalysis in [false, true] {
                for head in [false, true] {
                    for tail in [false, true] {
                        // Snapshots bind records and derived arrays to a single analysis.
                        let view = MKVCursorCacheSnapshot(revision: 1,
                            analysis: suppliedAnalysis && records == canonical ? analysis : MKVCursorSampleAnalysis(samples: records),
                            reachesTrackHead: head, reachesTrackTail: tail)
                        for timeline in [MKVSampleCoverageTimeline.decode, .presentation] {
                            for depth in [-1, 0, 1, 2, 64, 65] {
                                for selection in [SeekTargetSelection.floor, .ceiling] {
                                    var requests = [-0.1, 0, 0.02, 0.04, 0.06, 0.12, 0.20, 1, .nan].map { target in
                                        SeekRequest(trackIndex: 0, timeline: timeline, targetSeconds: target,
                                            snapshotAnchorSeconds: target, forceReload: false,
                                            continuationDirection: nil, targetSelection: selection)
                                    }
                                    for direction in [SeekContinuationDirection.backward, .forward] {
                                        for offset in canonical.map(\.offset) + [-1, 9999] {
                                            requests.append(.init(trackIndex: 0, timeline: timeline, targetSeconds: 0.04,
                                                snapshotAnchorSeconds: 0.04, forceReload: false,
                                                continuationDirection: direction, anchorOffset: offset, targetSelection: selection))
                                        }
                                    }
                                    for request in requests {
                                        let expected = referenceSeekOutcome(request: request, snapshot: view, reorderDepth: depth, loadedRange: 25..<999)
                                        let actual = SeekOperationEvaluator().evaluate(request: request, snapshot: view, reorderDepth: depth, loadedRange: 25..<999)
                                        switch (expected, actual) {
                                        case (.unsupported, .unsupported): break
                                        case (.needsReconstruction(let a), .needsReconstruction(let b)): XCTAssertEqual(a, b)
                                        case (.satisfied(let a), .satisfied(let b)):
                                            XCTAssertEqual(a.coverage.status, b.coverage.status)
                                            XCTAssertEqual(a.coverage.lowerBoundSeconds, b.coverage.lowerBoundSeconds)
                                            XCTAssertEqual(a.coverage.upperBoundSeconds, b.coverage.upperBoundSeconds)
                                            XCTAssertEqual(a.coverage.loadedByteRange, b.coverage.loadedByteRange)
                                            XCTAssertEqual(a.snapshot.samples, b.snapshot.samples)
                                        default: XCTFail("outcome mismatch defect=\(defect) timeline=\(timeline) depth=\(depth)")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testContiguousWindowReuseRetainsNearestTiesDisjointChainsAndTrackIdentity() throws {
        var records = samples([0, 2, 2, 4, 1, 3])
        for i in records.indices {
            records[i].dts = Double(i) - 6
            records[i].hasCanonicalTiming = true
            records[i].nextDecodeOffset = i + 1 < records.count ? records[i + 1].offset : nil
        }
        let disjoint = Array(records.prefix(3)) + Array(records.suffix(2))
        let store = MKVCursorWindowStore()
        func ingest(_ slices: [MKVSampleChunk.TrackSlice]) {
            store.ingest(.init(source: .parsed, tracks: slices))
        }
        ingest([.init(trackIndex: 0, samples: disjoint), .init(trackIndex: 1, samples: Array(records.suffix(2)))])
        let first = try XCTUnwrap(store.contiguousWindow(for: 0, around: 1.5, timeline: .presentation))
        XCTAssertEqual(first.samplesByOffset, Array(records.prefix(3)))
        let count = store.contiguousDerivationCount
        XCTAssertEqual(store.contiguousWindow(for: 0, around: 1.5, timeline: .presentation)?.samplesByOffset, first.samplesByOffset)
        XCTAssertEqual(store.contiguousDerivationCount, count)
        // Equal PTS chooses the first offset, as does an equidistant nearest-time query.
        XCTAssertEqual(store.contiguousWindow(for: 0, around: 2, timeline: .presentation)?.samplesByOffset, first.samplesByOffset)
        XCTAssertEqual(store.contiguousWindow(for: 0, around: -1, timeline: .decode)?.samplesByOffset, Array(records.suffix(2)))
        XCTAssertEqual(store.contiguousWindow(for: 1, around: 2, timeline: .presentation)?.samplesByOffset, Array(records.suffix(2)))
        for offset in [Int64(-1), 101, 9999] {
            XCTAssertNil(store.contiguousWindow(for: 0, around: 2, timeline: .presentation, anchorOffset: offset))
        }
        for record in disjoint {
            let expected = record.offset <= records[2].offset ? Array(records.prefix(3)) : Array(records.suffix(2))
            XCTAssertEqual(store.contiguousWindow(for: 0, around: nil, timeline: .decode, anchorOffset: record.offset)?.samplesByOffset, expected)
        }
        let priorRevision = store.revision
        ingest([.init(trackIndex: 0, samples: disjoint, reachesTrackHead: true, reachesTrackTail: true, reorderDepth: 2)])
        XCTAssertNotEqual(store.revision, priorRevision)
        XCTAssertEqual(store.reorderDepth(for: 0), 2)
        let before = store.contiguousDerivationCount
        _ = store.contiguousWindow(for: 0, around: nil, timeline: .decode, anchorOffset: records.last!.offset)
        XCTAssertEqual(store.contiguousDerivationCount, before + 1)
        // Filling the missing exact edge invalidates the cached disjoint chain.
        ingest([.init(trackIndex: 0, samples: [records[3]])])
        XCTAssertEqual(store.contiguousWindow(for: 0, around: 1.5, timeline: .presentation)?.samplesByOffset, records)
    }

    func testResolverExposesMissingContextWithoutPublishingPrivateRecords() throws {
        var raw = samples((0..<80).map { Double($0) * 0.04 })
        for i in raw.indices { raw[i].keyframe = i % 20 == 0 }
        let input = snapshot(model(Array(raw[5..<65])), range: 500..<6500, head: false, tail: false)
        let prepared = try MKVCanonicalTimelineStore.prepare(input, trackIndex: 0)
        let chunk = try MKVCanonicalTimelineStore().install(prepared)
        let slice = try XCTUnwrap(chunk.tracks.first)
        let evidence = try XCTUnwrap(slice.reconstructionEvidence)
        XCTAssertTrue(evidence.needsPredecessor); XCTAssertTrue(evidence.needsSuccessor)
        XCTAssertTrue(slice.samples.allSatisfy(\.hasCanonicalTiming))
        XCTAssertFalse(slice.samples.contains { $0.offset == raw[5].offset || $0.offset == raw[64].offset })
    }

    func testPresentationEdgeRepairCrossesCachedRawCoverageWithBoundedWork() async throws {
        let mib: Int64 = 1024 * 1024
        var raw = samples((0..<1200).map { Double($0) * 0.04 })
        for i in raw.indices {
            raw[i].offset = 40 * mib + Int64(i) * 20_000
            raw[i].size = 19_968
            raw[i].keyframe = i % 120 == 0
        }
        // Reordered pictures in 120-frame units reproduce a guarded presentation edge inside multi-MiB raw coverage.
        for i in stride(from: 1, to: raw.count - 1, by: 3) where (i + 1) % 120 != 0 {
            let pts = raw[i].pts; raw[i].pts = raw[i + 1].pts; raw[i + 1].pts = pts
        }
        let track = model(raw)
        let initialRange = raw[240].offset..<raw[840].offset
        let initial = snapshot(model(Array(raw[240..<840])), range: initialRange, head: false, tail: false)
        let published = try MKVCanonicalTimelineStore.prepare(initial, trackIndex: 0)
        let initialChunk = try MKVCanonicalTimelineStore().install(published)
        let records = initialChunk.tracks[0].samples
        XCTAssertEqual(records.count, 240)
        let ordered = records.sorted { $0.pts < $1.pts }
        let baseline = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        let map = SeekMap(fileLength: 512 * mib, durationSeconds: 7195, anchorsByTrack: [:],
            statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04,
                                  estimatedGOPSeconds: 4.8, maxReorderFrames: 2)], revision: 1)
        for direction: SeekContinuationDirection in [.forward, .backward] {
            let anchor = direction == .forward ? ordered[ordered.count - 3] : ordered[2]
            let provider = try CachedTimingUnitProvider(model: track, initial: initial)
            let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
            let request = SeekRequest(trackIndex: 0, timeline: .presentation, targetSeconds: anchor.pts,
                snapshotAnchorSeconds: anchor.pts, forceReload: false,
                continuationDirection: direction, anchorOffset: anchor.offset, remainingCount: Int64(direction.rawValue))
            let result = try await session.expand(request)
            let ranges = await provider.ranges
            XCTAssertEqual(ranges.count, 2, "Skip further probes returning the same private page edge")
            let repair = try XCTUnwrap(ranges.last)
            XCTAssertTrue(repair.contains(anchor.offset))
            if direction == .forward { XCTAssertGreaterThan(repair.upperBound, initialRange.upperBound) }
            else { XCTAssertLessThan(repair.lowerBound, initialRange.lowerBound) }
            XCTAssertLessThan(ranges.reduce(Int64(0)) { $0 + $1.upperBound - $1.lowerBound }, 32 * mib)
            XCTAssertEqual(result.proof.status, .exact)
            for sample in result.snapshot.samples { XCTAssertEqual(sample, baseline.first { $0.offset == sample.offset }) }
            let retained = result.snapshot.samples.filter { sample in records.contains { $0.offset == sample.offset } }
            XCTAssertFalse(retained.isEmpty)
            for sample in retained { XCTAssertEqual(sample, records.first { $0.offset == sample.offset }) }
            let repeated = try await session.expand(request)
            XCTAssertEqual(repeated.attempts, 0)
            XCTAssertEqual(repeated.snapshot.samples, result.snapshot.samples)
        }
    }

    func testDecodeContinuationRepairsLargeCachedPageWithoutRetimingAnchor() async throws {
        let mib: Int64 = 1024 * 1024
        var raw = samples((0..<1440).map { Double($0) * 0.04 })
        for i in raw.indices {
            raw[i].offset = 40 * mib + Int64(i) * 300_000
            raw[i].size = 299_968
            raw[i].keyframe = i % 120 == 0
        }
        let track = model(raw)
        let initialRange = raw[240].offset..<raw[840].offset
        let initial = snapshot(model(Array(raw[240..<840])), range: initialRange, head: false, tail: false)
        let initialChunk = try MKVCanonicalTimelineStore().ingest(initial,
            trackIndex: 0)
        let baseline = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        let map = SeekMap(fileLength: 1024 * mib, durationSeconds: 7195, anchorsByTrack: [:],
            statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04,
                estimatedGOPSeconds: 4.8, maxReorderFrames: 2)], revision: 1)
        for direction: SeekContinuationDirection in [.forward, .backward] {
            let initialRecords = try XCTUnwrap(initialChunk.tracks.first?.samples)
            let anchor = try XCTUnwrap(direction == .forward ? initialRecords.last : initialRecords.first)
            let provider = try CachedTimingUnitProvider(model: track, initial: initial)
            let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
            let request = SeekRequest(trackIndex: 0, timeline: .decode, targetSeconds: anchor.dts,
                snapshotAnchorSeconds: anchor.dts, forceReload: false,
                continuationDirection: direction, anchorOffset: anchor.offset, remainingCount: Int64(direction.rawValue))
            let result = try await session.expand(request)
            let ranges = await provider.ranges
            XCTAssertLessThan(ranges.reduce(Int64(0)) { $0 + $1.upperBound - $1.lowerBound }, 256 * mib)
            XCTAssertEqual(result.proof.status, .exact)
            XCTAssertEqual(result.snapshot.samples.first { $0.offset == anchor.offset }, anchor)
            if direction == .forward {
                XCTAssertTrue(result.snapshot.samples.contains { $0.offset == anchor.nextDecodeOffset })
            } else {
                XCTAssertTrue(result.snapshot.samples.contains { $0.nextDecodeOffset == anchor.offset })
            }
            for sample in result.snapshot.samples { XCTAssertEqual(sample, baseline.first { $0.offset == sample.offset }) }
        }
    }

    func testInitialTargetRepairsCachedPrivateTimingEdgesLocally() async throws {
        let mib: Int64 = 1024 * 1024
        var raw = samples((0..<1200).map { Double($0) * 0.04 })
        for i in raw.indices {
            raw[i].offset = 40 * mib + Int64(i) * 20_000
            raw[i].size = 19_968; raw[i].keyframe = i % 120 == 0
        }
        for i in stride(from: 1, to: raw.count - 1, by: 3) where (i + 1) % 120 != 0 {
            let pts = raw[i].pts; raw[i].pts = raw[i + 1].pts; raw[i + 1].pts = pts
        }
        let track = model(raw)
        let initialRange = raw[240].offset..<(raw[840].offset + 1)
        let initial = snapshot(model(Array(raw[240..<840])), range: initialRange, head: false, tail: false)
        let published = try MKVCanonicalTimelineStore().ingest(initial, trackIndex: 0)
            .tracks[0].samples.sorted { $0.pts < $1.pts }
        let baseline = try MKVCanonicalTimelineStore.resolve(samples: raw, model: track, atEnd: true, atHead: true)
        let cues: [SeekMap.Anchor] = stride(from: 0, to: raw.count, by: 120).map {
            .init(timeSeconds: raw[$0].pts, clusterOffset: raw[$0].offset, isKeyframeAligned: true)
        }
        let map = SeekMap(fileLength: 512 * mib, durationSeconds: 7195,
            anchorsByTrack: [0: cues, -1: cues],
            statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04,
                                  estimatedGOPSeconds: 4.8, maxReorderFrames: 2)], revision: 1)
        // Targets in a withheld unit or the page's 240-frame reorder guard must reconstruct locally before publication.
        for (predecessor, target) in [(true, raw[300].pts + 0.01), (false, raw[660].pts + 0.01),
                                      (true, published[1].pts + 0.01), (false, published[published.count - 2].pts + 0.01)] {
            let provider = try CachedTimingUnitProvider(model: track, initial: initial)
            let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
            let request = SeekRequest(trackIndex: 0, timeline: .presentation, targetSeconds: target,
                snapshotAnchorSeconds: target, forceReload: false,
                continuationDirection: nil)
            let result = try await session.bootstrap(request)
            let ranges = await provider.ranges
            XCTAssertEqual(ranges.count, 2)
            let first = try XCTUnwrap(ranges.first), repair = try XCTUnwrap(ranges.last)
            XCTAssertGreaterThanOrEqual(first.lowerBound, initialRange.lowerBound)
            XCTAssertLessThanOrEqual(first.upperBound, initialRange.upperBound)
            if predecessor { XCTAssertLessThan(repair.lowerBound, initialRange.lowerBound) }
            else { XCTAssertGreaterThan(repair.upperBound, initialRange.upperBound) }
            XCTAssertLessThan(ranges.reduce(Int64(0)) { $0 + $1.upperBound - $1.lowerBound }, 32 * mib)
            XCTAssertEqual(result.proof.status, .exact)
            let selected = result.snapshot.samples.filter { $0.pts <= target }.max { $0.pts < $1.pts }
            let expected = baseline.filter { $0.pts <= target }.max { $0.pts < $1.pts }
            XCTAssertEqual(selected, expected)
            for sample in result.snapshot.samples { XCTAssertEqual(sample, baseline.first { $0.offset == sample.offset }) }
            let repeated = try await session.bootstrap(request)
            XCTAssertEqual(repeated.attempts, 0)
        }
    }

    func testLargeRepairRetainsTargetAndProofIsBoundToTrimmedView() async throws {
        let raw = samples((0..<9000).map { Double($0) * 0.04 })
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        let provider = FixtureChunkProvider(samples: canonical, provenTail: true)
        let map = SeekMap(fileLength: 1024 * 1024 * 1024, durationSeconds: 360,
            anchorsByTrack: [:], statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04,
            estimatedGOPSeconds: 1, maxReorderFrames: 0)], revision: 1)
        let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
        for target in [20.0, 330.0, 20.0] {
            let result = try await session.expand(.init(trackIndex: 0, timeline: .presentation, targetSeconds: target,
                snapshotAnchorSeconds: target, forceReload: true, continuationDirection: nil))
            XCTAssertTrue(result.snapshot.samples.contains { abs($0.pts - target) < 0.001 })
            XCTAssertLessThanOrEqual(result.snapshot.samples.count, 2176)
            XCTAssertEqual(result.proof.sampledCount, result.snapshot.samples.count)
            XCTAssertEqual(result.operationProof.request.targetSeconds, target)
            XCTAssertEqual(result.operationProof.snapshot.samples, result.snapshot.samples)
        }
    }

    func testInvalidRefillFailsBeforeCommittingCursorTiming() async throws {
        let raw = samples((0..<100).map { Double($0) * 0.04 })
        let trackModel = model(raw, depth: 0)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        for field in 0..<4 {
            var invalid = records
            switch field {
            case 0: invalid[25].duration = nil
            case 1: invalid[25].pts = .nan
            case 2: invalid[25].dts = .infinity
            default: invalid[25].duration = 1e20
            }
            let provider = FixtureChunkProvider(samples: invalid, provenTail: true)
            let map = SeekMap(fileLength: 1_000_000, durationSeconds: 4, anchorsByTrack: [:],
                statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 1, maxReorderFrames: 0)], revision: 1)
            let session = MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0,
                fileLength: map.fileLength, chunkProvider: provider), trackIndex: 0)
            let cursor = MKVSampleCursor(trackReader: MKVTrackReader(trackModel: trackModel, revision: 1), startIndex: 0,
                cursorSession: session, initialCache: MKVCursorSnapshotBuilder.makeSnapshot(samples: Array(records.prefix(10)), revision: 1, reachesTrackHead: true))
            let original = cursor.presentationTimeStamp
            let originalDTS = cursor.decodeTimeStamp
            let result = await step(cursor, count: 50)
            XCTAssertEqual(result.0, 0); XCTAssertNotNil(result.1)
            XCTAssertEqual(cursor.presentationTimeStamp, original)
            XCTAssertEqual(cursor.decodeTimeStamp, originalDTS)
            XCTAssertEqual(cursor.currentSampleDuration.seconds, 0.04, accuracy: 1e-9)
        }
        if case .unsupported = SeekOperationEvaluator().evaluate(request: .init(trackIndex: 0, timeline: .decode,
            targetSeconds: 0.04, snapshotAnchorSeconds: 0.04, forceReload: false,
            continuationDirection: nil), snapshot: MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1),
            reorderDepth: 65, loadedRange: 0..<1000) {} else { XCTFail("profile violation requires explicit rejection") }
    }

    func testRepeatedUnusableViewExhaustsWithoutRemoteTailOrSuccess() async throws {
        let raw = samples([10, 10.04, 10.08, 10.12])
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        let provider = ScopedChunkProvider(samples: canonical, emptyFirst: false)
        let map = SeekMap(fileLength: 1024 * 1024 * 1024, durationSeconds: 1000,
            anchorsByTrack: [:], statsByTrack: [:], revision: 1)
        let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
        do {
            _ = try await session.expand(.init(trackIndex: 0, timeline: .presentation, targetSeconds: 10.12,
                snapshotAnchorSeconds: 10.12, forceReload: false,
                continuationDirection: .forward, anchorOffset: raw.last!.offset))
            XCTFail("unchanged unusable views cannot succeed")
        } catch { XCTAssertTrue(error is SeekError) }
        let ranges = provider.ranges()
        XCTAssertLessThanOrEqual(ranges.count, 8)
        XCTAssertEqual(Set(ranges).count, ranges.count)
        XCTAssertFalse(ranges.contains { $0.upperBound == map.fileLength })
        XCTAssertLessThanOrEqual(ranges.reduce(Int64(0)) { $0 + $1.upperBound - $1.lowerBound }, 256 * 1024 * 1024)
    }

    func testSeekEvaluationInvalidatesForBoundaryOnlyAndReorderOnlyIngestion() async throws {
        let raw = samples([10, 10.04, 10.08, 10.12])
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        do {
            for rejectReorder in [false, true] {
                let provider = EvidenceChunkProvider(samples: canonical, rejectReorder: rejectReorder)
                let map = SeekMap(fileLength: 1024 * 1024 * 1024, durationSeconds: 1000,
                    anchorsByTrack: [:], statsByTrack: [:], revision: 1)
                let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
                do {
                    let result = try await session.expand(.init(trackIndex: 0, timeline: .decode, targetSeconds: 10.12,
                        snapshotAnchorSeconds: 10.12, forceReload: false,
                        continuationDirection: .forward, anchorOffset: raw.last!.offset))
                    XCTAssertFalse(rejectReorder)

                    XCTAssertEqual(result.proof.status, .boundaryPinned)
                    XCTAssertTrue(result.snapshot.reachesTrackTail)
                    XCTAssertEqual(result.snapshot.samples, canonical)
                    XCTAssertEqual(result.proof.loadedByteRange,
                        result.loadedRanges.map(\.lowerBound).min()!..<result.loadedRanges.map(\.upperBound).max()!)
                } catch MKVProviderError.unsupported(let reason) {
                    XCTAssertTrue(rejectReorder)
                    XCTAssertTrue(reason.contains("Reorder depth"))
                }
            }
        }
    }

    func testPresentationContinuationRequiresDisplayProgressBeyondExactAnchor() async throws {
        var raw = samples((0..<480).map { Double($0) * 0.04 })
        raw[233].pts = 239 * 0.04
        for i in 234..<240 { raw[i].pts = Double(i - 1) * 0.04 }
        for i in raw.indices { raw[i].keyframe = i % 240 == 0 }
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 2), atEnd: true, atHead: true)
        let provider = ScopedChunkProvider(samples: canonical, emptyFirst: false, firstSampleCount: 240)
        let map = SeekMap(fileLength: 1024 * 1024 * 1024, durationSeconds: 20,
            anchorsByTrack: [:], statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 10, maxReorderFrames: 2)], revision: 1)
        let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
        let result = try await session.expand(.init(trackIndex: 0, timeline: .presentation, targetSeconds: raw[233].pts,
            snapshotAnchorSeconds: raw[233].pts, forceReload: false,
            continuationDirection: .forward, anchorOffset: raw[233].offset))
        XCTAssertTrue(result.snapshot.samples.contains { $0.pts > raw[233].pts })
        XCTAssertTrue(result.snapshot.samples.contains { $0.offset == raw[233].offset })
    }

    func testTargetedFallbackClosesLargeHEVCUnitsDespiteDenseOrBadCues() async throws {
        let mib: Int64 = 1024 * 1024
        var raw = samples((0..<2100).map { 70 + Double($0) / 30 })
        for i in raw.indices {
            raw[i].offset = 210 * mib + Int64(i) * 3 * mib / 30
            raw[i].keyframe = i % 300 == 0
            raw[i].duration = 1 / 30
        }
        var track = model(raw, depth: 2)
        track.codec = "V_MPEGH/ISO/HEVC"
        track.frameDuration = 33_333_333
        for badCue in [false, true] {
            let provider = LongGOPChunkProvider(model: track)
            let trackCues: [SeekMap.Anchor] = [100, 101].map {
                .init(timeSeconds: Double($0), clusterOffset: Int64($0) * 3 * mib, isKeyframeAligned: true)
            }
            // Cue clusters can be denser than codec sync pictures, and unverified offsets may be wrong; neither proves timing.
            let structuralCues: [SeekMap.Anchor] = [0, 99, 100, 101, 102].map {
                .init(timeSeconds: Double($0), clusterOffset: Int64($0 * 3 + (badCue ? 240 : 0)) * mib, isKeyframeAligned: true)
            }
            let map = SeekMap(fileLength: 1024 * mib, durationSeconds: 341,
                anchorsByTrack: [0: trackCues, -1: structuralCues],
                statsByTrack: [0: .init(medianStepSeconds: 1 / 30, p95StepSeconds: 1 / 30, estimatedGOPSeconds: 10, maxReorderFrames: 2)], revision: 1)
            let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
            let result = try await session.expand(.init(trackIndex: 0, timeline: .presentation, targetSeconds: 100.5,
                snapshotAnchorSeconds: 100.5, forceReload: false, continuationDirection: nil))
            XCTAssertNotEqual(result.proof.status, .insufficient)
            XCTAssertTrue(try XCTUnwrap(result.loadedRanges.last).contains(360 * mib))
            XCTAssertLessThanOrEqual(result.loadedRanges.reduce(Int64(0)) { $0 + $1.upperBound - $1.lowerBound }, 256 * mib)
            XCTAssertTrue(result.snapshot.samples.contains { abs($0.pts - 100.5) < 0.001 })
        }
    }

    func testTargetedBudgetClosesLongMPEG2SuccessorUnit() async throws {
        let mib: Int64 = 1024 * 1024
        var raw = samples((0..<2100).map { 70 + Double($0) / 30 })
        for i in raw.indices {
            raw[i].offset = 70 * mib + Int64(i) * mib / 30
            raw[i].keyframe = i % 300 == 0
            raw[i].duration = nil
        }
        var track = model(raw, depth: 2)
        track.codec = "V_MPEG2"
        track.frameDuration = nil
        let provider = LongGOPChunkProvider(model: track)
        let map = SeekMap(fileLength: 256 * mib, durationSeconds: 256,
            anchorsByTrack: [0: [.init(timeSeconds: 100, clusterOffset: 100 * mib, isKeyframeAligned: true),
                                .init(timeSeconds: 110, clusterOffset: 110 * mib, isKeyframeAligned: true)]],
            statsByTrack: [0: .init(medianStepSeconds: 1 / 30, p95StepSeconds: 1 / 30, estimatedGOPSeconds: 10, maxReorderFrames: 2)], revision: 1)
        let session = SeekSession(seekMap: map, trackIndex: 0, fileLength: map.fileLength, chunkProvider: provider)
        let result = try await session.expand(.init(trackIndex: 0, timeline: .presentation, targetSeconds: 100.5,
            snapshotAnchorSeconds: 100.5, forceReload: false, continuationDirection: nil))
        XCTAssertNotEqual(result.proof.status, .insufficient)
        XCTAssertLessThanOrEqual(result.loadedRanges.reduce(Int64(0)) { $0 + $1.upperBound - $1.lowerBound }, 64 * mib)
        XCTAssertTrue(result.snapshot.samples.contains { abs($0.pts - 100.5) < 0.001 })
    }

    func testProbePlannerTargetedPlanIsBoundedAndCoversTheAnchor() throws {
        let planner = probePlanner()
        let request = probeRequest(targetSeconds: 300)
        let ranges = planner.plannedRanges(for: request, contiguousLoadedRange: nil,
                                           observedWindowBytesPerSecond: nil, adaptiveScale: 1)
        XCTAssertFalse(ranges.isEmpty)
        let anchor = Int64((Double(planner.fileLength - 1) * 0.5).rounded())
        for range in ranges {
            XCTAssertGreaterThan(range.upperBound, range.lowerBound)
            XCTAssertGreaterThanOrEqual(range.lowerBound, 0)
            XCTAssertLessThanOrEqual(range.upperBound, planner.fileLength)
        }
        XCTAssertTrue(ranges.contains { $0.lowerBound <= anchor && $0.upperBound > anchor },
                      "the selected anchor neighborhood must be requested")
        XCTAssertLessThanOrEqual(SeekProbePlanner.totalBytes(ranges),
                                 min(planner.fileLength, planner.probeBudget.maxProbeWindowBytes))
    }

    func testProbePlannerContinuationRangesFollowDirectionAndSkipTheLoadedWindow() throws {
        let planner = probePlanner()
        let loaded: Range<Int64> = 40_000_000..<44_000_000
        let anchor = loaded.upperBound - 1

        let forward = planner.plannedRanges(
            for: probeRequest(targetSeconds: 300, continuationDirection: .forward, anchorOffset: anchor),
            contiguousLoadedRange: loaded, observedWindowBytesPerSecond: nil, adaptiveScale: 1
        )
        XCTAssertFalse(forward.isEmpty)
        for range in forward {
            XCTAssertGreaterThan(range.upperBound, range.lowerBound)
            XCTAssertLessThanOrEqual(range.upperBound, planner.fileLength)
            XCTAssertFalse(range.lowerBound >= loaded.lowerBound && range.upperBound <= loaded.upperBound,
                           "a range fully inside the loaded window is not new work")
        }
        for (previous, next) in zip(forward, forward.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next.lowerBound, previous.lowerBound, "forward progress must not move backward")
        }

        let backward = planner.plannedRanges(
            for: probeRequest(targetSeconds: 300, continuationDirection: .backward, anchorOffset: anchor),
            contiguousLoadedRange: loaded, observedWindowBytesPerSecond: nil, adaptiveScale: 1
        )
        XCTAssertFalse(backward.isEmpty)
        for (previous, next) in zip(backward, backward.dropFirst()) {
            XCTAssertLessThanOrEqual(next.upperBound, previous.upperBound, "backward progress must not move forward")
        }
    }

    func testPerTrackCueAnchorsAndCueBracketedInitialRange() throws {
        // Dense subtitle cues on track 1 must not pollute video cues on track 0.
        let videoCues: [MKVCueSeekPoint] = [
            .init(timeSeconds: 0, clusterOffset: 100_000, trackIndex: 0),
            .init(timeSeconds: 10, clusterOffset: 15_000_000, trackIndex: 0),
            .init(timeSeconds: 20, clusterOffset: 30_000_000, trackIndex: 0),
            .init(timeSeconds: 30, clusterOffset: 45_000_000, trackIndex: 0),
            .init(timeSeconds: 40, clusterOffset: 60_000_000, trackIndex: 0),
        ]
        let subtitleCues: [MKVCueSeekPoint] = stride(from: 1.0, through: 39.0, by: 2.0).map { t in
            .init(timeSeconds: t, clusterOffset: Int64(t * 1_500_000), trackIndex: 1)
        }
        let videoModel = model([], depth: 0)
        var subModel = model([], depth: 0)
        subModel.index = 1
        subModel.type = .subtitle
        subModel.codec = "S_TEXT/UTF8"
        let structural = MKVStructuralState(
            tracks: [
                MKVStructuralTrackDescriptor(trackModel: videoModel),
                MKVStructuralTrackDescriptor(trackModel: subModel),
            ],
            cueSeekPoints: videoCues + subtitleCues,
            planningHints: .init(durationSeconds: 300),
            revision: 1
        )
        let seekMap = SeekMapBuilder().buildMinimal(from: structural, fileLength: 500_000_000, revision: 1)
        XCTAssertEqual(seekMap.anchorsByTrack[0]?.map(\.clusterOffset), videoCues.map(\.clusterOffset))
        XCTAssertEqual(seekMap.anchorsByTrack[1]?.count, subtitleCues.count)

        // Target at 25s falls in [20s, 30s]; [K_i, K_{i+2}] is [20s@30MB, 40s@60MB] = 30MB (> 16MB base).
        let planner = SeekProbePlanner(seekMap: seekMap, trackIndex: 0, fileLength: 500_000_000, probeBudget: .default)
        let ranges = planner.plannedRanges(
            for: probeRequest(targetSeconds: 25),
            contiguousLoadedRange: nil,
            observedWindowBytesPerSecond: nil,
            adaptiveScale: 1
        )
        let first = try XCTUnwrap(ranges.first)
        XCTAssertTrue(first.lowerBound <= 30_000_000 && first.upperBound > 45_000_000, "the target's video cue bracket is read")
        XCTAssertGreaterThan(first.lowerBound, 15_000_000, "subtitle cues do not widen the video bracket")
    }

    func testForwardContinuationReachesClosingCueOnLongGOP() throws {
        let mib: Int64 = 1024 * 1024
        let cues: [SeekMap.Anchor] = [
            .init(timeSeconds: 100, clusterOffset: 100 * mib, isKeyframeAligned: true),
            .init(timeSeconds: 110, clusterOffset: 135 * mib, isKeyframeAligned: true),
            .init(timeSeconds: 120, clusterOffset: 170 * mib, isKeyframeAligned: true),
            .init(timeSeconds: 130, clusterOffset: 205 * mib, isKeyframeAligned: true),
        ]
        let planner = probePlanner(fileLength: 512 * mib, duration: 300, anchors: [0: cues])
        let loaded: Range<Int64> = (100 * mib)..<(134 * mib)
        let ranges = planner.plannedRanges(
            for: probeRequest(targetSeconds: 109, timeline: .decode, continuationDirection: .forward, anchorOffset: 134 * mib - 1),
            contiguousLoadedRange: loaded,
            observedWindowBytesPerSecond: nil,
            adaptiveScale: 1
        )
        let first = try XCTUnwrap(ranges.first)
        XCTAssertGreaterThanOrEqual(first.upperBound, 170 * mib + 1)
        XCTAssertLessThanOrEqual(SeekProbePlanner.totalBytes(ranges), planner.probeBudget.maxProbeWindowBytes)

        // With nil contiguousLoadedRange near a GOP boundary (< 8 MiB before 135 MiB), stage 1 spans to 205 MiB to close the GOP.
        let boundaryRanges = planner.plannedRanges(
            for: probeRequest(targetSeconds: 109, timeline: .decode, continuationDirection: .forward, anchorOffset: 134 * mib - 1),
            contiguousLoadedRange: nil,
            observedWindowBytesPerSecond: nil,
            adaptiveScale: 1
        )
        let boundaryFirst = try XCTUnwrap(boundaryRanges.first)
        XCTAssertGreaterThanOrEqual(boundaryFirst.upperBound, 205 * mib + 1)
        XCTAssertLessThanOrEqual(SeekProbePlanner.totalBytes(boundaryRanges), planner.probeBudget.maxProbeWindowBytes)
    }

    func testTraversableBoundsWithholdReorderDepthAtUnprovenEdges() {
        let cases: [(MKVSampleCoverageTimeline, Int, Bool, Bool, ClosedRange<Int>?)] = [
            (.decode, 2, false, false, 0...9), (.presentation, 0, false, false, 0...9),
            (.presentation, 2, true, true, 0...9), (.presentation, 2, false, true, 2...9),
            (.presentation, 2, true, false, 0...7), (.presentation, 2, false, false, 2...7),
            (.presentation, 5, false, false, nil), (.presentation, 4, false, false, 4...5),
        ]
        for (timeline, depth, head, tail, expected) in cases {
            XCTAssertEqual(SeekOperationEvaluator.traversableBounds(count: 10, timeline: timeline,
                reorderDepth: depth, reachesHead: head, reachesTail: tail), expected, "\(timeline) depth=\(depth) head=\(head) tail=\(tail)")
        }
    }

    func testPreparedEvidenceMatchesEvaluatorForEveryInterval() throws {
        let raw = samples((0..<24).map { Double($0) * 0.04 })
        let canonical = try MKVCanonicalTimelineStore.resolve(samples: raw, model: model(raw, depth: 0), atEnd: true, atHead: true)
        for defect in 0..<5 {
            var records = canonical
            switch defect {
            case 1: records[8].nextDecodeOffset = records[10].offset
            case 2: records[12].hasCanonicalTiming = false
            case 3: records[15].duration = .nan
            case 4: records[18].dts = records[17].dts
            default: break
            }
            let evidence = MKVCursorNavigationEvidence(samples: records)
            for lower in records.indices {
                for upper in lower..<records.count {
                    let expected = referenceProvenTraversal(records[lower...upper])
                    XCTAssertEqual(evidence.provesTraversal(from: lower, to: upper), expected)
                    XCTAssertEqual(evidence.provesTraversal(from: upper, to: lower), expected)
                }
            }
            XCTAssertFalse(evidence.provesTraversal(from: -1, to: 0))
            XCTAssertFalse(evidence.provesTraversal(from: 0, to: Int.max))
        }
    }

    func testOpenGOPKeyframeReportsPartialSyncInSlicedCursor() throws {
        var raw = samples([0, 0.04, 0.08, 0.16, 0.20, 0.12, 0.24, 0.28, 0.32, 0.36])
        for index in [3, 6, 9] { raw[index].keyframe = true }
        for codec in ["V_MPEG4/ISO/AVC", "V_MPEGH/ISO/HEVC"] {
            var trackModel = model(raw)
            trackModel.codec = codec
            let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
            let local = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: false, atHead: true)
            XCTAssertEqual(local, Array(records.prefix(local.count)))
            XCTAssertTrue(local[3].hasLeadingPictures)
            let track = MKVTrackReader(trackModel: trackModel, revision: 1)

            for (index, full, partial) in [(0, true, false), (3, false, true), (5, false, false), (6, true, false)] {
                let current = cursor(track, samples: [records[index]])
                XCTAssertNotNil(current.preparedView)
                XCTAssertEqual(current.syncInfo.sampleIsFullSync.boolValue, full)
                XCTAssertEqual(current.syncInfo.sampleIsPartialSync.boolValue, partial)
            }
        }
    }

    func testPreparedProjectionTimingAndCopiedCursorIndependence() throws {
        var raw = samples([-0.12, -0.08, -0.04, 0, 0.04])
        raw[2].duration = 0.031
        let trackModel = model(raw, depth: 0)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let current = cursor(MKVTrackReader(trackModel: trackModel, revision: 1), samples: records)
        let view = try XCTUnwrap(current.preparedView)
        let copy = try XCTUnwrap(current.copy() as? MKVSampleCursor)
        for (index, sample) in records.enumerated() {
            let projection = view.projection.records[index]
            XCTAssertEqual(projection.pts, CMTime(seconds: sample.pts, preferredTimescale: 1_000_000_000))
            XCTAssertEqual(projection.dts, CMTime(seconds: sample.dts!, preferredTimescale: 1_000_000_000))
            let expectedDuration = index + 1 < records.count
                ? view.projection.records[index + 1].dts - projection.dts
                : CMTime(seconds: sample.duration!, preferredTimescale: 1_000_000_000)
            XCTAssertEqual(projection.duration, expectedDuration)
            XCTAssertEqual(projection.sync.sampleIsFullSync.boolValue, sample.keyframe)
            XCTAssertEqual(projection.dependency.sampleDependsOnOthers.boolValue, !sample.keyframe)
        }
        current.stepInDecodeOrder(by: Int64.max) { XCTAssertEqual($0, 4); XCTAssertNil($1) }
        XCTAssertEqual(current.currentIndex, 4)
        XCTAssertEqual(copy.currentIndex, 0)
        copy.stepInDecodeOrder(by: Int64.min) { XCTAssertEqual($0, 0); XCTAssertNil($1) }
        XCTAssertEqual(copy.currentIndex, 0)
    }

    func testPreparedCacheEvictsOwnershipWithoutInvalidatingLiveView() throws {
        let raw = samples((0..<16).map { Double($0) * 0.04 })
        var trackModel = model(raw, depth: 0)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let analysis = MKVCursorSampleAnalysis(samples: records)
        let snapshot = MKVCursorSnapshotBuilder.makeSnapshot(analysis: analysis, revision: 1, reachesTrackHead: true, reachesTrackTail: true)
        let cache = PreparedCursorViewCache(maximumBytes: 100_000, maximumEntries: 1)
        let track = MKVTrackReader(trackModel: trackModel, revision: 1)
        let first = try XCTUnwrap(cache.prepare(snapshot: snapshot, track: track))
        let reused = try XCTUnwrap(cache.prepare(snapshot: snapshot, track: track))
        XCTAssertTrue(first.projection === reused.projection)
        trackModel.timescale = 90_000
        let changed = try XCTUnwrap(cache.prepare(snapshot: snapshot, track: MKVTrackReader(trackModel: trackModel, revision: 1)))
        XCTAssertFalse(first.projection === changed.projection)
        XCTAssertEqual(first.projection.records[1].pts.timescale, 1_000_000_000)
        XCTAssertEqual(changed.projection.records[1].pts.timescale, 90_000)
        XCTAssertGreaterThanOrEqual(cache.statistics().cacheBytes, changed.projection.cost)
        XCTAssertLessThanOrEqual(cache.statistics().cacheBytes, 100_000)
        XCTAssertEqual(cache.statistics().pinnedBytes, first.projection.cost)
        let oversized = PreparedCursorViewCache(maximumBytes: 1)
        let live = try XCTUnwrap(oversized.prepare(snapshot: snapshot, track: track))
        XCTAssertEqual(oversized.statistics().cacheBytes, 0)
        XCTAssertEqual(oversized.statistics().pinnedBytes, live.projection.cost)
    }

    func testTimeStepsSelectContainingSampleAndPinBeyondTail() async throws {
        let raw = samples([0, 0.04, 0.08, 0.12])
        let trackModel = model(raw, depth: 0)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let track = MKVTrackReader(trackModel: trackModel, revision: 1)
        let provider = FixtureChunkProvider(samples: records, provenTail: true)
        let map = SeekMap(fileLength: 1000, durationSeconds: 0.16, anchorsByTrack: [:], statsByTrack: [:], revision: 1)
        for timeline: MKVSampleCoverageTimeline in [.presentation, .decode] {
            for refill in [false, true] {
                let session = MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0,
                    fileLength: map.fileLength, chunkProvider: provider), trackIndex: 0)
                let initial = MKVCursorSnapshotBuilder.makeSnapshot(samples: refill ? Array(records.prefix(2)) : records,
                    revision: 1, reachesTrackHead: true, reachesTrackTail: !refill)
                let current = MKVSampleCursor(trackReader: track, startIndex: 0, cursorSession: session, initialCache: initial)
                for (delta, expected, pinned) in [(0.09, 0.08, false), (0.07, 0.12, false),
                                                   (0.04, 0.12, false), (0.041, 0.12, true),
                                                   (-0.06, 0.04, false)] {
                    let result: (CMTime, Bool, Error?) = await withCheckedContinuation { continuation in
                        let time = CMTime(seconds: delta, preferredTimescale: 1_000_000_000)
                        let completion: (CMTime, Bool, Error?) -> Void = { continuation.resume(returning: ($0, $1, $2)) }
                        if timeline == .decode {
                            current.stepByDecodeTime(time, completionHandler: completion)
                        } else {
                            current.stepByPresentationTime(time, completionHandler: completion)
                        }
                    }
                    XCTAssertNil(result.2)
                    XCTAssertEqual(result.0.seconds, expected, accuracy: 1e-9)
                    XCTAssertEqual(result.1, pinned)
                }
            }
        }
    }

    func testEstimatedDataRateUsesTrackPayloadBytesAndPresentationSpan() {
        var raw = samples([2.08, 2, 2.04])
        raw[0].size = 100
        raw[1].size = 200
        raw[2].size = 300
        let track = MKVTrackReader(trackModel: model(raw), revision: 1)
        track.loadEstimatedDataRate { rate, error in
            XCTAssertNil(error)
            XCTAssertEqual(rate, 5_000, accuracy: 0.01)
        }
    }

    func testPositiveInfinitySelectsLastPresentationSampleAtProvenTail() async throws {
        let raw = samples([0.08, 0, 0.04])
        let trackModel = model(raw)
        let records = try MKVCanonicalTimelineStore.resolve(samples: raw, model: trackModel, atEnd: true, atHead: true)
        let track = MKVTrackReader(trackModel: trackModel, revision: 1)
        let request = SeekRequest(trackIndex: 0, timeline: .presentation, targetSeconds: .infinity,
            snapshotAnchorSeconds: .infinity, forceReload: false, continuationDirection: nil)
        let tail = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1, reachesTrackTail: true)
        let evaluator = SeekOperationEvaluator()
        if case .satisfied = evaluator.evaluate(request: request, snapshot: tail, reorderDepth: 2, loadedRange: 0..<1000) {
            XCTAssertFalse(tail.reachesTrackHead)
        } else { XCTFail("Expected the proven tail to satisfy the request") }
        let unproven = MKVCursorSnapshotBuilder.makeSnapshot(samples: records, revision: 1, reachesTrackHead: true)
        if case .needsReconstruction(.successorContext) = evaluator.evaluate(request: request, snapshot: unproven,
            reorderDepth: 2, loadedRange: 0..<1000) {} else { XCTFail("Expected successor evidence to be required") }

        let provider = FixtureChunkProvider(samples: records, provenTail: true)
        let map = SeekMap(fileLength: 1000, durationSeconds: 0.12, anchorsByTrack: [:], statsByTrack: [:], revision: 1)
        let session = MKVCursorSession(seekSession: SeekSession(seekMap: map, trackIndex: 0,
            fileLength: map.fileLength, chunkProvider: provider), trackIndex: 0)
        let result = try await MKVTrackCursorFactory.preparePresentationBootstrap(trackReader: track, requestedPTS: .infinity,
            key: nil, previous: nil, makeSession: { session }, bootstrap: {
                try await $0.bootstrap(timeline: .presentation, targetSeconds: .infinity,
                    snapshotAnchorSeconds: .infinity, forceWindowReload: false, continuationDirection: nil)
            })
        XCTAssertEqual(result.prepared.snapshot.samples[result.prepared.startIndex].pts, 0.08)
        XCTAssertNotEqual(result.prepared.startIndex, result.prepared.snapshot.samples.count - 1)
    }

    func testPreparedLargeMovesAndTimeSelectionCompleteInline() throws {
        var records = samples((0..<40).map { Double($0) * 0.04 })
        for index in records.indices {
            records[index].dts = Double(index) * 0.02
            records[index].hasCanonicalTiming = true
            records[index].nextDecodeOffset = index + 1 < records.count ? records[index + 1].offset : nil
        }
        records[11].pts = records[10].pts
        let current = cursor(MKVTrackReader(trackModel: model(records, depth: 0), revision: 1), samples: records)
        var completed = false
        current.stepInDecodeOrder(by: 20) { XCTAssertEqual($0, 20); XCTAssertNil($1); completed = true }
        XCTAssertTrue(completed)
        current.stepByPresentationTime(CMTime(seconds: -0.4, preferredTimescale: 1_000_000_000)) { _, pinned, error in
            XCTAssertNil(error); XCTAssertFalse(pinned)
        }
        XCTAssertEqual(current.currentIndex, 11) // backward floor takes the last equal timestamp
        current.stepInDecodeOrder(by: -11) { XCTAssertEqual($0, -11); XCTAssertNil($1) }
        current.stepByPresentationTime(CMTime(seconds: 0.4, preferredTimescale: 1_000_000_000)) { _, pinned, error in
            XCTAssertNil(error); XCTAssertFalse(pinned)
        }
        XCTAssertEqual(current.currentIndex, 10) // forward ceiling takes the first equal timestamp
        for invalid in [CMTime.invalid, .indefinite, .positiveInfinity] {
            current.stepByPresentationTime(invalid) { _, _, error in XCTAssertNotNil(error) }
            XCTAssertEqual(current.currentIndex, 10)
        }
        current.stepByDecodeTime(CMTime(seconds: 100, preferredTimescale: 1_000_000_000)) { _, pinned, error in
            XCTAssertTrue(pinned); XCTAssertNil(error)
        }
        XCTAssertEqual(current.currentIndex, 39)
    }

    func testObservationGenerationsRejectCoalescedAndTerminalStaleEvents() {
        let token = SequentialObservationToken(id: "cursor", track: 0)
        let old = token.event(offset: 100)
        let end = token.event(kind: .end)
        let reversed = token.event(offset: 50, direction: .backward)
        XCTAssertFalse(token.consume(old))
        XCTAssertFalse(token.consume(end))
        XCTAssertFalse(token.permits(generation: old.generation))
        XCTAssertTrue(token.consume(reversed))
        XCTAssertFalse(token.consume(reversed))
        let terminal = token.event(kind: .terminalEnd)
        XCTAssertFalse(token.permits(generation: reversed.generation))
        XCTAssertTrue(token.consume(terminal))
    }
}

// Independent oracles for the seek evaluator, deliberately plain scans rather than production helpers,
// so a shared predicate defect cannot also hide in expected values.

/// Traversable records need finite canonical timing (DTS <= PTS, positive duration) linked by offset,
/// strictly increasing DTS, and stated next decode timestamp.
func referenceProvenTraversal(_ samples: ArraySlice<MKVSampleModel>) -> Bool {
    var previous: MKVSampleModel?
    for sample in samples {
        guard sample.hasCanonicalTiming, sample.pts.isFinite, let dts = sample.dts, dts.isFinite,
              dts <= sample.pts + 0.000_001, let duration = sample.duration, duration.isFinite, duration > 0 else { return false }
        if let previous {
            guard previous.nextDecodeOffset == sample.offset, previous.offset < sample.offset, previous.dts! < dts else { return false }
            if let stated = previous.nextDecodeTimestamp, stated != dts { return false }
        }
        previous = sample
    }
    return true
}

/// In presentation order, up to `reorderDepth` records at an unproven edge may be displaced by unseen records.
func referenceTraversableBounds(count: Int, timeline: MKVSampleCoverageTimeline,
                                        reorderDepth: Int, reachesHead: Bool, reachesTail: Bool) -> ClosedRange<Int>? {
    if timeline == .decode || reorderDepth == 0 { return 0...(count - 1) }
    var lower = 0, upper = count - 1
    if !reachesHead { lower += reorderDepth }
    if !reachesTail { upper -= reorderDepth }
    return lower > upper ? nil : lower...upper
}

func referenceSeekOutcome(request: SeekRequest, snapshot: MKVCursorCacheSnapshot,
                         reorderDepth: Int, loadedRange: Range<Int64>) -> SeekOperationOutcome {
        let samples = snapshot.samples
        guard (0...64).contains(reorderDepth) else { return .unsupported("Reorder depth exceeds supported operation profile") }
        guard !samples.isEmpty else { return .needsReconstruction(.anchorAbsent) }
        guard samples.allSatisfy({ $0.hasCanonicalTiming && $0.pts.isFinite &&
            $0.dts?.isFinite == true && ($0.dts ?? .infinity) <= $0.pts + 0.000_001 &&
            $0.duration.map({ $0.isFinite && $0 > 0 }) == true }) else {
            return .unsupported("Operation view contains unresolved timing")
        }
        guard referenceProvenTraversal(samples[...]) else {
            return .needsReconstruction(.brokenSuccessorChain)
        }
        let ordered = request.timeline == .presentation ? samples.sorted {
            $0.pts == $1.pts ? $0.offset < $1.offset : $0.pts < $1.pts
        } : samples
        func time(_ sample: MKVSampleModel) -> Double { request.timeline == .presentation ? sample.pts : sample.dts! }
        let bounds = referenceTraversableBounds(count: samples.count, timeline: request.timeline,
            reorderDepth: reorderDepth, reachesHead: snapshot.reachesTrackHead, reachesTail: snapshot.reachesTrackTail)
        func satisfied(_ status: CoverageProof.Status, _ reason: String) -> SeekOperationOutcome {
            .satisfied(.init(request: request, snapshot: snapshot, coverage: .init(status: status,
                lowerBoundSeconds: time(ordered.first!),
                upperBoundSeconds: time(ordered.last!), acceptedGapSeconds: 0, observedGapSeconds: nil,
                loadedByteRange: loadedRange, sampledCount: samples.count, reason: reason)))
        }
        if let direction = request.continuationDirection {
            guard let anchor = request.anchorOffset,
                  let position = ordered.firstIndex(where: { $0.offset == anchor }) else {
                return .needsReconstruction(.anchorAbsent)
            }
            let boundary = direction == .forward ? snapshot.reachesTrackTail : snapshot.reachesTrackHead
            let eligible = bounds.map { $0.contains(position) && (direction == .forward ? position < $0.upperBound : position > $0.lowerBound) } ?? false
            if eligible { return satisfied(.exact, "exact anchor and eligible partial traversal") }
            if boundary, bounds?.contains(position) == true { return satisfied(.boundaryPinned, "proven requested track boundary") }
            return .needsReconstruction(request.timeline == .presentation ? .presentationProgress :
                (direction == .forward ? .successorContext : .predecessorContext))
        }
        guard let target = request.targetSeconds, target.isFinite else {
            return snapshot.reachesTrackHead && snapshot.reachesTrackTail
                ? satisfied(.exact, "complete track view") : .needsReconstruction(.boundaryEvidence)
        }
        // A gap threshold or proximity to a file end is never sample evidence.
        if target < time(ordered[0]) {
            return snapshot.reachesTrackHead && bounds?.contains(0) == true ? satisfied(.boundaryPinned, "proven track head") : .needsReconstruction(.predecessorContext)
        }
        if target > time(ordered.last!) {
            return snapshot.reachesTrackTail && bounds?.contains(ordered.count - 1) == true ? satisfied(.boundaryPinned, "proven track tail") : .needsReconstruction(.successorContext)
        }
        let position = request.targetSelection == .floor
            ? ordered.lastIndex(where: { time($0) <= target })!
            : ordered.firstIndex(where: { time($0) >= target })!
        guard let bounds, bounds.contains(position) else { return .needsReconstruction(.targetNeighborhood) }
        // The bracket proves floor/ceiling selection cannot change; exact timestamps need no gap rule.
        if time(ordered[position]) != target {
            if request.targetSelection == .floor && position == ordered.count - 1 && !snapshot.reachesTrackTail {
                return .needsReconstruction(.successorContext)
            }
            if request.targetSelection == .ceiling && position == 0 && !snapshot.reachesTrackHead {
                return .needsReconstruction(.predecessorContext)
            }
        }
        return satisfied(.exact, "canonical target selection in proven chain")
    }
