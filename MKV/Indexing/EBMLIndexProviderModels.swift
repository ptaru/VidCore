import Foundation

/// Mutable unpublished track state over the same model used by the consumer.
@dynamicMemberLookup
final class TrackBuilder {
    private var model: MKVTrackModel
    private struct ReorderConfiguration: Equatable {
        let codec: String
        let extradata: Data?
    }
    private var reorderConfiguration: ReorderConfiguration?
    private var hasParsedReorderConfiguration = false
    /// PCM/ALAC packet grid read from first cluster: track origin and frames per packet (0 when varying).
    struct PacketLayout {
        let origin: Double
        let pcmFrames: Int
    }
    var packetLayout: PacketLayout?
    var pcmFrameBytes: Int? {
        guard model.codec.hasPrefix("A_PCM/"), let channels = model.channels, channels > 0,
              let bits = model.audioBitDepth, bits > 0, bits % 8 == 0 else { return nil }
        return Int(channels) * Int(bits / 8)
    }
    subscript<T>(dynamicMember keyPath: WritableKeyPath<MKVTrackModel, T>) -> T {
        get { model[keyPath: keyPath] }
        _modify { yield &model[keyPath: keyPath] }
    }
    var languageTag: String? { model.metadata.language }
    var title: String? { model.metadata.title }
    var codecDelaySeconds: Double? { model.codecDelay }
    var seekPreRollSeconds: Double? { model.seekPreRoll }
    var codecConfigSource: MKVCodecConfigSource? {
        get { model.codecConfigSource.flatMap(MKVCodecConfigSource.init(rawValue:)) }
        set { model.codecConfigSource = newValue?.rawValue }
    }

    init(index: Int, type: MKVTrackType, codec: String, languageTag: String?, title: String?, width: Int32, height: Int32, extradata: Data?, dolbyVisionConfigurationData: Data?, fourcc: String?, timescale: Int, nominalFPS: Double?, frameDuration: Int64?, sampleRate: Double?, channels: UInt32?, audioBitDepth: UInt32?, samplesPerFrame: Int?, codecDelaySeconds: Double?, seekPreRollSeconds: Double?, isEnabledTrack: Bool, isDefaultTrack: Bool, containerVideoMetadata: MKVVideoBitstreamMetadata?) {
        var metadata = MKVTrackMetadata()
        metadata.language = languageTag; metadata.title = title
        model = MKVTrackModel(index: index, type: type, codec: codec, width: width, height: height,
            extradata: extradata, effectiveExtradata: extradata, codecConfigSource: nil,
            dolbyVisionConfigurationData: dolbyVisionConfigurationData, fourcc: fourcc, timescale: timescale,
            nominalFPS: nominalFPS, frameDuration: frameDuration, sampleRate: sampleRate, channels: channels,
            audioBitDepth: audioBitDepth, samplesPerFrame: samplesPerFrame, codecDelay: codecDelaySeconds,
            seekPreRoll: seekPreRollSeconds, videoMetadata: nil, containerVideoMetadata: containerVideoMetadata,
            maxReorderFrames: nil, isEnabledTrack: isEnabledTrack, isDefaultTrack: isDefaultTrack,
            metadata: metadata, samples: [])
    }

    private init(model: MKVTrackModel, reorderConfiguration: ReorderConfiguration?, parsed: Bool) {
        self.model = model
        self.reorderConfiguration = reorderConfiguration
        hasParsedReorderConfiguration = parsed
    }

    func build() -> MKVTrackModel {
        var trackMetadata = MKVTrackMetadata()
        trackMetadata.language = languageTag
        trackMetadata.title = title
        if let vm = self.videoMetadata {
            if let profileIDC = vm.profileIDC {
                trackMetadata.profile = "profile_idc=\(profileIDC)"
            }
            if let bitDepth = vm.bitDepthLuma, let chroma = vm.chromaFormat {
                let chromaLabel: String
                switch chroma {
                case 0: chromaLabel = "400"
                case 1: chromaLabel = "420"
                case 2: chromaLabel = "422"
                case 3: chromaLabel = "444"
                default: chromaLabel = "unknown"
                }
                trackMetadata.pixFmt = "yuv\(chromaLabel)p\(bitDepth)"
            }
        }
        let configuration = ReorderConfiguration(codec: model.codec, extradata: model.effectiveExtradata ?? model.extradata)
        if !hasParsedReorderConfiguration || reorderConfiguration != configuration {
            model.maxReorderFrames = MKVReorderDepthParser.parseAndLog(trackIndex: self.index,
                codecID: self.codec, extradata: configuration.extradata)
            reorderConfiguration = configuration
            hasParsedReorderConfiguration = true
        }
        var result = model
        result.metadata = trackMetadata
        return result
    }

    func updateDimensionsFromBitstream() {
        guard let metadata = self.videoMetadata else { return }
        if metadata.cleanApertureWidth != nil || metadata.cleanApertureHeight != nil {
            if let encodedWidth = metadata.encodedWidth, encodedWidth > 0 {
                self.width = encodedWidth
            }
            if let encodedHeight = metadata.encodedHeight, encodedHeight > 0 {
                self.height = encodedHeight
            }
            return
        }
        if let codedWidth = metadata.codedWidth, codedWidth > 0 {
            self.width = codedWidth
        }
        if let codedHeight = metadata.codedHeight, codedHeight > 0 {
            self.height = codedHeight
        }
    }

    func structuralClone() -> TrackBuilder {
        var structural = model
        structural.samples = []
        let clone = TrackBuilder(model: structural, reorderConfiguration: reorderConfiguration,
            parsed: hasParsedReorderConfiguration)
        clone.packetLayout = packetLayout
        return clone
    }

}

struct EBMLReusableStructuralCueState {
    // Shared only by providers cloned from this reader's structural state.
    let clusterMetadataCache: EBMLClusterMetadataCache
    let fileName: String
    let fileLength: Int64
    let timecodeScale: UInt64
    let durationSeconds: Double
    let segmentOffset: Int64
    let segmentDataEnd: Int64?
    var trackBuilders: [Int: TrackBuilder]
    let cachedHeaderClusterDescriptors: [ClusterDescriptor]
    let cachedHeaderLastScanOffset: Int64
    let cachedHeaderLastClusterIndex: Int
    let hasReusableHeaderState: Bool
    let cachedCueIndex: CueIndex?
    let cachedFirstClusterElementOffset: Int64?
}

struct ClusterDescriptor: Hashable {
    let elementOffset: Int64
    let payloadOffset: Int64
    let payloadSize: Int

    var elementDataEndOffset: Int64 {
        payloadOffset + Int64(payloadSize)
    }

    var totalElementSize: Int64 {
        elementDataEndOffset - elementOffset
    }
}

/// Completed raw cluster metadata before canonical timing resolution; reuse never substitutes approximate timing or changes coverage/publication rules.
final class EBMLClusterMetadataCache: @unchecked Sendable {
    struct Track: Hashable {
        let number: Int
        let type: String
        let isAAC: Bool
        let frameDuration: Int64?
        let sampleRate: Double?
        let samplesPerFrame: Int?
        var codec: String? = nil
        var alacFrameLength: Int? = nil
    }
    struct Key: Hashable {
        let fileName: String
        let fileLength: Int64
        let descriptor: ClusterDescriptor
        let timecodeScale: UInt64
        let tracks: [Track]
    }
    private struct Entry {
        let records: [Int: [MKVSampleModel]]
        let cost: Int
        var access: UInt64
    }
    private let lock = NSLock()
    private let maximumBytes: Int
    private let maximumEntries: Int
    private var entries: [Key: Entry] = [:]
    private struct SourceOffset: Hashable {
        let fileName: String
        let fileLength: Int64
        let offset: Int64
        init(_ key: Key) {
            fileName = key.fileName; fileLength = key.fileLength; offset = key.descriptor.elementOffset
        }
        init(fileName: String, fileLength: Int64, offset: Int64) {
            self.fileName = fileName; self.fileLength = fileLength; self.offset = offset
        }
    }
    private struct InFlightEntry {
        let owner: UUID
        var waiters: [UUID: WaiterState] = [:]
    }
    private final class WaiterState: @unchecked Sendable {
        var resolved = false
        var result: [Int: [MKVSampleModel]]?
        var continuation: CheckedContinuation<[Int: [MKVSampleModel]]?, Never>?
    }
    enum AcquireResult {
        case hit([Int: [MKVSampleModel]])
        case owner(UUID)
        case retry
    }
    private var extents: [SourceOffset: [ClusterDescriptor: Int]] = [:]
    private var inFlight: [Key: InFlightEntry] = [:]
    private var bytes = 0
    private var clock: UInt64 = 0

    init(maximumBytes: Int = 4 * 1024 * 1024, maximumEntries: Int = 256) {
        self.maximumBytes = max(0, maximumBytes)
        self.maximumEntries = max(0, maximumEntries)
    }

    func records(for key: Key) -> [Int: [MKVSampleModel]]? {
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[key] else { return nil }
        clock &+= 1; entry.access = clock; entries[key] = entry
        return entry.records
    }

    func beginOrWait(for key: Key, context: IndexingContext?) async -> AcquireResult {
        enum InitialState {
            case hit([Int: [MKVSampleModel]])
            case owner(UUID)
            case wait(UUID, WaiterState)
        }
        let state: InitialState = {
            lock.lock(); defer { lock.unlock() }
            if var entry = entries[key] {
                clock &+= 1; entry.access = clock; entries[key] = entry
                return .hit(entry.records)
            }
            if inFlight[key] == nil {
                let ownerID = UUID()
                inFlight[key] = InFlightEntry(owner: ownerID)
                return .owner(ownerID)
            }
            let waiterID = UUID()
            let waiter = WaiterState()
            inFlight[key]?.waiters[waiterID] = waiter
            return .wait(waiterID, waiter)
        }()

        switch state {
        case let .hit(records):
            return .hit(records)
        case let .owner(ownerID):
            return .owner(ownerID)
        case let .wait(waiterID, waiter):
            let observerID = context?.cancellationToken.observeCancellation { [weak self] in
                self?.cancelWaiter(key: key, waiterID: waiterID)
            }
            defer {
                if let observerID { context?.cancellationToken.removeCancellationObserver(observerID) }
            }
            let awaited: [Int: [MKVSampleModel]]? = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    attachContinuation(continuation, key: key, waiterID: waiterID, waiter: waiter)
                }
            } onCancel: { [weak self] in
                self?.cancelWaiter(key: key, waiterID: waiterID)
            }
            if let awaited { return .hit(awaited) }
            return .retry
        }
    }

    private func attachContinuation(
        _ continuation: CheckedContinuation<[Int: [MKVSampleModel]]?, Never>,
        key: Key,
        waiterID: UUID,
        waiter: WaiterState
    ) {
        lock.lock()
        if waiter.resolved {
            let result = waiter.result
            lock.unlock()
            continuation.resume(returning: result)
            return
        }
        if Task.isCancelled {
            inFlight[key]?.waiters.removeValue(forKey: waiterID)
            waiter.resolved = true
            waiter.result = nil
            lock.unlock()
            continuation.resume(returning: nil)
            return
        }
        waiter.continuation = continuation
        lock.unlock()
    }

    private func cancelWaiter(key: Key, waiterID: UUID) {
        let continuation: CheckedContinuation<[Int: [MKVSampleModel]]?, Never>?
        lock.lock()
        guard let waiter = inFlight[key]?.waiters.removeValue(forKey: waiterID), !waiter.resolved else {
            lock.unlock()
            return
        }
        waiter.resolved = true
        waiter.result = nil
        continuation = waiter.continuation
        waiter.continuation = nil
        lock.unlock()
        continuation?.resume(returning: nil)
    }

    func complete(_ records: [Int: [MKVSampleModel]], for key: Key, owner: UUID) {
        let continuations: [CheckedContinuation<[Int: [MKVSampleModel]]?, Never>]
        lock.lock()
        insertLocked(records, for: key)
        if inFlight[key]?.owner == owner, let entry = inFlight.removeValue(forKey: key) {
            var toResume: [CheckedContinuation<[Int: [MKVSampleModel]]?, Never>] = []
            toResume.reserveCapacity(entry.waiters.count)
            for waiter in entry.waiters.values where !waiter.resolved {
                waiter.resolved = true
                waiter.result = records
                if let continuation = waiter.continuation {
                    waiter.continuation = nil
                    toResume.append(continuation)
                }
            }
            continuations = toResume
        } else {
            continuations = []
        }
        lock.unlock()
        for continuation in continuations {
            continuation.resume(returning: records)
        }
    }

    func fail(for key: Key, owner: UUID) {
        let continuations: [CheckedContinuation<[Int: [MKVSampleModel]]?, Never>]
        lock.lock()
        if inFlight[key]?.owner == owner, let entry = inFlight.removeValue(forKey: key) {
            var toResume: [CheckedContinuation<[Int: [MKVSampleModel]]?, Never>] = []
            toResume.reserveCapacity(entry.waiters.count)
            for waiter in entry.waiters.values where !waiter.resolved {
                waiter.resolved = true
                waiter.result = nil
                if let continuation = waiter.continuation {
                    waiter.continuation = nil
                    toResume.append(continuation)
                }
            }
            continuations = toResume
        } else {
            continuations = []
        }
        lock.unlock()
        for continuation in continuations {
            continuation.resume(returning: nil)
        }
    }

    /// Completed parse proves the extent for this fixed source (exact element boundary only); ownership
    /// follows the metadata cache.
    func descriptor(fileName: String, fileLength: Int64, at offset: Int64) -> ClusterDescriptor? {
        lock.lock(); defer { lock.unlock() }
        let key = SourceOffset(fileName: fileName, fileLength: fileLength, offset: offset)
        guard let candidates = extents[key], candidates.count == 1 else { return nil }
        return candidates.keys.first
    }

    func insert(_ records: [Int: [MKVSampleModel]], for key: Key) {
        lock.lock(); defer { lock.unlock() }
        insertLocked(records, for: key)
    }

    private func insertLocked(_ records: [Int: [MKVSampleModel]], for key: Key) {
        let count = records.values.reduce(0) { $0 + $1.count }
        let cost = count * (MemoryLayout<MKVSampleModel>.stride + 32) + key.tracks.count * 128 + 256
        guard cost <= maximumBytes, maximumEntries > 0 else { return }
        // Concurrent parses may reach the same key; never replace an installed value with partial or later-mutated arrays.
        guard entries[key] == nil else { return }
        while bytes + cost > maximumBytes || entries.count >= maximumEntries {
            guard let victim = entries.min(by: { $0.value.access < $1.value.access }) else { break }
            bytes -= victim.value.cost; entries.removeValue(forKey: victim.key)
            let source = SourceOffset(victim.key), descriptor = victim.key.descriptor
            if let count = extents[source]?[descriptor], count > 1 { extents[source]?[descriptor] = count - 1 }
            else { extents[source]?.removeValue(forKey: descriptor) }
            if extents[source]?.isEmpty == true { extents.removeValue(forKey: source) }
        }
        clock &+= 1
        entries[key] = Entry(records: records, cost: cost, access: clock)
        extents[SourceOffset(key), default: [:]][key.descriptor, default: 0] += 1
        bytes += cost
    }
}

struct CueTrackPosition {
    let trackNumber: Int
    let clusterOffsetAbsolute: Int64
}

struct CuePoint {
    let cueTime: UInt64
    let trackPositions: [CueTrackPosition]
}

struct CueIndex {
    let cuePoints: [CuePoint]
    let uniqueClusterOffsets: [Int64]
    let clusterOffsetsByTrackNumber: [Int: [Int64]]
    let timeSpanSeconds: Double
    let trackCoverage: Int
    let isSynthetic: Bool
}

struct ParsedBlockPayload {
    let trackNumber: Int
    let basePTS: Double
    let flags: UInt8
    let isSimpleBlock: Bool
    let frameSizes: [Int]
    let firstFrameDataOffset: Int64
    var packetDurations: [Double?] = []
    var flacFrames: [EBMLBlockParsingHelpers.FLACFrame?] = []
}
