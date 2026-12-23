import Foundation
import CoreMedia
import AVFoundation
import MediaExtension
import MKV

extension MediaSample {
    func readerDecodeDuration(from dts: CMTime, converting time: (Double) -> CMTime) -> CMTime {
        if let presentationDurationSeconds {
            return time(presentationDurationSeconds)
        }
        if let nextDecodeTimestamp {
            // Subtract the converted endpoints so rounding matches the host DTS values.
            return time(nextDecodeTimestamp) - dts
        }
        return duration.map(time) ?? .invalid
    }

    var readerSyncInfo: AVSampleCursorSyncInfo {
        AVSampleCursorSyncInfo(
            sampleIsFullSync: ObjCBool(keyframe && !hasLeadingPictures),
            sampleIsPartialSync: ObjCBool(keyframe && hasLeadingPictures),
            sampleIsDroppable: ObjCBool(isDroppable))
    }
}

/// Boundary proof belongs to PreparedCursorView.
final class PreparedCursorProjection: Sendable {
    struct Record: Sendable {
        let pts: CMTime
        let dts: CMTime
        let duration: CMTime
        let sync: AVSampleCursorSyncInfo
        let dependency: AVSampleCursorDependencyInfo
        let storageRange: AVSampleCursorStorageRange?
        let customDelivery: Bool
    }
    let analysis: MediaCursorSampleAnalysis
    let byteSource: MEByteSource?
    let records: [Record]
    let cost: Int
    init(analysis: MediaCursorSampleAnalysis, track: any SampleCursorTrack) throws {
        self.analysis = analysis
        let scale = max(1, CMTimeScale(track.timescaleValue))
        let model = track.latestTrackModel
        let opus = model.codec == "A_OPUS"
        let restoresHeader = !(model.strippedHeader?.isEmpty ?? true)
        let source = track.cursorHost
        byteSource = source?.byteSource
        func time(_ seconds: Double) -> CMTime {
            guard scale > 0, seconds.isFinite else { return .invalid }
            let scaled = (seconds * Double(scale)).rounded()
            guard let value = Int64(exactly: scaled) else { return .invalid }
            return CMTime(value: value, timescale: scale)
        }
        var prepared: [Record] = []
        prepared.reserveCapacity(analysis.samples.count)
        for (index, sample) in analysis.samples.enumerated() {
            guard analysis.navigationEvidence.provesTraversal(from: index, to: index),
                  sample.offset >= 0, sample.size >= 0, sample.size > 0 || restoresHeader || sample.decodeOrdinal != nil else { throw MEError(.invalidParameter) }
            let pts = time(sample.pts), dts = time(sample.dts!)
            let duration = sample.readerDecodeDuration(from: dts, converting: time)
            guard pts.isNumeric, dts.isNumeric, duration.isNumeric,
                  duration.value > 0 || (duration.value == 0 && sample.decodeOrdinal != nil) else {
                throw MEError(.invalidParameter)
            }
            let (end, overflow) = sample.offset.addingReportingOverflow(Int64(sample.size))
            guard !overflow, source.map({ end <= $0.sourceFileLength }) ?? true else { throw MEError(.invalidParameter) }
            let custom = restoresHeader || sample.isInvisible || opus && (sample.trimStartNanoseconds != 0 || sample.trimEndNanoseconds != 0)
            let storageRange = !custom && source != nil
                ? AVSampleCursorStorageRange(offset: sample.offset, length: Int64(sample.size)) : nil
            let dependsOnOthers = sample.dependsOnOthersOverride ?? !sample.keyframe
            let hasDependentSamples = sample.hasDependentSamplesOverride ?? false
            let hasRedundantCoding = sample.hasRedundantCodingOverride ?? false
            prepared.append(.init(pts: pts, dts: dts, duration: duration,
                sync: sample.readerSyncInfo,
                dependency: .init(
                    sampleIndicatesWhetherItHasDependentSamples: ObjCBool(sample.indicatesHasDependentSamples),
                    sampleHasDependentSamples: ObjCBool(sample.indicatesHasDependentSamples && hasDependentSamples),
                    sampleIndicatesWhetherItDependsOnOthers: ObjCBool(sample.indicatesDependsOnOthers),
                    sampleDependsOnOthers: ObjCBool(sample.indicatesDependsOnOthers && dependsOnOthers),
                    sampleIndicatesWhetherItHasRedundantCoding: ObjCBool(sample.indicatesHasRedundantCoding),
                    sampleHasRedundantCoding: ObjCBool(sample.indicatesHasRedundantCoding && hasRedundantCoding)),
                storageRange: storageRange, customDelivery: custom))
        }
        records = prepared
        cost = records.count * MemoryLayout<Record>.stride + 256
    }
}

final class PreparedCursorView: Sendable {
    let projection: PreparedCursorProjection
    let snapshot: MediaCursorCacheSnapshot
    let decodeBounds: ClosedRange<Int>?
    let presentationBounds: ClosedRange<Int>?
    var analysis: MediaCursorSampleAnalysis { projection.analysis }
    init(projection: PreparedCursorProjection, snapshot: MediaCursorCacheSnapshot, reorderDepth: Int) {
        self.projection = projection
        self.snapshot = snapshot
        func bounds(_ timeline: MediaSampleCoverageTimeline) -> ClosedRange<Int>? {
            guard !snapshot.samples.isEmpty else { return nil }
            return SeekOperationEvaluator.traversableBounds(count: snapshot.samples.count, timeline: timeline,
                reorderDepth: reorderDepth, reachesHead: snapshot.reachesTrackHead, reachesTail: snapshot.reachesTrackTail)
        }
        decodeBounds = bounds(.decode)
        presentationBounds = bounds(.presentation)
    }
}

/// Cache ownership and live ownership are different. Weak accounting does not pin views.
final class PreparedCursorViewCache: @unchecked Sendable {
    struct Configuration: Hashable {
        let codec: String
        let extradata: Data
        let strippedHeader: Data
        let frameDuration: Int64
        let samplesPerFrame: Int
        let maxReorderFrames: Int
        let sampleRate: Double
        let channels: UInt32
        let codecDelay: Double
        let seekPreRoll: Double

        init(model: MediaTrackModel) {
            codec = model.codec
            extradata = model.effectiveExtradata ?? model.extradata ?? Data()
            strippedHeader = model.strippedHeader ?? Data()
            frameDuration = model.frameDuration ?? 0
            samplesPerFrame = model.samplesPerFrame ?? 0
            maxReorderFrames = model.maxReorderFrames ?? 16
            sampleRate = model.sampleRate ?? 0
            channels = model.channels ?? 0
            codecDelay = model.codecDelay ?? 0
            seekPreRoll = model.seekPreRoll ?? 0
        }

        // Fixed-size fields are included in MemoryLayout<Key>; codec and data own payload storage.
        var payloadBytes: Int { codec.utf8.count + extradata.count + strippedHeader.count }
    }

    private struct Key: Hashable {
        let analysis: ObjectIdentifier
        let track: Int
        let scale: Int
        let configuration: Configuration
        let source: ObjectIdentifier?
    }
    private struct Entry { let projection: PreparedCursorProjection; let cost: Int; var access: UInt64 }
    private final class WeakProjection {
        weak var value: PreparedCursorProjection?
        init(_ value: PreparedCursorProjection) { self.value = value }
    }
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var live: [WeakProjection] = []
    private var clock: UInt64 = 0
    private var bytes = 0
    private let maximumBytes: Int
    private let maximumEntries: Int
    init(maximumBytes: Int = 2 * 1024 * 1024, maximumEntries: Int = 32) {
        self.maximumBytes = max(0, maximumBytes)
        self.maximumEntries = max(0, maximumEntries)
    }
    func prepare(snapshot: MediaCursorCacheSnapshot, track: any SampleCursorTrack) throws -> PreparedCursorView? {
        guard !snapshot.samples.isEmpty, snapshot.analysis.hasCanonicalTiming else { return nil }
        let host = track.cursorHost
        let started = host?.diagnosticsMode == .profiling ? DispatchTime.now().uptimeNanoseconds : 0
        let analysis = snapshot.analysis
        let model = track.latestTrackModel
        let configuration = Configuration(model: model)
        let key = Key(analysis: ObjectIdentifier(analysis), track: track.modelIndex, scale: track.timescaleValue,
            configuration: configuration, source: host.map { ObjectIdentifier($0.byteSource) })
        let projection: PreparedCursorProjection
        let reused: Bool
        if let cached = lookup(key) {
            projection = cached
            reused = true
        } else {
            projection = insert(try PreparedCursorProjection(analysis: analysis, track: track), for: key)
            reused = false
        }
        let depth = track.hasNonTrivialFrameReordering ? max(0, model.maxReorderFrames ?? 16) : 0
        guard depth <= 64 else { throw MEError(.invalidParameter) }
        let view = PreparedCursorView(projection: projection, snapshot: snapshot, reorderDepth: depth)
        recordPreparation(started: started, reused: reused, diagnostics: host?.diagnostics)
        return view
    }
    private func lookup(_ key: Key) -> PreparedCursorProjection? {
        lock.lock(); defer { lock.unlock() }
        clock &+= 1
        guard let projection = entries[key]?.projection else { return nil }
        entries[key]?.access = clock
        return projection
    }

    private func insert(_ prepared: PreparedCursorProjection, for key: Key) -> PreparedCursorProjection {
        lock.lock(); defer { lock.unlock() }
        // Another independent cursor may have prepared the same immutable view.
        if let existing = entries[key] { return existing.projection }
        live.removeAll { $0.value == nil }
        live.append(WeakProjection(prepared))
        let ownershipCost = prepared.cost + key.configuration.payloadBytes + MemoryLayout<Key>.stride
        if maximumEntries > 0, ownershipCost <= maximumBytes {
            evictToFit(ownershipCost)
            clock &+= 1
            entries[key] = .init(projection: prepared, cost: ownershipCost, access: clock)
            bytes += ownershipCost
        }
        return prepared
    }

    /// Called only while holding the cache lock.
    private func evictToFit(_ ownershipCost: Int) {
        while bytes + ownershipCost > maximumBytes || entries.count >= maximumEntries {
            guard let victim = entries.min(by: { $0.value.access < $1.value.access }) else { return }
            bytes -= victim.value.cost
            entries.removeValue(forKey: victim.key)
        }
    }

    private func recordPreparation(started: UInt64, reused: Bool, diagnostics: ReaderDiagnostics?) {
        guard started > 0, let diagnostics else { return }
        diagnostics.record("preparationNs", value: Int64(DispatchTime.now().uptimeNanoseconds - started))
        diagnostics.record("preparations")
        if reused { diagnostics.record("preparedCacheHits") }
        let memory = statistics()
        diagnostics.observeMaximum("peakCacheBytes", value: Int64(memory.cacheBytes))
        diagnostics.observeMaximum("peakLiveProjectionBytes", value: Int64(memory.liveBytes))
        diagnostics.observeMaximum("peakPinnedProjectionBytes", value: Int64(memory.pinnedBytes))
    }

    func statistics() -> (cacheBytes: Int, liveBytes: Int, pinnedBytes: Int) {
        lock.lock(); defer { lock.unlock() }
        live.removeAll { $0.value == nil }
        let total = live.compactMap { $0.value }.reduce(0) { $0 + $1.cost }
        let ownedProjectionBytes = entries.values.reduce(0) { $0 + $1.projection.cost }
        return (bytes, total, max(0, total - ownedProjectionBytes))
    }
}
