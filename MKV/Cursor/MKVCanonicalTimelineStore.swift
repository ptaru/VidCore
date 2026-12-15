import Foundation

/// Immutable resolved pages isolated by the format reader's coordinator.
/// Raw pages retain only local reconstruction context; history is never retimed.
public final class MKVCanonicalTimelineStore {
    public struct PreparedPage {
        let raw: MKVIndexSnapshot
        let chunk: MKVSampleChunk
    }
    private struct Page {
        let id: UInt64
        let raw: MKVIndexSnapshot
        let chunk: MKVSampleChunk
        var access: UInt64
        let cost: Int
        let sampleCount: Int
    }
    private var pages: [Page] = []
    private var heads: [Int: Int64] = [:]
    private var tails: [Int: Int64] = [:]
    private var configurations: [Int: MKVTrackModel] = [:]
    private var clock: UInt64 = 0
    private let maximumSamples: Int
    private let maximumBytes: Int
    private var protectedOffsets: [Int: [Int64]] = [:]
    public private(set) var resolutionCount = 0
    public private(set) var residentBytes = 0
    /// Page-owned published samples, including overlapping owners.
    public private(set) var residentSamples = 0
    public var pageCount: Int { pages.count }

    public init(maximumSamples: Int = 50_000, maximumBytes: Int = 32 * 1024 * 1024) {
        self.maximumSamples = max(128, maximumSamples)
        self.maximumBytes = max(1024, maximumBytes)
    }

    public func protect(trackIndex: Int, offsets: [Int64]) {
        protectedOffsets[trackIndex] = Array(offsets.suffix(2))
    }

    /// Bounded predecessor/successor units supply only an incomplete seam; never merge all earlier history into a resolver input.
    public func reconstructionInput(_ snapshot: MKVIndexSnapshot) -> MKVIndexSnapshot {
        var input = snapshot
        guard var coverage = input.parsedCoverage else { return input }
        for index in input.tracks.indices {
            let model = input.tracks[index]
            guard let first = model.samples.first, let last = model.samples.last else { continue }
            let candidates = pages.filter { page in
                guard let old = page.raw.tracks.first(where: { $0.index == model.index }),
                      let range = page.raw.parsedCoverage?.range else { return false }
                return range.upperBound >= coverage.range.lowerBound && coverage.range.upperBound >= range.lowerBound &&
                    !old.samples.isEmpty
            }
            let predecessor = candidates.filter { $0.raw.tracks.first { $0.index == model.index }!.samples.first!.offset < first.offset }
                .max { $0.raw.tracks.first { $0.index == model.index }!.samples.last!.offset < $1.raw.tracks.first { $0.index == model.index }!.samples.last!.offset }
            let successor = candidates.filter { $0.raw.tracks.first { $0.index == model.index }!.samples.last!.offset > last.offset }
                .min { $0.raw.tracks.first { $0.index == model.index }!.samples.first!.offset < $1.raw.tracks.first { $0.index == model.index }!.samples.first!.offset }
            for page in [predecessor, successor].compactMap({ $0 }) {
                guard let oldCoverage = page.raw.parsedCoverage,
                      oldCoverage.range.upperBound >= coverage.range.lowerBound,
                      coverage.range.upperBound >= oldCoverage.range.lowerBound,
                      let old = page.raw.tracks.first(where: { $0.index == model.index }) else { continue }
                let beforeEnd = Self.offsetPartition(old.samples, offset: first.offset, inclusive: false)
                let afterStart = Self.offsetPartition(old.samples, offset: last.offset, inclusive: true)
                var start = max(0, beforeEnd - 128), anchors = 0
                for index in (0..<beforeEnd).reversed() where old.samples[index].keyframe {
                    anchors += 1
                    if anchors == 2 { start = index; break }
                }
                var end = min(old.samples.count, afterStart + 128)
                anchors = 0
                for index in afterStart..<old.samples.count where old.samples[index].keyframe {
                    anchors += 1
                    if anchors == 2 { end = index + 1; break }
                }
                let context = Array(old.samples[start..<beforeEnd]) + Array(old.samples[afterStart..<end])
                input.tracks[index].samples = MKVSnapshotMerge.mergeSamples(existing: input.tracks[index].samples, incoming: context)
                if context.first?.offset == old.samples.first?.offset, oldCoverage.reachesTrackHead { coverage.reachesTrackHead = true }
                if context.last?.offset == old.samples.last?.offset, oldCoverage.reachesTrackTail { coverage.reachesTrackTail = true }
            }
        }
        input.parsedCoverage = coverage
        return input
    }

    private static func offsetPartition(_ samples: [MKVSampleModel], offset: Int64, inclusive: Bool) -> Int {
        var low = 0, high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].offset < offset || (inclusive && samples[mid].offset == offset) { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    /// Pure work; production executes this on a dispatch worker, not the actor.
    public static func prepare(_ snapshot: MKVIndexSnapshot, trackIndex: Int?) throws -> PreparedPage {
        guard let coverage = snapshot.parsedCoverage else {
            throw MKVProviderError.invalidData("Canonical indexing requires contiguous metadata coverage")
        }
        var slices: [MKVSampleChunk.TrackSlice] = []
        for model in snapshot.tracks where trackIndex == nil || model.index == trackIndex {
            let records = try resolve(samples: model.samples, model: model, atEnd: coverage.reachesTrackTail, atHead: coverage.reachesTrackHead)
            slices.append(.init(trackIndex: model.index, samples: records,
                                reachesTrackHead: coverage.reachesTrackHead && records.first?.offset == model.samples.first?.offset,
                                reachesTrackTail: coverage.reachesTrackTail && records.last?.offset == model.samples.last?.offset,
                                reconstructionEvidence: .init(parsedRange: coverage.range,
                                    needsPredecessor: !coverage.reachesTrackHead && model.samples.first?.offset != records.first?.offset,
                                    needsSuccessor: !coverage.reachesTrackTail && model.samples.last?.offset != records.last?.offset),
                                reorderDepth: model.type == .video ? model.maxReorderFrames : 0))
        }
        var raw = snapshot
        raw.cueSeekPoints = []
        raw.containerMetadata = MKVContainerMetadata()
        return PreparedPage(raw: raw, chunk: .init(source: .parsed, tracks: slices))
    }

    public func install(_ prepared: PreparedPage) throws -> MKVSampleChunk {
        for slice in prepared.chunk.tracks {
            try MKVSampleTimingValidation.validatePublished(slice.samples)
            guard slice.samples.allSatisfy({ sample in
                sample.hasCanonicalTiming && (sample.nextDecodeOffset.map { $0 > sample.offset } ?? true)
            }), slice.records.hasIncreasingOffsets else {
                throw MKVProviderError.invalidData("Canonical page requires ordered immutable records")
            }
        }
        for model in prepared.raw.tracks {
            if let old = configurations[model.index] {
                guard old.codec == model.codec, (old.effectiveExtradata ?? old.extradata) == (model.effectiveExtradata ?? model.extradata),
                      old.strippedHeader == model.strippedHeader,
                      old.frameDuration == model.frameDuration, old.maxReorderFrames == model.maxReorderFrames,
                      old.sampleRate == model.sampleRate, old.samplesPerFrame == model.samplesPerFrame,
                      old.codecDelay == model.codecDelay, old.seekPreRoll == model.seekPreRoll,
                      old.channels == model.channels, old.audioBitDepth == model.audioBitDepth else {
                    throw MKVProviderError.unsupported("Midstream timing configuration changed")
                }
            }
        }
        for slice in prepared.chunk.tracks {
            guard let first = slice.samples.first, let last = slice.samples.last else { continue }
            for page in pages {
                guard let old = page.chunk.tracks.first(where: { $0.trackIndex == slice.trackIndex }),
                      let oldFirst = old.samples.first, let oldLast = old.samples.last,
                      oldFirst.offset <= last.offset, first.offset <= oldLast.offset else { continue }
                var oldIndex = Self.offsetPartition(old.samples, offset: first.offset, inclusive: false)
                var newIndex = Self.offsetPartition(slice.samples, offset: oldFirst.offset, inclusive: false)
                while oldIndex < old.samples.count, newIndex < slice.samples.count {
                    let record = old.samples[oldIndex], new = slice.samples[newIndex]
                    if record.offset < new.offset { oldIndex += 1 }
                    else if new.offset < record.offset { newIndex += 1 }
                    else {
                        guard record == new else {
                            throw MKVProviderError.invalidData("Canonical page record disagreement at offset \(record.offset)")
                        }
                        oldIndex += 1; newIndex += 1
                    }
                }
            }
        }
        clock &+= 1; resolutionCount += 1
        let sampleCount = prepared.chunk.tracks.reduce(0) { $0 + $1.samples.count }
        let count = prepared.raw.tracks.reduce(0) { $0 + $1.samples.count } + sampleCount
        let cost = count * MemoryLayout<MKVSampleModel>.stride + 512 * prepared.raw.tracks.count
        for model in prepared.raw.tracks {
            if configurations[model.index] == nil { var configuration = model; configuration.samples = []; configurations[model.index] = configuration }
        }
        for slice in prepared.chunk.tracks {
            if slice.reachesTrackHead { heads[slice.trackIndex] = slice.samples.first?.offset }
            if slice.reachesTrackTail { tails[slice.trackIndex] = slice.samples.last?.offset }
        }
        pages.append(Page(id: clock, raw: prepared.raw, chunk: prepared.chunk, access: clock, cost: cost, sampleCount: sampleCount))
        residentBytes += cost
        residentSamples += sampleCount
        trim()
        return prepared.chunk
    }

    public func ingest(_ snapshot: MKVIndexSnapshot, trackIndex: Int?) throws -> MKVSampleChunk {
        try install(Self.prepare(reconstructionInput(snapshot), trackIndex: trackIndex))
    }

    private func trim() {
        let protectedPages = Set(pages.compactMap { page -> UInt64? in
            for slice in page.chunk.tracks {
                for offset in protectedOffsets[slice.trackIndex] ?? [] {
                    let index = Self.offsetPartition(slice.samples, offset: offset, inclusive: false)
                    if index < slice.samples.count, slice.samples[index].offset == offset { return page.id }
                }
            }
            return nil
        })
        while pages.count > 1 && (residentBytes > maximumBytes || residentSamples > maximumSamples) {
            guard let index = pages.indices.filter({ !protectedPages.contains(pages[$0].id) }).min(by: { pages[$0].access < pages[$1].access }) else { break }
            let evicted = pages.remove(at: index)
            residentBytes -= evicted.cost
            residentSamples -= evicted.sampleCount
        }
    }

    public func cachedChunk(for range: Range<Int64>, trackIndex: Int) throws -> MKVSampleChunk? {
        guard let index = pages.indices.last(where: { index in
            guard let coverage = pages[index].raw.parsedCoverage else { return false }
            return coverage.range.lowerBound <= range.lowerBound && coverage.range.upperBound >= range.upperBound &&
                pages[index].chunk.tracks.contains { $0.trackIndex == trackIndex && !$0.samples.isEmpty }
        }) else { return nil }
        clock &+= 1; pages[index].access = clock
        return .init(source: .reusedRangeCache, tracks: pages[index].chunk.tracks)
    }

    /// Bounded exact chain from immutable pages: no resolving/sorting on cache hit and no crossing disconnected pages.
    public func adjacentChunk(trackIndex: Int, anchorOffset: Int64, direction: SeekContinuationDirection, limit: Int = 2048, allowAnchorOnly: Bool = false) -> MKVSampleChunk? {
        guard let anchor = locate(trackIndex: trackIndex, offset: anchorOffset) else { return nil }
        let head = heads[trackIndex], tail = tails[trackIndex]
        var before: [MKVSampleModel] = [], after: [MKVSampleModel] = []
        var current = anchor
        for _ in 0..<max(0, direction == .backward ? limit : 128) {
            guard let previous = predecessor(of: current, trackIndex: trackIndex) else { break }
            before.append(sample(at: previous)); current = previous
        }
        current = anchor
        for _ in 0..<max(0, direction == .forward ? limit : 128) {
            guard let next = successor(of: current, trackIndex: trackIndex) else { break }
            after.append(sample(at: next)); current = next
        }
        guard allowAnchorOnly || (direction == .forward ? (!after.isEmpty || tail == anchorOffset) : (!before.isEmpty || head == anchorOffset)) else { return nil }
        let samples = before.reversed() + [sample(at: anchor)] + after
        // Touch every overlapping page owner; the page index is small, so no per-record owner sets or history maps exist.
        clock &+= 1
        for index in pages.indices {
            guard let slice = pages[index].chunk.tracks.first(where: { $0.trackIndex == trackIndex }) else { continue }
            var position = Self.offsetPartition(slice.samples, offset: samples.first!.offset, inclusive: false)
            for record in samples {
                while position < slice.samples.count, slice.samples[position].offset < record.offset { position += 1 }
                if position < slice.samples.count, slice.samples[position].offset == record.offset {
                    pages[index].access = clock; break
                }
            }
        }
        return .init(source: .reusedRangeCache, tracks: [
            .init(trackIndex: trackIndex, samples: Array(samples), reachesTrackHead: samples.first?.offset == head,
                  reachesTrackTail: samples.last?.offset == tail, reorderDepth: configurations[trackIndex]?.maxReorderFrames ?? 0)
        ])
    }

    private struct Location {
        let page: Int
        let track: Int
        let record: Int
    }

    private func sample(at location: Location) -> MKVSampleModel {
        pages[location.page].chunk.tracks[location.track].samples[location.record]
    }

    private func locate(trackIndex: Int, offset: Int64) -> Location? {
        for page in pages.indices {
            guard let track = pages[page].chunk.tracks.firstIndex(where: { $0.trackIndex == trackIndex }) else { continue }
            let records = pages[page].chunk.tracks[track].samples
            guard let first = records.first, let last = records.last, first.offset <= offset, offset <= last.offset else { continue }
            let index = Self.offsetPartition(records, offset: offset, inclusive: false)
            if index < records.count, records[index].offset == offset { return Location(page: page, track: track, record: index) }
        }
        return nil
    }

    private func successor(of location: Location, trackIndex: Int) -> Location? {
        guard let offset = sample(at: location).nextDecodeOffset else { return nil }
        let records = pages[location.page].chunk.tracks[location.track].samples
        if location.record + 1 < records.count, records[location.record + 1].offset == offset {
            return Location(page: location.page, track: location.track, record: location.record + 1)
        }
        return locate(trackIndex: trackIndex, offset: offset)
    }

    private func predecessor(of location: Location, trackIndex: Int) -> Location? {
        let offset = sample(at: location).offset
        if location.record > 0 {
            let previous = Location(page: location.page, track: location.track, record: location.record - 1)
            if sample(at: previous).nextDecodeOffset == offset { return previous }
        }
        for page in pages.indices {
            guard let track = pages[page].chunk.tracks.firstIndex(where: { $0.trackIndex == trackIndex }) else { continue }
            let records = pages[page].chunk.tracks[track].samples
            let index = Self.offsetPartition(records, offset: offset, inclusive: false)
            if index > 0, records[index - 1].nextDecodeOffset == offset {
                return Location(page: page, track: track, record: index - 1)
            }
        }
        return nil
    }

    /// Bounded lookahead decode clock: a supported timing profile, not recovery of the original muxing clock.
    /// Ambiguous/missing durations or clocks outside the profile fail explicitly.
    public static func resolve(samples raw: [MKVSampleModel], model: MKVTrackModel, atEnd: Bool, atHead: Bool = false) throws -> [MKVSampleModel] {
        try MKVAudioTimingPolicy.validateMetadata(codecDelay: model.codecDelay, seekPreRoll: model.seekPreRoll, codec: model.codec)
        try MKVSampleTimingValidation.validateRawTiming(raw)
        if model.type == .audio, let rate = model.sampleRate, !rate.isFinite || rate <= 0 {
            throw MKVProviderError.invalidData("Invalid audio sample rate")
        }
        let result = try resolveValidatedInput(samples: raw, model: model, atEnd: atEnd, atHead: atHead)
        try MKVSampleTimingValidation.validatePublished(result, requireSuccessorTiming: true)
        return result
    }

    private static func resolveValidatedInput(samples raw: [MKVSampleModel], model: MKVTrackModel, atEnd: Bool, atHead: Bool) throws -> [MKVSampleModel] {
        guard !raw.isEmpty else { return [] }
        let horizon: Int
        if model.type == .video {
            guard let depth = model.maxReorderFrames, (0...64).contains(depth) else {
                throw MKVProviderError.unsupported("Video reorder depth is unresolved; canonical timing cannot be published")
            }
            horizon = depth
        } else { horizon = 0 }
        if model.type == .video, horizon > 0, model.codec.uppercased().contains("MPEG2") {
            return try resolvePresentationSlotUnits(samples: raw, model: model, atEnd: atEnd, atHead: atHead, depth: horizon)
        }
        if horizon > 0 {
            let classifySync = model.codec == "V_MPEG4/ISO/AVC" || model.codec == "V_MPEGH/ISO/HEVC"
            if (model.frameDuration ?? 0) <= 0, raw.allSatisfy({ $0.duration != nil }) {
                return try resolveExplicitVideoTiming(samples: raw, delay: model.codecDelay ?? 0, atEnd: atEnd, depth: horizon, classifySync: classifySync)
            }
            return try resolveVideoTimingUnits(samples: raw, model: model, atEnd: atEnd, atHead: atHead, depth: horizon, classifySync: classifySync)
        }
        var samples = raw
        let delay = model.codecDelay ?? 0
        let metadataDuration: Double? = {
            if let ns = model.frameDuration, ns > 0 { return Double(ns) / 1_000_000_000 }
            if let rate = model.sampleRate, rate > 0, let count = model.samplesPerFrame, count > 0 {
                return Double(count) / rate
            }
            return nil
        }()
        for i in samples.indices {
            samples[i].pts -= delay
            if samples[i].duration == nil {
                if model.type == .audio {
                    samples[i].duration = try MKVAudioTimingPolicy.packetDuration(
                        codec: model.codec, size: samples[i].size + (model.strippedHeader?.count ?? 0),
                        frameDuration: model.frameDuration,
                        rate: model.sampleRate, count: model.samplesPerFrame,
                        channels: model.channels, bitDepth: model.audioBitDepth)
                } else if let metadataDuration { samples[i].duration = metadataDuration }
                if samples[i].duration == nil, i + 1 < raw.count, raw[i + 1].pts > raw[i].pts {
                    samples[i].duration = raw[i + 1].pts - raw[i].pts
                }
            }
        }
        if model.codec == "A_OPUS", atHead, delay > 0 {
            let delayNanos = Int64((delay * 1_000_000_000).rounded())
            samples = try MKVAudioTimingPolicy.addingInitialTrim(delayNanos, to: samples)
        }
        // Compute one extra DTS to validate the last published sample's successor.
        let publishCount = atEnd ? samples.count : samples.count - 1
        guard publishCount > 0 else { return [] }
        let computeCount = min(samples.count, publishCount + 1)
        for i in 0..<computeCount {
            guard samples[i].pts.isFinite else { throw MKVProviderError.invalidData("Non-finite presentation timestamp") }
            if i < publishCount {
                guard let duration = samples[i].duration, duration.isFinite, duration > 0 else {
                    throw MKVProviderError.unsupported("Sample duration is unresolved in canonical timing profile")
                }
            }
            samples[i].dts = samples[i].pts
            if i > 0, let previous = samples[i - 1].dts, let current = samples[i].dts, current <= previous {
                throw MKVProviderError.unsupported("Decode clock exceeds bounded timing profile at sample \(i): previous=\(previous) current=\(current) PTS=\(samples[i].pts); additional codec timing is required")
            }
        }
        for i in 0..<publishCount {
            samples[i].hasCanonicalTiming = true
            samples[i].nextDecodeOffset = i + 1 < raw.count ? raw[i + 1].offset : nil
            samples[i].nextDecodeTimestamp = i + 1 < raw.count ? samples[i + 1].dts : nil
        }
        return Array(samples.prefix(publishCount))
    }

    private static func explicitVideoDecodeTime(samples: [MKVSampleModel], index: Int, delay: Double, depth: Int) -> Double? {
        guard samples[index].duration != nil else { return nil }
        var clock = samples[index].pts - delay
        var elapsed = 0.0
        for preceding in index..<min(index + depth, samples.count - 1) {
            guard let duration = samples[preceding].duration else { return nil }
            elapsed += duration
            clock = min(clock, samples[preceding + 1].pts - delay - elapsed)
        }
        return clock
    }

    private static func hasLeadingPictures(after index: Int, in samples: [MKVSampleModel], depth: Int) -> Bool {
        // The first earlier-PTS picture overtakes the anchor and every intervening picture, so reorder depth bounds its distance.
        let anchorPTS = samples[index].pts
        for next in (index + 1)..<min(samples.count, index + depth + 1) {
            let sample = samples[next]
            if sample.keyframe { break }
            if sample.pts < anchorPTS { return true }
        }
        return false
    }

    private static func resolveExplicitVideoTiming(samples raw: [MKVSampleModel], delay: Double, atEnd: Bool, depth: Int, classifySync: Bool) throws -> [MKVSampleModel] {
        let publishCount = atEnd ? raw.count : max(0, raw.count - depth - 1)
        guard publishCount > 0 else { return [] }
        var result: [MKVSampleModel] = []
        var previousDecodeTime: Double?
        for i in 0..<min(raw.count, publishCount + 1) {
            var sample = raw[i]
            guard let clock = explicitVideoDecodeTime(samples: raw, index: i, delay: delay, depth: depth), clock.isFinite else {
                throw MKVProviderError.unsupported("Video decode clock is unresolved")
            }
            if let previousDecodeTime, clock <= previousDecodeTime {
                throw MKVProviderError.unsupported("Explicit durations do not produce an increasing video decode clock")
            }
            previousDecodeTime = clock
            if !result.isEmpty { result[result.count - 1].nextDecodeTimestamp = clock }
            guard i < publishCount else { break }
            if classifySync, sample.keyframe {
                sample.hasLeadingPictures = hasLeadingPictures(after: i, in: raw, depth: depth)
            }
            sample.pts -= delay
            sample.dts = clock
            sample.nextDecodeOffset = i + 1 < raw.count ? raw[i + 1].offset : nil
            sample.hasCanonicalTiming = true
            result.append(sample)
        }
        return result
    }
    /// MPEG-2 DVD telecine/repeat-field timing can ignore constant DefaultDuration. Use actual presentation slots
    /// in complete sync-mark units, with a complete preceding unit supplying decode lookbehind.
    private static func resolvePresentationSlotUnits(samples raw: [MKVSampleModel], model: MKVTrackModel, atEnd: Bool, atHead: Bool, depth: Int) throws -> [MKVSampleModel] {
        var boundaries = raw.indices.filter { raw[$0].keyframe }
        if atEnd { boundaries.append(raw.count) }
        guard boundaries.count > 1 else { return [] }
        let first = boundaries[0], end = boundaries.last!
        let slots = raw[first..<end].map(\.pts).sorted()
        guard slots.allSatisfy(\.isFinite) else { throw MKVProviderError.invalidData("Non-finite MPEG-2 presentation time") }
        for i in 1..<slots.count where slots[i] <= slots[i - 1] {
            throw MKVProviderError.unsupported("MPEG-2 presentation slots overlap")
        }
        let presentationPositions = Dictionary(uniqueKeysWithValues: slots.enumerated().map { ($0.element, $0.offset) })
        let initialStep = model.frameDuration.map { Double($0) / 1_000_000_000 } ?? (slots.count > 1 ? slots[1] - slots[0] : 0)
        guard initialStep > 0 else { return [] }
        let delay = model.codecDelay ?? 0
        var result: [MKVSampleModel] = []
        func decodeTime(at ordinal: Int) -> Double {
            let time = ordinal >= 0 ? slots[ordinal] : slots[0] + Double(ordinal) * initialStep
            return time - delay
        }
        for unit in 0..<(boundaries.count - 1) {
            let start = boundaries[unit], stop = boundaries[unit + 1]
            let previousComplete = start - first >= depth || (atHead && first == 0)
            let nextComplete = unit + 1 < boundaries.count - 1 || atEnd
            guard previousComplete && nextComplete else { continue }
            for i in start..<stop {
                var sample = raw[i]
                let ordinal = i - first - depth
                let dts = decodeTime(at: ordinal)
                guard dts <= sample.pts - delay + 0.000_001 else {
                    throw MKVProviderError.unsupported("MPEG-2 picture ordering exceeds declared reorder depth")
                }
                if sample.duration == nil {
                    let presentationIndex = presentationPositions[sample.pts]!
                    if presentationIndex + 1 < slots.count {
                        sample.duration = slots[presentationIndex + 1] - sample.pts
                    } else if atEnd {
                        sample.duration = initialStep
                    } else { continue }
                }
                sample.pts -= delay
                sample.dts = dts
                sample.nextDecodeOffset = i + 1 < raw.count ? raw[i + 1].offset : nil
                sample.nextDecodeTimestamp = i + 1 < raw.count ? decodeTime(at: ordinal + 1) : nil
                sample.hasCanonicalTiming = true
                result.append(sample)
            }
        }
        return result
    }

    /// Container sync marks partition timing units, not codec independence; open-GOP leading pictures stay in their coded-order unit.
    /// Verified cadence keeps the nominal clock; irregular units use actual presentation slots and up to `depth` preceding slots
    /// across complete units. Publication requires a successor or EOF.
    private static func resolveVideoTimingUnits(samples raw: [MKVSampleModel], model: MKVTrackModel, atEnd: Bool, atHead: Bool, depth: Int, classifySync: Bool) throws -> [MKVSampleModel] {
        let nominalStep = model.frameDuration.flatMap { $0 > 0 ? Double($0) / 1_000_000_000 : nil }
        let tolerance = nominalStep.map { min(0.001_001, $0 / 4) } ?? 0 // Allow common 1 ms timestamp quantization.
        let anchors = raw.indices.filter { raw[$0].keyframe }
        guard !anchors.isEmpty else { return [] }
        var boundaries = anchors
        if atEnd { boundaries.append(raw.count) }
        guard boundaries.count > 1 else { return [] }
        let units: [[Double]] = (0..<(boundaries.count - 1)).map { unit in
            raw[boundaries[unit]..<boundaries[unit + 1]].map(\.pts).sorted()
        }
        let constant = units.enumerated().map { unit, slots in
            guard let step = nominalStep else { return false }
            let start = boundaries[unit], end = boundaries[unit + 1]
            return slots.enumerated().allSatisfy { position, time in
                time.isFinite && abs(time - (slots[0] + Double(position) * step)) <= tolerance
            } && raw[start..<end].allSatisfy { sample in
                let duration = sample.duration ?? step
                return duration.isFinite && duration > 0 && abs(duration - step) <= tolerance
            }
        }
        let provenHead = atHead && boundaries[0] == 0
        let secondSlot = units[0].dropFirst().first ?? units.dropFirst().first?.first
        let headStep = nominalStep ?? secondSlot.map { $0 - units[0][0] } ?? raw[boundaries[0]].duration
        let delay = model.codecDelay ?? 0
        var resolved: [MKVSampleModel] = []
        var previousDecodeTime: Double?
        var precedingSlots: [Double] = []
        for unit in units.indices {
            let start = boundaries[unit], end = boundaries[unit + 1]
            let pts = units[unit]
            guard pts.allSatisfy(\.isFinite), zip(pts, pts.dropFirst()).allSatisfy({ $0 < $1 }) else {
                throw MKVProviderError.unsupported("Presentation slots are non-finite or overlap inside timing unit")
            }
            // Non-cadence units use actual presentation slots; the clock is local to this complete unit
            // and its complete predecessor, never dependent on whichever pages are resident.
            if unit > 0, !constant[unit] || !constant[unit - 1] {
                guard units[unit - 1].last! < pts[0] else {
                    throw MKVProviderError.unsupported("Irregular presentation ranges overlap across timing units")
                }
            }
            let predecessorResolved = (constant[unit] ? unit > 0 : precedingSlots.count >= depth) || provenHead
            let successorResolved = unit + 1 < units.count || atEnd
            let publishUnit = predecessorResolved && successorResolved
            let positions = publishUnit && nominalStep == nil
                ? Dictionary(uniqueKeysWithValues: pts.enumerated().map { ($0.element, $0.offset) }) : [:]
            for i in start..<end {
                // Clock selection uses the same lookahead even when another page contains only explicit-duration samples.
                guard nominalStep != nil || atEnd || i + depth < raw.count else { break }
                var sample = raw[i]
                let ordinal = i - start - depth
                let dts: Double
                if nominalStep == nil, let explicit = explicitVideoDecodeTime(samples: raw, index: i, delay: delay, depth: depth) {
                    dts = explicit
                } else if constant[unit], let step = nominalStep {
                    dts = pts[0] + Double(ordinal) * step - tolerance - delay
                } else if ordinal >= 0 {
                    dts = pts[ordinal] - tolerance - delay
                } else if precedingSlots.count + ordinal >= 0 {
                    dts = precedingSlots[precedingSlots.count + ordinal] - tolerance - delay
                } else if provenHead {
                    guard let headStep, headStep.isFinite, headStep > 0 else {
                        if publishUnit {
                            throw MKVProviderError.unsupported("Video decode clock has no initial presentation interval")
                        }
                        continue
                    }
                    dts = units[0][0] + Double(precedingSlots.count + ordinal) * headStep - tolerance - delay
                } else {
                    // The missing predecessor is needed only by these private edge records; none from this unit is publishable.
                    continue
                }
                sample.pts -= delay
                sample.dts = dts
                guard dts.isFinite, dts <= sample.pts + 0.000_001 else {
                    throw MKVProviderError.unsupported("Picture ordering exceeds declared reorder depth: codec=\(model.codec) depth=\(depth) sample=\(i) PTS=\(sample.pts) DTS=\(String(describing: sample.dts))")
                }
                if let previous = previousDecodeTime, dts <= previous {
                    throw MKVProviderError.unsupported("Neighboring timing units have incompatible decode clocks")
                }
                previousDecodeTime = dts
                if let previous = resolved.indices.last, resolved[previous].nextDecodeOffset == sample.offset {
                    resolved[previous].nextDecodeTimestamp = sample.dts
                }
                guard publishUnit, nominalStep != nil || atEnd || i + depth + 1 < raw.count else { continue }
                if classifySync, sample.keyframe {
                    sample.hasLeadingPictures = hasLeadingPictures(after: i, in: raw, depth: depth)
                }
                if sample.duration == nil {
                    sample.duration = nominalStep
                    if let position = positions[raw[i].pts] {
                        if position + 1 < pts.count {
                            sample.duration = pts[position + 1] - pts[position]
                        } else if unit + 1 < units.count {
                            sample.duration = units[unit + 1][0] - pts[position]
                        } else if let previous = pts.dropLast().last ?? precedingSlots.last {
                            // EOF has no next slot; use the local preceding interval so duration agrees across independently reconstructed pages.
                            sample.duration = pts[position] - previous
                        }
                    }
                }
                guard let duration = sample.duration, duration.isFinite, duration > 0 else {
                    throw MKVProviderError.unsupported("Video duration is unresolved in timing unit")
                }
                sample.nextDecodeOffset = i + 1 < raw.count ? raw[i + 1].offset : nil
                sample.hasCanonicalTiming = true
                resolved.append(sample)
            }
            precedingSlots = Array((precedingSlots + pts).suffix(depth))
        }
        return resolved
    }

}
