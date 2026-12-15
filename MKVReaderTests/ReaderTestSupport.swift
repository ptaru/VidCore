import XCTest
@testable import MKV

actor CachedTimingUnitProvider: SeekChunkProvider {
    let model: MKVTrackModel
    let store = MKVCanonicalTimelineStore()
    private(set) var ranges: [Range<Int64>] = []

    init(model: MKVTrackModel, initial: MKVIndexSnapshot) throws {
        self.model = model
        _ = try store.ingest(initial, trackIndex: model.index)
    }

    func requestChunk(range: Range<Int64>, trackIndex: Int, targetPTS: Double?, targetSeconds: Double?,
                      timeline: MKVSampleCoverageTimeline, continuationDirection: SeekContinuationDirection?) async throws -> MKVSampleChunk {
        ranges.append(range)
        if let cached = try store.cachedChunk(for: range, trackIndex: trackIndex) { return cached }
        let raw = model.samples
        let starts = raw.indices.filter { raw[$0].keyframe }
        var selected: [MKVSampleModel] = []
        for unit in starts.indices {
            let start = starts[unit], end = unit + 1 < starts.count ? starts[unit + 1] : raw.count
            let upper = end < raw.count ? raw[end].offset : raw.last!.offset + Int64(raw.last!.size)
            if raw[start].offset < range.upperBound && upper > range.lowerBound {
                selected.append(contentsOf: raw[start..<end])
            }
        }
        guard let first = selected.first, let last = selected.last else { throw SeekError.cancelled }
        var local = model; local.samples = selected
        let coverage = first.offset..<(last.offset + Int64(last.size))
        let input = MKVIndexSnapshot(fileName: "cached-timing-units", containerMetadata: MKVContainerMetadata(),
            tracks: [local], cueSeekPoints: [],
            parsedCoverage: .init(range: coverage, reachesTrackHead: first.offset == raw.first!.offset,
                                  reachesTrackTail: last.offset == raw.last!.offset))
        return try store.ingest(input, trackIndex: trackIndex)
    }
}

final class LongGOPChunkProvider: SeekChunkProvider, @unchecked Sendable {
    let model: MKVTrackModel
    init(model: MKVTrackModel) { self.model = model }
    func requestChunk(range: Range<Int64>, trackIndex: Int, targetPTS: Double?, targetSeconds: Double?, timeline: MKVSampleCoverageTimeline, continuationDirection: SeekContinuationDirection?) async throws -> MKVSampleChunk {
        let raw = model.samples.filter { range.contains($0.offset) }
        var local = model; local.samples = raw
        let input = MKVIndexSnapshot(fileName: "generated-long-gop", containerMetadata: MKVContainerMetadata(),
            tracks: [local], cueSeekPoints: [],
            parsedCoverage: .init(range: range, reachesTrackHead: false, reachesTrackTail: false))
        return try MKVCanonicalTimelineStore().install(MKVCanonicalTimelineStore.prepare(input, trackIndex: trackIndex))
    }
}

final class ScopedChunkProvider: SeekChunkProvider, @unchecked Sendable {
    let samples: [MKVSampleModel]
    let emptyFirst: Bool
    let firstSampleCount: Int?
    private let lock = NSLock()
    private var observed: [Range<Int64>] = []
    init(samples: [MKVSampleModel], emptyFirst: Bool, firstSampleCount: Int? = nil) {
        self.samples = samples; self.emptyFirst = emptyFirst; self.firstSampleCount = firstSampleCount
    }
    func ranges() -> [Range<Int64>] { lock.lock(); defer { lock.unlock() }; return observed }
    private func record(_ range: Range<Int64>) -> Int { lock.lock(); defer { lock.unlock() }; observed.append(range); return observed.count }
    func requestChunk(range: Range<Int64>, trackIndex: Int, targetPTS: Double?, targetSeconds: Double?, timeline: MKVSampleCoverageTimeline, continuationDirection: SeekContinuationDirection?) async throws -> MKVSampleChunk {
        let count = record(range)
        return .init(source: .parsed,
            tracks: [.init(trackIndex: trackIndex, samples: emptyFirst && count == 1 ? [] : (count == 1 ? Array(samples.prefix(firstSampleCount ?? samples.count)) : samples),
                           reachesTrackHead: false, reachesTrackTail: false)])
    }
}

actor CoordinatorBootstrapProvider: SeekChunkProvider {
    let coordinator: MKVFormatReader.IndexingCoordinator
    init(coordinator: MKVFormatReader.IndexingCoordinator) { self.coordinator = coordinator }
    func requestChunk(range: Range<Int64>, trackIndex: Int, targetPTS: Double?, targetSeconds: Double?, timeline: MKVSampleCoverageTimeline, continuationDirection: SeekContinuationDirection?) async throws -> MKVSampleChunk {
        try await coordinator.requestCanonicalChunk(range, trackIndex: trackIndex)
    }
}

actor EvidenceChunkProvider: SeekChunkProvider {
    let samples: [MKVSampleModel]
    let rejectReorder: Bool
    private var count = 0
    init(samples: [MKVSampleModel], rejectReorder: Bool) {
        self.samples = samples; self.rejectReorder = rejectReorder
    }
    func requestChunk(range: Range<Int64>, trackIndex: Int, targetPTS: Double?, targetSeconds: Double?, timeline: MKVSampleCoverageTimeline, continuationDirection: SeekContinuationDirection?) async throws -> MKVSampleChunk {
        count += 1
        return .init(source: .parsed,
            tracks: [.init(trackIndex: trackIndex, samples: samples,
                reachesTrackTail: count > 1 && !rejectReorder,
                reorderDepth: count > 1 && rejectReorder ? 65 : 0)])
    }
}

final class FixtureChunkProvider: SeekChunkProvider, @unchecked Sendable {
    let samples: [MKVSampleModel]
    let provenTail: Bool
    init(samples: [MKVSampleModel], provenTail: Bool) { self.samples = samples; self.provenTail = provenTail }
    func requestChunk(range: Range<Int64>, trackIndex: Int, targetPTS: Double?, targetSeconds: Double?, timeline: MKVSampleCoverageTimeline, continuationDirection: SeekContinuationDirection?) async throws -> MKVSampleChunk {
        MKVSampleChunk(source: .parsed,
                       tracks: [.init(trackIndex: trackIndex, samples: samples, reachesTrackHead: true, reachesTrackTail: provenTail)])
    }
}

actor ProbeCalls {
    var header = 0
    var range = 0
    var waiter: CheckedContinuation<Void, Never>?
    func started(header isHeader: Bool) {
        if isHeader { header += 1 } else { range += 1; waiter?.resume(); waiter = nil }
    }
    func counts() -> (header: Int, range: Int) { (header, range) }
    func waitForRange() async { if range > 0 { return }; await withCheckedContinuation { waiter = $0 } }
}

final class ProbeProvider: MKVUnifiedIndexing {
    let calls: ProbeCalls
    let fixture: MKVIndexSnapshot
    init(calls: ProbeCalls, fixture: MKVIndexSnapshot) { self.calls = calls; self.fixture = fixture }
    func load(byteSource: MKVByteSource, context: IndexingContext) async throws -> MKVIndexSnapshot {
        let isHeader: Bool
        if case .header = context.intent { isHeader = true } else { isHeader = false }
        await calls.started(header: isHeader)
        try await Task.sleep(nanoseconds: 50_000_000)
        try context.checkCancellation()
        var result = fixture
        if let (range, trackIndex) = context.intent.rangeScope {
            result.parsedCoverage = .init(range: range, reachesTrackHead: range.lowerBound == 0, reachesTrackTail: range.upperBound == byteSource.fileLength)
            result.tracks = fixture.tracks.map { model in
                var track = model
                track.index = trackIndex ?? model.index
                track.samples = model.samples.map { record in
                    var sample = record; sample.offset += range.lowerBound; sample.pts += Double(range.lowerBound) / 1_000_000
                    return sample
                }
                return track
            }
        }
        return result
    }
    func exportReusableState(for byteSource: MKVByteSource) -> MKVReusableIndexState? { nil }
    func importReusableState(_ state: MKVReusableIndexState) { }
}

final class ControlledMetadataSource: MKVByteSource, @unchecked Sendable {
    enum Fault { case shortRead, readError }
    struct Request {
        let offset: Int64
        let length: Int
        let completion: @Sendable (Data?, Error?) -> Void
    }
    let fileName = "controlled-metadata.mkv"
    let diagnosticsMode: MKVDiagnosticsMode
    let data: Data
    var fileLength: Int64 { Int64(data.count) }
    private let heldOffsets: Set<Int64>
    private let lock = NSLock()
    private var faults: [Int64: Fault]
    private var pending: [Request] = []
    private var observed: [(offset: Int64, length: Int)] = []
    private var readWaiters: [Int64: [CheckedContinuation<Void, Never>]] = [:]
    private var firstContext: IndexingContext?
    init(data: Data, heldOffsets: Set<Int64> = [], faults: [Int64: Fault] = [:], mode: MKVDiagnosticsMode = .detailed) {
        self.data = data; self.heldOffsets = heldOffsets; self.faults = faults; diagnosticsMode = mode
    }
    func firstWorkerContext() -> IndexingContext? {
        lock.lock(); defer { lock.unlock() }; return firstContext
    }
    func waitForRead(at offset: Int64) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if observed.contains(where: { $0.offset == offset }) { lock.unlock(); continuation.resume(); return }
            readWaiters[offset, default: []].append(continuation)
            lock.unlock()
        }
    }
    func requests() -> [(offset: Int64, length: Int)] {
        lock.lock(); defer { lock.unlock() }; return observed
    }
    func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
        let request = Request(offset: offset, length: length, completion: completionHandler)
        lock.lock()
        if observed.isEmpty { firstContext = EBMLBlockingWorkerPool.context }
        observed.append((offset, length))
        let waiters = readWaiters.removeValue(forKey: offset) ?? []
        if heldOffsets.contains(offset) {
            pending.append(request); lock.unlock()
            for waiter in waiters { waiter.resume() }
            return
        }
        let fault = faults.removeValue(forKey: offset)
        lock.unlock()
        for waiter in waiters { waiter.resume() }
        deliver(request, fault: fault)
    }
    func completeFirst(at offset: Int64) -> Bool {
        lock.lock()
        guard let index = pending.firstIndex(where: { $0.offset == offset }) else { lock.unlock(); return false }
        let request = pending.remove(at: index)
        let fault = faults.removeValue(forKey: offset)
        lock.unlock()
        deliver(request, fault: fault)
        return true
    }
    private func deliver(_ request: Request, fault: Fault?) {
        if case .readError = fault { request.completion(nil, MKVProviderError.invalidData("Controlled read failure")); return }
        let lower = Int(request.offset), upper = min(data.count, lower + request.length)
        let count = upper - lower - (fault == .shortRead ? 1 : 0)
        request.completion(data.subdata(in: lower..<(lower + max(0, count))), nil)
    }
}

final class SparseByteSource: MKVByteSource, @unchecked Sendable {
    let fileName = "test.mkv"
    let fileLength: Int64
    let segments: [(Int64, Data)]
    private let lock = NSLock()
    private var totalBytes = 0
    var bytesRead: Int { lock.lock(); defer { lock.unlock() }; return totalBytes }
    init(length: Int64, segments: [(Int64, Data)]) { fileLength = length; self.segments = segments }
    func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
        let count = Int(min(Int64(length), max(0, fileLength - offset)))
        var data = Data(count: count)
        for (start, bytes) in segments {
            let lower = max(start, offset), upper = min(start + Int64(bytes.count), offset + Int64(count))
            if upper > lower { data.replaceSubrange(Int(lower - offset)..<Int(upper - offset), with: bytes[Int(lower - start)..<Int(upper - start)]) }
        }
        lock.lock(); totalBytes += count; lock.unlock()
        completionHandler(data, nil)
    }
}

/// Packet spans large enough that structural read-ahead cannot cover a later cluster; packet bytes are
/// synthetic, only container parsing is tested.
func sequentialClusterFixture(count: Int, unknownCluster: Int? = nil, interleaveVoid: Bool = false)
    async throws -> (data: Data, descriptors: [ClusterDescriptor], samples: [MKVSampleModel]) {
    func bytes(_ value: UInt64, _ count: Int) -> Data {
        Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
    func size(_ value: Int) -> Data { bytes(UInt64(value) | (UInt64(1) << 56), 8) }
    func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + size(payload.count) + payload }
    let ebml = element([0x1a, 0x45, 0xdf, 0xa3], element([0x42, 0x82], Data("matroska".utf8)))
    let info = element([0x15, 0x49, 0xa9, 0x66], element([0x2a, 0xd7, 0xb1], bytes(1_000_000, 4)))
    let entry = element([0xd7], Data([1])) + element([0x83], Data([2]))
        + element([0x86], Data("A_AC3".utf8)) + element([0x23, 0xe3, 0x83], bytes(32_000_000, 8))
    let tracks = element([0x16, 0x54, 0xae, 0x6b], element([0xae], entry))
    var payloads: [Data] = []
    var clusters: [Data] = []
    let gap = interleaveVoid ? element([0xec], Data(repeating: 0, count: 8192)) : Data()
    for index in 0..<count {
        var payload = element([0xe7], bytes(UInt64(index * 256), 2))
        for packet in 0..<8 {
            let block = Data([0x81]) + bytes(UInt64(packet * 32), 2) + Data([0x80]) + Data(repeating: 0, count: 64 * 1024)
            payload += element([0xa3], block)
        }
        payloads.append(payload)
        let length = index == unknownCluster ? Data([0x01]) + Data(repeating: 0xff, count: 7) : size(payload.count)
        clusters.append(Data([0x1f, 0x43, 0xb6, 0x75]) + length + payload)
    }
    func cues(_ first: Int) -> Data {
        var result = Data(), offset = first
        for index in 0..<count {
            let position = element([0xf7], Data([1])) + element([0xf1], bytes(UInt64(offset), 8))
            result += element([0xbb], element([0xb3], bytes(UInt64(index * 256), 2)) + element([0xb7], position))
            offset += clusters[index].count + (index + 1 < count ? gap.count : 0)
        }
        return element([0x1c, 0x53, 0xbb, 0x6b], result)
    }
    let first = info.count + tracks.count + cues(0).count
    var data = ebml + Data([0x18, 0x53, 0x80, 0x67, 0x01]) + Data(repeating: 0xff, count: 7)
        + info + tracks + cues(first)
    var descriptors: [ClusterDescriptor] = [], samples: [MKVSampleModel] = []
    for index in 0..<count {
        let descriptor = ClusterDescriptor(elementOffset: Int64(data.count), payloadOffset: Int64(data.count + 12), payloadSize: payloads[index].count)
        descriptors.append(descriptor)
        let parser = ClusterFixtureParser(timecodeScale: 1_000_000,
            trackInfo: { _ in .init(type: .audio, isAAC: false, frameDuration: 32_000_000,
                sampleRate: nil, samplesPerFrame: nil, codec: "A_AC3") },
            appendSample: { _, sample in samples.append(sample) })
        try await parser.parseCluster(clusterData: payloads[index], clusterAbsoluteStart: descriptor.payloadOffset)
        data += clusters[index]
        if index + 1 < count { data += gap }
    }
    return (data, descriptors, samples)
}

func virtualMKV() -> (SparseByteSource, [Int64]) {
    func bytes(_ value: UInt64, count: Int) -> Data { Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    func size(_ value: UInt64) -> Data { bytes(value | (UInt64(1) << 56), count: 8) }
    func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + size(UInt64(payload.count)) + payload }
    let ebml = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Data("matroska".utf8)))
    let info = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], bytes(1_000_000, count: 4)))
    let entry = element([0xD7], bytes(1, count: 1)) + element([0x83], bytes(2, count: 1)) + element([0x86], Data("A_PCM/INT/LIT".utf8)) + element([0x23, 0xE3, 0x83], bytes(40_000_000, count: 8))
    let tracks = element([0x16, 0x54, 0xAE, 0x6B], element([0xAE], entry))
    let frameBytes: UInt64 = 24_000_000_000
    func cluster(_ time: UInt64) -> Data {
        let timestamp = element([0xE7], bytes(time, count: 2))
        let blockHeader = Data([0xA3]) + size(frameBytes + 4) + Data([0x81, 0, 0, 0x80])
        return Data([0x1F, 0x43, 0xB6, 0x75]) + size(UInt64(timestamp.count + blockHeader.count) + frameBytes) + timestamp + blockHeader
    }
    let clusterLength = Int64(cluster(0).count) + Int64(frameBytes)
    func cues(_ base: Int64) -> Data {
        var result = Data()
        for i in 0..<3 {
            let position = element([0xF7], bytes(1, count: 1)) + element([0xF1], bytes(UInt64(base + Int64(i) * clusterLength), count: 8))
            result += element([0xBB], element([0xB3], bytes(UInt64(i * 40), count: 2)) + element([0xB7], position))
        }
        return element([0x1C, 0x53, 0xBB, 0x6B], result)
    }
    let clusterBase = Int64(info.count + tracks.count + cues(0).count)
    let segmentStart = Int64(ebml.count + 12)
    let prefix = ebml + Data([0x18, 0x53, 0x80, 0x67]) + Data([0x01]) + Data(repeating: 0xFF, count: 7) + info + tracks + cues(clusterBase)
    let offsets = (0..<3).map { segmentStart + clusterBase + Int64($0) * clusterLength }
    var segments: [(Int64, Data)] = [(0, prefix)]
    for i in 0..<3 { segments.append((offsets[i], cluster(UInt64(i * 40)))) }
    return (SparseByteSource(length: offsets[2] + clusterLength, segments: segments), offsets)
}

final class FailingClusterSource: MKVByteSource, @unchecked Sendable {
    let data: Data
    let failureOffset: Int64
    var fileName: String { "failed-cluster.mkv" }
    var fileLength: Int64 { Int64(data.count) }
    init(data: Data, failureOffset: Int64) { self.data = data; self.failureOffset = failureOffset }
    func read(length: Int, from offset: Int64, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
        if offset == failureOffset {
            completionHandler(nil, MKVProviderError.invalidData("Injected cluster read failure"))
        } else {
            completionHandler(data.subdata(in: Int(offset)..<min(data.count, Int(offset) + length)), nil)
        }
    }
}

final class PagedChunkProvider: SeekChunkProvider, @unchecked Sendable {
    let samples: [MKVSampleModel]
    private let lock = NSLock()
    private var observed: [SeekRequest] = []
    private var observedRanges: [Range<Int64>] = []
    init(samples: [MKVSampleModel]) { self.samples = samples }
    func requests() -> [SeekRequest] { lock.lock(); defer { lock.unlock() }; return observed }
    func ranges() -> [Range<Int64>] { lock.lock(); defer { lock.unlock() }; return observedRanges }
    private func record(_ request: SeekRequest, range: Range<Int64>) { lock.lock(); observed.append(request); observedRanges.append(range); lock.unlock() }
    func requestChunk(for request: SeekRequest, range: Range<Int64>) async throws -> MKVSampleChunk {
        record(request, range: range)
        let anchor = samples.firstIndex { $0.offset == request.anchorOffset } ?? 0
        let start = max(0, anchor - (request.continuationDirection == .backward ? 63 : 8))
        let end = min(samples.count, anchor + (request.continuationDirection == .backward ? 9 : 64))
        return .init(source: .parsed,
            tracks: [.init(trackIndex: request.trackIndex, samples: Array(samples[start..<end]),
                           reachesTrackHead: start == 0, reachesTrackTail: end == samples.count)])
    }
    func requestChunk(range: Range<Int64>, trackIndex: Int, targetPTS: Double?, targetSeconds: Double?, timeline: MKVSampleCoverageTimeline, continuationDirection: SeekContinuationDirection?) async throws -> MKVSampleChunk {
        throw MKVProviderError.invalidData("Exact anchor request required")
    }
}

final class HeldCursorPageProvider: SeekChunkProvider, @unchecked Sendable {
    let provider: PagedChunkProvider
    let gate: ControlledProbeCalls
    init(samples: [MKVSampleModel], gate: ControlledProbeCalls) {
        provider = PagedChunkProvider(samples: samples); self.gate = gate
    }
    func requestChunk(for request: SeekRequest, range: Range<Int64>) async throws -> MKVSampleChunk {
        await gate.started(range)
        return try await provider.requestChunk(for: request, range: range)
    }
    func requestChunk(range: Range<Int64>, trackIndex: Int, targetPTS: Double?, targetSeconds: Double?,
                      timeline: MKVSampleCoverageTimeline, continuationDirection: SeekContinuationDirection?) async throws -> MKVSampleChunk {
        throw MKVProviderError.invalidData("Exact anchor request required")
    }
}

actor CheckpointCount {
    var count = 0
    func increment() { count += 1 }
}

actor ControlledProbeCalls {
    private var count = 0
    private var blocked = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var range: Range<Int64> = 0..<1
    func blockNextRange() { blocked = true }
    func started(_ range: Range<Int64>) async {
        count += 1; self.range = range
        let ready = waiters.filter { $0.0 <= count }
        waiters.removeAll { $0.0 <= count }
        for (_, continuation) in ready { continuation.resume() }
        if blocked { await withCheckedContinuation { releaseWaiter = $0 } }
    }
    func waitForRangeCount(_ count: Int) async {
        if self.count >= count { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
    func release() { blocked = false; releaseWaiter?.resume(); releaseWaiter = nil }
    func lastRange() -> Range<Int64> { range }
    func rangeCount() -> Int { count }
}

final class ControlledPageProvider: MKVUnifiedIndexing {
    let control: ControlledProbeCalls
    let fixture: MKVIndexSnapshot
    init(control: ControlledProbeCalls, fixture: MKVIndexSnapshot) { self.control = control; self.fixture = fixture }
    func load(byteSource: MKVByteSource, context: IndexingContext) async throws -> MKVIndexSnapshot {
        var result = fixture
        if let (range, _) = context.intent.rangeScope {
            await control.started(range)
            try context.checkCancellation()
            result.tracks = fixture.tracks.map { track in
                var model = track
                model.samples = track.samples.filter { range.contains($0.offset) }
                return model
            }
            result.parsedCoverage = .init(range: range, reachesTrackHead: range.lowerBound == 0, reachesTrackTail: range.upperBound >= byteSource.fileLength)
        } else {
            result.tracks = fixture.tracks.map { track in var model = track; model.samples = []; return model }
            result.parsedCoverage = nil
        }
        return result
    }
    func exportReusableState(for byteSource: MKVByteSource) -> MKVReusableIndexState? { nil }
    func importReusableState(_ state: MKVReusableIndexState) { }
}

func virtualMultiBlockCluster() -> SparseByteSource {
    func bytes(_ value: UInt64, count: Int) -> Data { Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    func size(_ value: UInt64) -> Data { bytes(value | (UInt64(1) << 56), count: 8) }
    func element(_ id: [UInt8], _ payload: Data) -> Data { Data(id) + size(UInt64(payload.count)) + payload }
    let ebml = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Data("matroska".utf8)))
    let info = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], bytes(1_000_000, count: 4)))
    let entry = element([0xD7], bytes(1, count: 1)) + element([0x83], bytes(2, count: 1)) + element([0x86], Data("A_PCM/INT/LIT".utf8)) + element([0x23, 0xE3, 0x83], bytes(40_000_000, count: 8))
    let tracks = element([0x16, 0x54, 0xAE, 0x6B], element([0xAE], entry))
    let timestamp = element([0xE7], bytes(2000, count: 2))
    let payloadBytes = 65_536
    let blockBytes = 13 + payloadBytes
    let clusterSize = timestamp.count + 600 * blockBytes
    let clusterHeader = Data([0x1F, 0x43, 0xB6, 0x75]) + size(UInt64(clusterSize)) + timestamp
    let prefix = ebml + Data([0x18, 0x53, 0x80, 0x67]) + Data([0x01]) + Data(repeating: 0xFF, count: 7) + info + tracks + clusterHeader
    var segments: [(Int64, Data)] = [(0, prefix)]
    for index in 0..<600 {
        let block = Data([0xA3]) + size(UInt64(payloadBytes + 4)) + Data([0x81]) + bytes(UInt64(index), count: 2) + Data([0x80])
        segments.append((Int64(prefix.count + index * blockBytes), block))
    }
    return SparseByteSource(length: Int64(prefix.count + 600 * blockBytes), segments: segments)
}

struct SeededReaderRandom {
    var seed: UInt64
    mutating func next(_ count: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int((seed >> 32) % UInt64(count))
    }
}

/// Fixture construction exercises the resident-window parser entry; source-backed tests exercise the same rules across refill boundaries.
struct ClusterFixtureParser {
    let timecodeScale: UInt64
    let trackInfo: (Int) -> EBMLClusterTrackInfo?
    let appendSample: (Int, MKVSampleModel) -> Void
    func parseCluster(clusterData: Data, clusterAbsoluteStart: Int64) async throws {
        let execution = EBMLSampleExecutionContext(timecodeScale: timecodeScale,
            trackInfo: trackInfo(1).map { [1: $0] } ?? [:], streamingBufferSize: 16384,
            indexingContext: nil, clusterMetadataCache: EBMLClusterMetadataCache())
        try await EBMLClusterExecutor(execution: execution).parseClusterData(clusterData,
            absoluteStart: clusterAbsoluteStart, appendSample: appendSample)
    }
}

func assertThrowsAsync(file: StaticString = #filePath, line: UInt = #line,
                               _ operation: () async throws -> Void) async {
    do { try await operation(); XCTFail("Expected an error", file: file, line: line) }
    catch {}
}
