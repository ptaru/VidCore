import Foundation
import OSLog
import MediaReaderCore

final class EBMLIndexProvider: @unchecked Sendable {
    @TaskLocal
    private static var activeContext: IndexingContext?

    private let enableParallelClusterParse = true
    private let maxParallelClusterWorkers: Int
    private let streamingClusterBufferSize: Int
    private let probeBudget: MKVProbeBudgetPolicy
    private let limiterHitHandler: (@Sendable (ProbeLimiterHit, String) -> Void)?
    // MARK: - EBML IDs
    private enum ID: Int64 {
        case segment = 0x18538067
        case seekHead = 0x114D9B74
        case seek = 0x4DBB
        case seekID = 0x53AB
        case seekPosition = 0x53AC
        case info = 0x1549A966
        case timecodeScale = 0x2AD7B1
        case duration = 0x4489
        case tracks = 0x1654AE6B
        case cues = 0x1C53BB6B
        case cluster = 0x1F43B675
    }

    // MARK: - State
    private var timecodeScale: UInt64 = 1_000_000
    private var durationSeconds: Double = 0
    private var segmentOffset: Int64 = 0
    /// Known-size Segment payload end (nil if unknown); scans starting inside need it to avoid parsing later
    /// bytes as top-level.
    private var segmentDataEnd: Int64?
    private var trackBuilders: [Int: TrackBuilder] = [:]
    private var cachedHeaderClusterDescriptors: [ClusterDescriptor] = []
    private var cachedCueIndex: CueIndex?
    private var cachedCueFileName: String?
    private var cachedCueFileLength: Int64 = 0
    private var cachedHeaderFileName: String?
    private var cachedHeaderFileLength: Int64 = 0
    private var hasReusableHeaderState = false
    private var clusterMetadataCache = EBMLClusterMetadataCache()
    private var cachedHeaderLastScanOffset: Int64 = 0
    private var cachedHeaderLastClusterIndex: Int = 0
    private var cachedFirstClusterElementOffset: Int64?

    init(
        probeBudget: MKVProbeBudgetPolicy = .default,
        limiterHitHandler: (@Sendable (ProbeLimiterHit, String) -> Void)? = nil
    ) {
        self.probeBudget = probeBudget
        self.limiterHitHandler = limiterHitHandler
        let cpuCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
        maxParallelClusterWorkers = min(12, cpuCount)
        streamingClusterBufferSize = 16 * 1024
        if MKVIndexingLog.detailed { MKVIndexingLog.readiness.info(
            "readiness probe budget policy packetProbeLimit=\(probeBudget.packetProbeLimit, privacy: .public) minProbeWindowMB=\(probeBudget.minProbeWindowBytes / (1024 * 1024), privacy: .public) maxProbeWindowMB=\(probeBudget.maxProbeWindowBytes / (1024 * 1024), privacy: .public) defaultProbeWindowMB=\(probeBudget.defaultProbeWindowBytes / (1024 * 1024), privacy: .public) hydrationCeilingMB=\(probeBudget.hydrationHardCeilingBytes / (1024 * 1024), privacy: .public)"
        ) }
    }

    private func finitePayloadSize(_ sizeVINT: (value: Int64, length: Int, rawID: Int64), context: String) throws -> Int {
        try EBMLSampleExecutionContext.finitePayloadSize(sizeVINT, context: context)
    }

    private func checkedInt(from raw: UInt64, context: String) throws -> Int {
        guard raw <= UInt64(Int.max) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return Int(raw)
    }

    private func checkedInt64(from raw: UInt64, context: String) throws -> Int64 {
        guard raw <= UInt64(Int64.max) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return Int64(raw)
    }

    private func checkedAddInt64(_ lhs: Int64, _ rhs: Int64, context: String) throws -> Int64 {
        let (value, overflowed) = lhs.addingReportingOverflow(rhs)
        guard !overflowed else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return value
    }

    private func resolvedElementDataEnd(
        dataOffset: Int64,
        sizeVINT: (value: Int64, length: Int, rawID: Int64),
        fileSize: Int64,
        parentLimit: Int64? = nil
    ) -> Int64 {
        let upperBound = min(fileSize, parentLimit ?? fileSize)
        if EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) {
            return upperBound
        }
        let remaining = max(0, upperBound - dataOffset)
        let clampedSize = min(max(0, sizeVINT.value), remaining)
        return dataOffset + clampedSize
    }

    private func notifyLimiterHit(_ hit: ProbeLimiterHit, context: String) {
        if MKVIndexingLog.detailed { MKVIndexingLog.readiness.debug(
            "readiness limiter hit type=\(hit.rawValue, privacy: .public) context=\(context, privacy: .public)"
        ) }
        limiterHitHandler?(hit, context)
    }

    private func resetState(preserveCueState: Bool = false) {
        timecodeScale = 1_000_000
        durationSeconds = 0
        segmentOffset = 0
        trackBuilders = [:]
        if !preserveCueState {
            cachedCueIndex = nil
            cachedCueFileName = nil
            cachedCueFileLength = 0
        }
        if !preserveCueState {
            // Preserved cue state belongs to the same file; its cue fast path skips the header scan that finds the Segment end.
            cachedFirstClusterElementOffset = nil
            segmentDataEnd = nil
        }
    }

    private func canReuseHeaderState(for byteSource: MKVByteSource) -> Bool {
        hasReusableHeaderState &&
            cachedHeaderFileName == byteSource.fileName &&
            cachedHeaderFileLength == byteSource.fileLength
    }

    private func canReuseCueState(for byteSource: MKVByteSource) -> Bool {
        cachedCueIndex != nil &&
            cachedCueFileName == byteSource.fileName &&
            cachedCueFileLength == byteSource.fileLength &&
            !trackBuilders.isEmpty
    }

    private func hasCachedCueState(for byteSource: MKVByteSource) -> Bool {
        cachedCueIndex != nil &&
            cachedCueFileName == byteSource.fileName &&
            cachedCueFileLength == byteSource.fileLength
    }

    private func withContext<T>(_ context: IndexingContext, operation: () async throws -> T) async throws -> T {
        try await Self.$activeContext.withValue(context) {
            try await operation()
        }
    }

    /// One awaited stage owns the reader/provider inputs at a time; captured context is restored on the
    /// dispatch worker.
    private func blockingWork<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let context = Self.activeContext
        return try await EBMLBlockingWorkerPool.shared.run(context: context, diagnosticsMode: MKVIndexingLog.mode) {
            try Self.$activeContext.withValue(context) { try operation() }
        }
    }

    private func checkCancelled() throws {
        try EBMLBlockingWorkerPool.checkCancellation()
        let context = Self.activeContext
        if let context {
            try context.checkCancellation()
        } else if Task.isCancelled {
            throw MKVProviderError.cancelled
        }
    }

    private func emitPhase(_ phase: IndexingPhase) {
        let context = Self.activeContext
        context?.emitPhase(phase)
    }

    // MARK: - Public API
    func loadHeaderIndex(
        byteSource: MKVByteSource,
        context: IndexingContext
    ) async throws -> MKVIndexSnapshot {
        try await withContext(context) {
            try await loadIndex(
                byteSource: byteSource,
                targetRange: nil,
                performVideoMetadataEnrichment: false,
                videoMetadataEnrichmentTrackIndices: nil
            )
        }
    }

    func loadRangeIndex(
        byteSource: MKVByteSource,
        range: Range<Int64>,
        context: IndexingContext,
        preferredSampleTrackIndex: Int? = nil,
        performVideoMetadataEnrichment: Bool = false,
        videoMetadataEnrichmentTrackIndices: Set<Int>? = nil
    ) async throws -> MKVIndexSnapshot {
        try await withContext(context) {
            try await loadIndex(
                byteSource: byteSource,
                targetRange: range,
                preferredSampleTrackIndex: preferredSampleTrackIndex,
                performVideoMetadataEnrichment: performVideoMetadataEnrichment,
                videoMetadataEnrichmentTrackIndices: videoMetadataEnrichmentTrackIndices
            )
        }
    }

    func exportReusableStructuralCueState(for byteSource: MKVByteSource) -> EBMLReusableStructuralCueState? {
        let sameFile = (
            (cachedHeaderFileName == byteSource.fileName && cachedHeaderFileLength == byteSource.fileLength) ||
            (cachedCueFileName == byteSource.fileName && cachedCueFileLength == byteSource.fileLength)
        )
        guard sameFile, !trackBuilders.isEmpty else { return nil }
        let clonedBuilders = trackBuilders.mapValues { $0.structuralClone() }
        return EBMLReusableStructuralCueState(
            clusterMetadataCache: clusterMetadataCache,
            fileName: byteSource.fileName,
            fileLength: byteSource.fileLength,
            timecodeScale: timecodeScale,
            durationSeconds: durationSeconds,
            segmentOffset: segmentOffset,
            segmentDataEnd: segmentDataEnd,
            trackBuilders: clonedBuilders,
            cachedHeaderClusterDescriptors: cachedHeaderClusterDescriptors,
            cachedHeaderLastScanOffset: cachedHeaderLastScanOffset,
            cachedHeaderLastClusterIndex: cachedHeaderLastClusterIndex,
            hasReusableHeaderState: hasReusableHeaderState,
            cachedCueIndex: cachedCueIndex,
            cachedFirstClusterElementOffset: cachedFirstClusterElementOffset
        )
    }

    func importReusableStructuralCueState(_ state: EBMLReusableStructuralCueState) {
        clusterMetadataCache = state.clusterMetadataCache
        timecodeScale = state.timecodeScale
        durationSeconds = state.durationSeconds
        segmentOffset = state.segmentOffset
        segmentDataEnd = state.segmentDataEnd
        trackBuilders = state.trackBuilders.mapValues { $0.structuralClone() }
        cachedHeaderClusterDescriptors = state.cachedHeaderClusterDescriptors
        cachedHeaderFileName = state.fileName
        cachedHeaderFileLength = state.fileLength
        hasReusableHeaderState = state.hasReusableHeaderState
        cachedHeaderLastScanOffset = state.cachedHeaderLastScanOffset
        cachedHeaderLastClusterIndex = state.cachedHeaderLastClusterIndex
        cachedCueIndex = state.cachedCueIndex
        cachedCueFileName = state.fileName
        cachedCueFileLength = state.fileLength
        cachedFirstClusterElementOffset = state.cachedFirstClusterElementOffset
    }

    private func loadIndex(
        byteSource: MKVByteSource,
        targetRange: Range<Int64>?,
        preferredSampleTrackIndex: Int? = nil,
        performVideoMetadataEnrichment: Bool,
        videoMetadataEnrichmentTrackIndices: Set<Int>?
    ) async throws -> MKVIndexSnapshot {
        let includeSamples = targetRange != nil
        let loadIndexStartedAt = MKVIndexingLog.diagnosticDate
        var topLevelScanMs = 0.0
        var cueSynthesisMs = 0.0
        var descriptorCollectionMs = 0.0
        var clusterParallelParseMs = 0.0
        var clusterForwardParseMs = 0.0
        var enrichmentMs = 0.0
        var finalAssemblyMs = 0.0
        var parsedDuringDiscovery = false
        var parsedCoverage: MKVParsedCoverage?

        if let context = Self.activeContext {
            MKVIndexingLog.emit(
                .readinessRequested(fileName: byteSource.fileName, intent: context.intent)
            )
        }
        MKVIndexingLog.emit(.structuralParseStarted(includeSamples: includeSamples))
        let reusingHeaderState = includeSamples && canReuseHeaderState(for: byteSource)
        let hasCachedCueState = hasCachedCueState(for: byteSource)
        let reusingCueState = includeSamples && !reusingHeaderState && canReuseCueState(for: byteSource)
        if !hasCachedCueState {
            if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug("cue.parse.start file=\(byteSource.fileName, privacy: .public)") }
        }
        if !reusingHeaderState && !reusingCueState {
            resetState(preserveCueState: hasCachedCueState)
        } else {
            for (_, builder) in trackBuilders {
                builder.samples.removeAll(keepingCapacity: true)
            }
        }
        var clusterDescriptors: [ClusterDescriptor] = reusingHeaderState ? cachedHeaderClusterDescriptors : []
        var cueIndex: CueIndex? = {
            if reusingHeaderState {
                return cachedCueIndex
            }
            if hasCachedCueState {
                return cachedCueIndex
            }
            return nil
        }()
        var firstClusterElementOffset: Int64? = {
            guard (reusingHeaderState || reusingCueState) else { return nil }
            return cachedFirstClusterElementOffset
        }()
        var allowParallelClusterParse = includeSamples && enableParallelClusterParse
        var headerStateReusable = true
        let selectedTrackNumbers: () -> Set<Int>? = { [unowned self] in
            guard includeSamples, targetRange != nil, let preferredSampleTrackIndex else { return nil }
            let selected = Set(self.trackBuilders.compactMap { trackNumber, builder in
                builder.index == preferredSampleTrackIndex ? trackNumber : nil
            })
            return selected.isEmpty ? nil : selected
        }
        let hasAuthoredCueIndex = cueIndex.map { !$0.isSynthetic } ?? false
        let canUseCachedCueRangeFastPath =
            includeSamples &&
            targetRange != nil &&
            (reusingCueState || reusingHeaderState) &&
            hasAuthoredCueIndex &&
            firstClusterElementOffset != nil &&
            !trackBuilders.isEmpty
        let canUseSyntheticClusterDescriptorFastPath =
            includeSamples &&
            targetRange != nil &&
            reusingHeaderState &&
            (cueIndex?.isSynthetic == true) &&
            !clusterDescriptors.isEmpty

        let topLevelScanStartedAt = MKVIndexingLog.diagnosticDate
        let discovery = try await discoverStructure(byteSource: byteSource, includeSamples: includeSamples,
            reusingHeaderState: reusingHeaderState, hasCachedCueState: hasCachedCueState,
            canUseCachedCueRangeFastPath: canUseCachedCueRangeFastPath,
            canUseSyntheticClusterDescriptorFastPath: canUseSyntheticClusterDescriptorFastPath,
            targetRange: targetRange, initialDescriptors: clusterDescriptors, initialCueIndex: cueIndex,
            initialFirstCluster: firstClusterElementOffset, selectedTrackNumbers: selectedTrackNumbers)
        clusterDescriptors = discovery.descriptors; cueIndex = discovery.cues
        firstClusterElementOffset = discovery.firstCluster
        allowParallelClusterParse = discovery.parallel; headerStateReusable = discovery.reusable
        let shouldBreakScan = discovery.stopped
        topLevelScanMs = MKVIndexingLog.diagnosticDate.timeIntervalSince(topLevelScanStartedAt) * 1000

        if cueIndex == nil,
           !includeSamples,
           let firstClusterElementOffset {
            if clusterDescriptors.count < 2 {
                let collected = try await collectAllClusterDescriptors(byteSource: byteSource)
                clusterDescriptors = collected.descriptors
                descriptorScanReachedEnd = collected.reachesEnd
            }
            if cachedFirstClusterElementOffset == nil {
                cachedFirstClusterElementOffset = firstClusterElementOffset
            }
            cachedHeaderClusterDescriptors = clusterDescriptors
            cachedHeaderFileName = byteSource.fileName
            cachedHeaderFileLength = byteSource.fileLength
        }

        if let cueIndex {
            cachedCueIndex = cueIndex
            cachedCueFileName = byteSource.fileName
            cachedCueFileLength = byteSource.fileLength
            MKVIndexingLog.emit(
                .cueSummary(
                    entries: cueIndex.cuePoints.count,
                    timeSpanSeconds: cueIndex.timeSpanSeconds,
                    trackCoverage: cueIndex.trackCoverage
                )
            )
        } else {
            if !clusterDescriptors.isEmpty {
                do {
                    let cueSynthesisStartedAt = MKVIndexingLog.diagnosticDate
                    if let synthesized = try await cuesParser.synthesizeCueIndexFromClusterDescriptors(
                        clusterDescriptors,
                        byteSource: byteSource
                    ) {
                        cueIndex = synthesized
                        cachedCueIndex = synthesized
                        cachedCueFileName = byteSource.fileName
                        cachedCueFileLength = byteSource.fileLength
                        if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                            "cue.synthetic.generated entries=\(synthesized.cuePoints.count, privacy: .public) clusters=\(synthesized.uniqueClusterOffsets.count, privacy: .public)"
                        ) }
                        MKVIndexingLog.emit(
                            .cueSummary(
                                entries: synthesized.cuePoints.count,
                                timeSpanSeconds: synthesized.timeSpanSeconds,
                                trackCoverage: synthesized.trackCoverage
                            )
                        )
                    }
                    cueSynthesisMs += MKVIndexingLog.diagnosticDate.timeIntervalSince(cueSynthesisStartedAt) * 1000
                } catch MKVProviderError.cancelled {
                    throw MKVProviderError.cancelled
                } catch {
                    MKVIndexingLog.cues.error(
                        "cue.synthetic.failed error=\(String(describing: error), privacy: .public)"
                    )
                }
            }
        }

        if cueIndex == nil {
            MKVIndexingLog.emit(.cueSummary(entries: 0, timeSpanSeconds: 0, trackCoverage: 0))
            MKVIndexingLog.emit(.cueFallback(reason: "cue.missing"))
        }

        if includeSamples, allowParallelClusterParse {
            if cueIndex?.isSynthetic == false, cueIndex != nil, shouldBreakScan {
                let descriptorCollectionStartedAt = MKVIndexingLog.diagnosticDate
                let scanStart: Int64
                var scanStop = targetRange?.upperBound
                do {
                    let offsets: [Int64] = {
                        if let selected = selectedTrackNumbers(), selected.count == 1, let trackNumber = selected.first,
                           let trackOffsets = cueIndex?.clusterOffsetsByTrackNumber[trackNumber], !trackOffsets.isEmpty {
                            return trackOffsets
                        }
                        return cueIndex?.uniqueClusterOffsets ?? []
                    }()
                    let target = targetRange?.lowerBound ?? 0
                    var lower = 0, upper = offsets.count
                    while lower < upper {
                        let mid = (lower + upper) / 2
                        if offsets[mid] <= target { lower = mid + 1 } else { upper = mid }
                    }
                    // Keep one predecessor unit and two closing cue boundaries.
                    scanStart = lower == 0 ? (firstClusterElementOffset ?? 0) : offsets[max(0, lower - 2)]
                    if lower < offsets.count {
                        let closingCue = offsets[min(lower + 1, offsets.count - 1)]
                        let closingProbeEnd = closingCue < byteSource.fileLength ? closingCue + 1 : byteSource.fileLength
                        scanStop = max(scanStop ?? 0, closingProbeEnd)
                    }
                }
                let stop = scanStop
                let collected: (descriptors: [ClusterDescriptor], reachesEnd: Bool)
                if canUseCachedCueRangeFastPath && (!reusingHeaderState || cachedHeaderLastClusterIndex == 0) {
                    // Consume each cluster before discovering the next; a descriptor-only pass would seek
                    // ahead then return to the first payload.
                    collected = try await parseCanonicalClustersForward(byteSource: byteSource,
                        startOffset: scanStart, stopAfter: stop, selectedTrackNumbers: selectedTrackNumbers())
                    parsedDuringDiscovery = true
                } else {
                    collected = try await collectAllClusterDescriptors(byteSource: byteSource, startOffset: scanStart, stopAfter: stop)
                }
                clusterDescriptors = collected.descriptors
                descriptorScanReachedEnd = collected.reachesEnd
                let collectionMs = MKVIndexingLog.diagnosticDate.timeIntervalSince(descriptorCollectionStartedAt) * 1000
                if parsedDuringDiscovery { clusterForwardParseMs += collectionMs }
                else { descriptorCollectionMs += collectionMs }
            }

            let parseableDescriptors: [ClusterDescriptor]
            if !clusterDescriptors.isEmpty {
                let descriptorBase: [ClusterDescriptor]
                if reusingHeaderState {
                    let startIndex = min(cachedHeaderLastClusterIndex, clusterDescriptors.count)
                    descriptorBase = Array(clusterDescriptors[startIndex...])
                } else {
                    descriptorBase = clusterDescriptors
                }
                if canUseCachedCueRangeFastPath {
                    // The preceding cue cluster supplies the timing unit's anchor.
                    parseableDescriptors = descriptorBase
                } else if let targetRange {
                    parseableDescriptors = descriptorBase.filter { descriptor in
                        let start = descriptor.elementOffset
                        let end = descriptor.elementOffset + descriptor.totalElementSize
                        return Self.rangesOverlap(
                            lhsStart: start,
                            lhsEnd: end,
                            rhsStart: targetRange.lowerBound,
                            rhsEnd: targetRange.upperBound
                        )
                    }
                } else {
                    parseableDescriptors = descriptorBase
                }
                if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                    "mode.indexing.selected mode=\("cluster-scan", privacy: .public) clusterCount=\(parseableDescriptors.count, privacy: .public) cuesPresent=\(cueIndex != nil, privacy: .public) targetRange=\(String(describing: targetRange), privacy: .public)"
                ) }
            } else {
                parseableDescriptors = []
            }

            if let first = parseableDescriptors.first, let last = parseableDescriptors.last {
                let head = first.elementOffset == firstClusterElementOffset
                let tail = (descriptorScanReachedEnd || canUseSyntheticClusterDescriptorFastPath) && last.elementOffset == clusterDescriptors.last?.elementOffset
                parsedCoverage = MKVParsedCoverage(
                    range: (head ? 0 : first.elementOffset)..<(tail ? byteSource.fileLength : last.elementOffset + last.totalElementSize),
                    reachesTrackHead: head, reachesTrackTail: tail
                )
            }
            if !parseableDescriptors.isEmpty && !parsedDuringDiscovery {
                let clusterParseStartedAt = MKVIndexingLog.diagnosticDate
                try await parseClustersInParallel(
                    descriptors: parseableDescriptors,
                    byteSource: byteSource,
                    selectedTrackNumbers: selectedTrackNumbers()
                )
                clusterParallelParseMs += MKVIndexingLog.diagnosticDate.timeIntervalSince(clusterParseStartedAt) * 1000
            }
        }

        if !includeSamples {
            cachedHeaderClusterDescriptors = clusterDescriptors
            cachedHeaderFileName = byteSource.fileName
            cachedHeaderFileLength = byteSource.fileLength
            hasReusableHeaderState = headerStateReusable
            emitPhase(.headerParsed)
        }

        if let firstClusterElementOffset {
            cachedFirstClusterElementOffset = firstClusterElementOffset
        }

        if includeSamples {
            emitPhase(.readyForPlayback)
            MKVIndexingLog.emit(.firstFrameReady(source: "cluster-probe"))
            if performVideoMetadataEnrichment {
                let enrichmentStartedAt = MKVIndexingLog.diagnosticDate
                let metadataResolver = BitstreamVideoMetadataResolver(packetScanLimit: probeBudget.packetProbeLimit)
                for (_, builder) in trackBuilders {
                    guard builder.type == .video else { continue }
                    if let videoMetadataEnrichmentTrackIndices,
                       !videoMetadataEnrichmentTrackIndices.contains(builder.index) {
                        continue
                    }
                    if reusingHeaderState, builder.videoMetadata != nil {
                        continue
                    }
                    if !metadataResolver.supports(codecID: builder.codec) {
                        if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                            "ondemand.hydration.skipped-unsupported track=\(builder.index, privacy: .public) codec=\(builder.codec, privacy: .public)"
                        ) }
                        continue
                    }
                    do {
                        let codec = builder.codec, privateData = builder.extradata
                        let samples = builder.samples, fallback = builder.containerVideoMetadata
                        let resolved = try await metadataResolver.resolve(codecID: codec, codecPrivate: privateData,
                            strippedHeader: builder.strippedHeader,
                            samples: samples, byteSource: byteSource, containerFallback: fallback, context: Self.activeContext)
                        builder.videoMetadata = resolved.metadata
                        builder.effectiveExtradata = resolved.hydratedCodecPrivate
                        builder.codecConfigSource = resolved.parameterSetSource
                        builder.updateDimensionsFromBitstream()
                        if let limiterHit = resolved.limiterHit {
                            notifyLimiterHit(limiterHit, context: "include-samples.track=\(builder.index)")
                        }
                    } catch {
                        if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                            "ondemand.hydration.partial-failure track=\(builder.index, privacy: .public) codec=\(builder.codec, privacy: .public)"
                        ) }
                        continue
                    }
                }
                enrichmentMs += MKVIndexingLog.diagnosticDate.timeIntervalSince(enrichmentStartedAt) * 1000
            } else {
                if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                    "ondemand.enrichment.deferred targetRange=\(String(describing: targetRange), privacy: .public)"
                ) }
            }
        }

        try checkCancelled()
        let finalAssemblyStartedAt = MKVIndexingLog.diagnosticDate
        let finalTracks = trackBuilders.values.map { $0.build() }.sorted { $0.index < $1.index }
        let cueSeekPoints: [MKVCueSeekPoint]
        if includeSamples, targetRange != nil {
            cueSeekPoints = []
        } else {
            cueSeekPoints = exportedCueSeekPoints(from: cueIndex)
        }
        finalAssemblyMs = MKVIndexingLog.diagnosticDate.timeIntervalSince(finalAssemblyStartedAt) * 1000

        if targetRange != nil {
            let totalMs = MKVIndexingLog.diagnosticDate.timeIntervalSince(loadIndexStartedAt) * 1000
            if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug("range.probe.pipeline totalMs=\(totalMs) scanMs=\(topLevelScanMs) cueSynthesisMs=\(cueSynthesisMs) descriptorCollectionMs=\(descriptorCollectionMs) clusterParallelParseMs=\(clusterParallelParseMs) clusterForwardParseMs=\(clusterForwardParseMs) enrichmentMs=\(enrichmentMs) finalAssemblyMs=\(finalAssemblyMs)") }
        }

        MKVIndexingLog.emit(
            .structuralParseCompleted(
                durationSeconds: durationSeconds,
                trackCount: finalTracks.count
            )
        )
        emitPhase(.complete)
        return MKVIndexSnapshot(
            fileName: byteSource.fileName,
            containerMetadata: MKVContainerMetadata(formatLongName: "Matroska (Native EBML)", durationSeconds: durationSeconds),
            tracks: finalTracks,
            cueSeekPoints: cueSeekPoints,
            parsedCoverage: parsedCoverage
        )
    }

    private struct StructuralDiscovery {
        let descriptors: [ClusterDescriptor]
        let cues: CueIndex?
        let firstCluster: Int64?
        let parallel: Bool
        let reusable: Bool
        let stopped: Bool
    }

    private func discoverStructure(byteSource: MKVByteSource, includeSamples: Bool,
        reusingHeaderState: Bool, hasCachedCueState: Bool, canUseCachedCueRangeFastPath: Bool,
        canUseSyntheticClusterDescriptorFastPath: Bool, targetRange: Range<Int64>?,
        initialDescriptors: [ClusterDescriptor], initialCueIndex: CueIndex?, initialFirstCluster: Int64?,
        selectedTrackNumbers: () -> Set<Int>?) async throws -> StructuralDiscovery {
        var clusterDescriptors = initialDescriptors, cueIndex = initialCueIndex
        var firstClusterElementOffset = initialFirstCluster
        var allowParallelClusterParse = includeSamples && enableParallelClusterParse
        var headerStateReusable = true
        var cuesSeekPosition: Int64?
        nonisolated(unsafe) var reader = EBMLReader(byteSource: byteSource)
        if reusingHeaderState, cachedHeaderLastScanOffset > 0 {
            reader.seek(to: cachedHeaderLastScanOffset)
        }

        var shouldBreakScan = canUseCachedCueRangeFastPath || canUseSyntheticClusterDescriptorFastPath
        // A resumed header scan starts after the Segment header.
        var segmentEndLimit: Int64? = segmentDataEnd
        if canUseCachedCueRangeFastPath {
            if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                "cue.range.fastpath.enabled file=\(byteSource.fileName, privacy: .public) targetRange=\(String(describing: targetRange), privacy: .public)"
            ) }
        } else if canUseSyntheticClusterDescriptorFastPath {
            if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                "cue.synthetic.descriptor-fastpath.enabled file=\(byteSource.fileName, privacy: .public) targetRange=\(String(describing: targetRange), privacy: .public)"
            ) }
        } else {
            while reader.offset < (segmentEndLimit ?? reader.fileSize) && !shouldBreakScan {
                try checkCancelled()

                let (idVINT, sizeVINT) = try await blockingWork {
                    (try reader.readVINT(), try reader.readVINT())
                }
                let isUnknownSize = EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length)
                let activeLimit = segmentEndLimit ?? reader.fileSize
                if idVINT.rawID != ID.segment.rawValue {
                    try validateFiniteElementBounds(
                        dataOffset: reader.offset,
                        sizeVINT: sizeVINT,
                        limit: activeLimit,
                        context: "Top-level element"
                    )
                }
                let dataEnd = resolvedElementDataEnd(
                    dataOffset: reader.offset,
                    sizeVINT: sizeVINT,
                    fileSize: reader.fileSize,
                    parentLimit: activeLimit
                )

                switch idVINT.rawID {
                case ID.segment.rawValue:
                    segmentOffset = reader.offset
                    if isUnknownSize {
                        segmentEndLimit = nil
                    } else {
                        try validateFiniteElementBounds(
                            dataOffset: reader.offset,
                            sizeVINT: sizeVINT,
                            limit: reader.fileSize,
                            context: "Segment"
                        )
                        segmentEndLimit = dataEnd
                    }
                    segmentDataEnd = segmentEndLimit
                    if let cuesSeekPosition, cueIndex == nil {
                        do {
                            if let resolved = try await loadCueIndexFromSeekPosition(
                                cuesSeekPosition,
                                byteSource: byteSource
                            ) {
                                cueIndex = resolved
                            }
                        } catch {
                            MKVIndexingLog.emit(.cueFallback(reason: "cue.seekhead.parse.failed"))
                        }
                    }
                    continue
                case ID.seekHead.rawValue:
                    cuesSeekPosition = try await blockingWork { [self] in try parseSeekHead(reader: &reader, limit: dataEnd) }
                    if let cuesSeekPosition, cueIndex == nil {
                        do {
                            if let resolved = try await loadCueIndexFromSeekPosition(
                                cuesSeekPosition,
                                byteSource: byteSource
                            ) {
                                cueIndex = resolved
                            }
                        } catch {
                            MKVIndexingLog.emit(.cueFallback(reason: "cue.seekhead.parse.failed"))
                        }
                    }
                case ID.info.rawValue:
                    let initialScale = timecodeScale, initialDuration = durationSeconds
                    let info = try await blockingWork { [self] in
                        try parseInfo(reader: &reader, limit: dataEnd, initialScale: initialScale, initialDuration: initialDuration)
                    }
                    timecodeScale = info.scale; durationSeconds = info.duration
                case ID.tracks.rawValue:
                    let payloadSize = try finitePayloadSize(sizeVINT, context: "Tracks")
                    let tracksData = try await blockingWork { try reader.read(size: payloadSize) }
                    try parseTracksPayload(tracksData)
                    emitPhase(.tracksParsed)
                case ID.cues.rawValue:
                    if hasCachedCueState, cueIndex != nil {
                        if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                            "cue.parse.reuse file=\(byteSource.fileName, privacy: .public)"
                        ) }
                        reader.seek(to: dataEnd)
                        continue
                    }
                    let payloadSize = try finitePayloadSize(sizeVINT, context: "Cues")
                    let cuesData = try await blockingWork { try reader.read(size: payloadSize) }
                    do {
                        cueIndex = try cuesParser.parseCuesPayload(cuesData)
                    } catch {
                        MKVIndexingLog.emit(.cueFallback(reason: "cue.inline.parse.failed"))
                    }
                case ID.cluster.rawValue:
                    try await probePacketLayouts(clusterDataStart: reader.offset,
                        end: isUnknownSize ? segmentEndLimit : dataEnd, byteSource: byteSource)
                    if firstClusterElementOffset == nil {
                        firstClusterElementOffset = reader.offset - Int64(sizeVINT.length) - Int64(idVINT.length)
                    }
                    let clusterElementOffset = reader.offset - Int64(sizeVINT.length) - Int64(idVINT.length)
                    if isUnknownSize {
                        if MKVIndexingLog.detailed { MKVIndexingLog.cues.debug(
                            "cluster.unknown-size.detected offset=\(reader.offset, privacy: .public)"
                        ) }
                        let clusterStart = reader.offset
                        let clusterEnd: Int64
                        if includeSamples {
                            let filteredTrackInfoByTrackNumber = makeTrackInfoByTrackNumber(
                                selectedTrackNumbers: selectedTrackNumbers()
                            )
                            let execution = sampleExecutionContext(trackInfo: filteredTrackInfoByTrackNumber)
                            var records: [Int: [MKVSampleModel]] = [:]
                            let end = try await EBMLClusterExecutor(execution: execution).parseUnknownSizedClusterStreaming(
                                clusterDataStart: clusterStart, byteSource: byteSource, parentEnd: segmentEndLimit) { track, sample in
                                    records[track, default: []].append(sample)
                                }
                            let parsed = (end, records)
                            clusterEnd = parsed.0
                            for (track, samples) in parsed.1 { trackBuilders[track]?.samples.append(contentsOf: samples) }
                            allowParallelClusterParse = false
                        } else {
                            clusterEnd = try await scanUnknownSizedClusterEnd(clusterDataStart: clusterStart,
                                byteSource: byteSource, parentEnd: segmentEndLimit)
                            // Header-only indexing should not cache unknown-sized cluster descriptors for later parallel reuse.
                            headerStateReusable = false
                        }
                        let clusterSize = max(0, clusterEnd - clusterStart)
                        if clusterSize <= Int64(Int.max) {
                            clusterDescriptors.append(
                                ClusterDescriptor(
                                    elementOffset: clusterElementOffset,
                                    payloadOffset: clusterStart,
                                    payloadSize: Int(clusterSize)
                                )
                            )
                        }
                        reader.seek(to: clusterEnd)
                        if !includeSamples {
                            cachedHeaderLastScanOffset = reader.offset
                            cachedHeaderLastClusterIndex = 0
                            shouldBreakScan = true
                        }
                    } else {
                        let payloadSize = try finitePayloadSize(sizeVINT, context: "Cluster")
                        let descriptor = ClusterDescriptor(
                            elementOffset: clusterElementOffset,
                            payloadOffset: reader.offset,
                            payloadSize: payloadSize
                        )
                        clusterDescriptors.append(descriptor)
                        if includeSamples,
                           cueIndex?.isSynthetic == false,
                           cueIndex != nil,
                           !trackBuilders.isEmpty,
                           allowParallelClusterParse {
                            reader.seek(to: dataEnd)
                            shouldBreakScan = true
                            continue
                        }
                        if !includeSamples {
                            reader.seek(to: dataEnd)
                            cachedHeaderLastScanOffset = reader.offset
                            cachedHeaderLastClusterIndex = 0
                            shouldBreakScan = true
                        } else if allowParallelClusterParse {
                            reader.seek(to: dataEnd)
                        } else {
                            try await parseClusterFast(
                                reader: reader,
                                size: payloadSize,
                                selectedTrackNumbers: selectedTrackNumbers()
                            )
                        }
                    }
                default:
                    reader.seek(to: dataEnd)
                }
            }
        }
        return StructuralDiscovery(descriptors: clusterDescriptors, cues: cueIndex,
            firstCluster: firstClusterElementOffset, parallel: allowParallelClusterParse,
            reusable: headerStateReusable, stopped: shouldBreakScan)
    }

    private func exportedCueSeekPoints(from cueIndex: CueIndex?) -> [MKVCueSeekPoint] {
        guard let cueIndex else { return [] }
        struct Key: Hashable {
            let trackIndex: Int?
            let clusterOffset: Int64
        }
        var earliestByKey: [Key: Double] = [:]
        earliestByKey.reserveCapacity(cueIndex.cuePoints.count)
        for cue in cueIndex.cuePoints {
            let timeSeconds = Double(cue.cueTime) * Double(timecodeScale) / 1_000_000_000.0
            var matchedTrack = false
            for pos in cue.trackPositions {
                guard let builder = trackBuilders[pos.trackNumber] else { continue }
                matchedTrack = true
                let key = Key(trackIndex: builder.index, clusterOffset: pos.clusterOffsetAbsolute)
                if let existing = earliestByKey[key] {
                    if timeSeconds < existing { earliestByKey[key] = timeSeconds }
                } else {
                    earliestByKey[key] = timeSeconds
                }
            }
            if !matchedTrack, let clusterOffset = cue.trackPositions.map(\.clusterOffsetAbsolute).min() {
                let key = Key(trackIndex: nil, clusterOffset: clusterOffset)
                if let existing = earliestByKey[key] {
                    if timeSeconds < existing { earliestByKey[key] = timeSeconds }
                } else {
                    earliestByKey[key] = timeSeconds
                }
            }
        }
        var points = earliestByKey.map { key, timeSeconds in
            MKVCueSeekPoint(timeSeconds: timeSeconds, clusterOffset: key.clusterOffset, trackIndex: key.trackIndex)
        }
        points.sort { lhs, rhs in
            if lhs.timeSeconds == rhs.timeSeconds {
                return lhs.clusterOffset < rhs.clusterOffset
            }
            return lhs.timeSeconds < rhs.timeSeconds
        }
        return points
    }

    private static func rangesOverlap(
        lhsStart: Int64,
        lhsEnd: Int64,
        rhsStart: Int64,
        rhsEnd: Int64
    ) -> Bool {
        lhsStart < rhsEnd && rhsStart < lhsEnd
    }

    private func makeTrackInfoByTrackNumber(
        selectedTrackNumbers: Set<Int>? = nil
    ) -> [Int: EBMLClusterTrackInfo] {
        var result: [Int: EBMLClusterTrackInfo] = [:]
        result.reserveCapacity(trackBuilders.count)
        for (trackNumber, builder) in trackBuilders {
            if let selectedTrackNumbers, !selectedTrackNumbers.contains(trackNumber) {
                continue
            }
            let isAAC = builder.codec.uppercased().contains("AAC")
            let aacConfig = isAAC ? builder.extradata.flatMap(AACAudioSpecificConfigParser.parse) : nil
            let alacConfig = builder.codec == "A_ALAC" ? builder.extradata.flatMap(MKVAudioFormatPolicy.alacConfiguration) : nil
            result[trackNumber] = EBMLClusterTrackInfo(
                type: builder.type,
                isAAC: isAAC,
                frameDuration: aacConfig == nil ? builder.frameDuration : nil,
                sampleRate: aacConfig?.sampleRate ?? builder.sampleRate,
                samplesPerFrame: aacConfig?.coreSamplesPerFrame ?? builder.samplesPerFrame,
                codec: builder.codec,
                strippedHeader: builder.strippedHeader,
                alacFrameLength: alacConfig?.frameLength,
                flacBlockSize: builder.codec == "A_FLAC"
                    ? builder.extradata.flatMap(MKVAudioFormatPolicy.flacFixedBlockSize) : nil,
                pcmFrameBytes: builder.pcmFrameBytes,
                packetGrid: alacConfig?.frameLength ?? builder.packetLayout.flatMap { $0.pcmFrames > 0 ? $0.pcmFrames : nil },
                packetOrigin: builder.packetLayout?.origin ?? 0
            )
        }
        return result
    }

    /// Probes the PCM/ALAC packet grid once from the first cluster before publication, so every page uses the
    /// same grid.
    private func probePacketLayouts(clusterDataStart: Int64, end: Int64?, byteSource: MKVByteSource) async throws {
        let numbers = Set(trackBuilders.filter {
            $0.value.packetLayout == nil && ($0.value.codec == "A_ALAC" || $0.value.pcmFrameBytes != nil)
        }.keys)
        guard !numbers.isEmpty else { return }
        let execution = sampleExecutionContext(trackInfo: makeTrackInfoByTrackNumber(selectedTrackNumbers: numbers))
        var samples: [Int: [MKVSampleModel]] = [:]
        _ = try await EBMLClusterExecutor(execution: execution).parseUnknownSizedClusterStreaming(
            clusterDataStart: clusterDataStart, byteSource: byteSource, parentEnd: end) { track, sample in
                if numbers.contains(track), samples[track, default: []].count < 9 { samples[track, default: []].append(sample) }
            }
        for number in numbers {
            guard let builder = trackBuilders[number] else { continue }
            // The last packet seen may be the track's short one.
            let leading = (samples[number] ?? []).dropLast()
            let stored = builder.strippedHeader?.count ?? 0
            var frames = 0
            if let bytes = builder.pcmFrameBytes, let first = leading.first?.size,
               leading.allSatisfy({ $0.size == first }), (first + stored) % bytes == 0 {
                frames = (first + stored) / bytes
            }
            builder.packetLayout = .init(origin: samples[number]?.first?.pts ?? 0, pcmFrames: frames)
        }
    }

    private func parseClusterFast(
        reader: EBMLReader,
        size: Int,
        selectedTrackNumbers: Set<Int>? = nil
    ) async throws {
        let execution = sampleExecutionContext(trackInfo: makeTrackInfoByTrackNumber(selectedTrackNumbers: nil))
        var records: [Int: [MKVSampleModel]] = [:]
        try await EBMLClusterExecutor(execution: execution).parseBufferedCluster(reader: reader, size: size) { track, sample in
            records[track, default: []].append(sample)
        }
        for (track, samples) in records { trackBuilders[track]?.samples.append(contentsOf: samples) }
    }

    private func workerIndexingContext(parallel: Bool) -> IndexingContext? {
        guard parallel, let context = Self.activeContext else { return Self.activeContext }
        return IndexingContext(
            intent: context.intent,
            cancellationToken: context.cancellationToken,
            operationID: context.operationID,
            workPriority: context.workPriority,
            reconstructionCheckpoint: {}
        )
    }

    private func sampleExecutionContext(
        trackInfo: [Int: EBMLClusterTrackInfo]
    ) -> EBMLSampleExecutionContext {
        sampleExecutionContext(trackInfo: trackInfo, indexingContext: Self.activeContext)
    }

    private func sampleExecutionContext(
        trackInfo: [Int: EBMLClusterTrackInfo],
        indexingContext: IndexingContext?
    ) -> EBMLSampleExecutionContext {
        EBMLSampleExecutionContext(timecodeScale: timecodeScale, trackInfo: trackInfo,
            streamingBufferSize: streamingClusterBufferSize, indexingContext: indexingContext,
            clusterMetadataCache: clusterMetadataCache)
    }

    private func parseClustersInParallel(
        descriptors: [ClusterDescriptor],
        byteSource: MKVByteSource,
        selectedTrackNumbers: Set<Int>? = nil
    ) async throws {
        guard !descriptors.isEmpty else { return }

        let canonical: Bool
        if case .canonicalRangeProbe = Self.activeContext?.intent { canonical = true } else { canonical = false }
        let workerCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount,
                                     canonical ? min(4, maxParallelClusterWorkers) : maxParallelClusterWorkers, descriptors.count))
        MKVIndexingLog.emit(
            .parallelClusterParseStarted(clusterCount: descriptors.count, workerCount: workerCount)
        )

        let trackInfoByTrackNumber = makeTrackInfoByTrackNumber(selectedTrackNumbers: nil)
        let execution = sampleExecutionContext(
            trackInfo: trackInfoByTrackNumber,
            indexingContext: workerIndexingContext(parallel: workerCount > 1)
        )

        var nextToSchedule = 0
        var completed: [Int: [Int: [MKVSampleModel]]] = [:]
        var nextToMerge = 0
        var firstParseError: Error?

        await withTaskGroup(
            of: (Int, ClusterDescriptor, Result<[Int: [MKVSampleModel]], Error>).self
        ) { group in
            let initialCount = min(workerCount, descriptors.count)
            for _ in 0..<initialCount {
                do {
                    try checkCancelled()
                } catch {
                    return
                }
                let index = nextToSchedule
                let descriptor = descriptors[index]
                nextToSchedule += 1
                group.addTask { [self] in
                    do {
                        try checkCancelled()
                        let parsed = try await EBMLClusterExecutor(execution: execution).parseClusterDescriptor(
                            descriptor,
                            byteSource: byteSource
                        )
                        return (index, descriptor, .success(parsed))
                    } catch {
                        return (index, descriptor, .failure(error))
                    }
                }
            }

            var skippedMergeIndices: Set<Int> = []
            while let (completedIndex, descriptor, parseResult) = await group.next() {
                do {
                    try checkCancelled()
                } catch {
                    group.cancelAll()
                    break
                }
                switch parseResult {
                case let .success(perTrackSamples):
                    completed[completedIndex] = perTrackSamples
                    emitPhase(
                        .clusterRangeIndexed(descriptor.elementOffset..<(descriptor.elementOffset + descriptor.totalElementSize))
                    )
                case let .failure(error):
                    if firstParseError == nil { firstParseError = error }
                    skippedMergeIndices.insert(completedIndex)
                    MKVIndexingLog.cues.error(
                        "cluster.parse.skipped index=\(completedIndex, privacy: .public) offset=\(descriptor.elementOffset, privacy: .public) size=\(descriptor.totalElementSize, privacy: .public) error=\(String(describing: error), privacy: .public)"
                    )
                }

                if nextToSchedule < descriptors.count {
                    do {
                        try checkCancelled()
                        if case .canonicalRangeProbe = Self.activeContext?.intent, (completedIndex + 1) % 2 == 0 {
                            try await Self.activeContext?.reconstructionCheckpoint()
                        }
                    } catch {
                        group.cancelAll()
                        break
                    }
                    let index = nextToSchedule
                    let nextDescriptor = descriptors[index]
                    nextToSchedule += 1
                    group.addTask { [self] in
                        do {
                            try checkCancelled()
                            let parsed = try await EBMLClusterExecutor(execution: execution).parseClusterDescriptor(
                                nextDescriptor,
                                byteSource: byteSource
                            )
                            return (index, nextDescriptor, .success(parsed))
                        } catch {
                            return (index, nextDescriptor, .failure(error))
                        }
                    }
                }

                while skippedMergeIndices.remove(nextToMerge) != nil {
                    nextToMerge += 1
                }
                while let ready = completed.removeValue(forKey: nextToMerge) {
                    for (trackNumber, samples) in ready {
                        if let selectedTrackNumbers, !selectedTrackNumbers.contains(trackNumber) { continue }
                        trackBuilders[trackNumber]?.samples.append(contentsOf: samples)
                    }
                    nextToMerge += 1
                    while skippedMergeIndices.remove(nextToMerge) != nil {
                        nextToMerge += 1
                    }
                }
            }
        }
        // A missing cluster is a hole, not contiguous parsed coverage.
        if let firstParseError { throw firstParseError }
        try checkCancelled()
        MKVIndexingLog.emit(
            .parallelClusterParseCompleted(clusterCount: descriptors.count)
        )
    }

    private var descriptorScanReachedEnd = false
    /// One descriptor walk owns its byte window across source awaits; cluster payload parsing completes
    /// before the next descriptor.
    private final class ClusterDescriptorScan {
        let reader: EBMLStreamingRangeReader
        var segmentEndLimit: Int64?
        let fileLength: Int64

        init(byteSource: MKVByteSource, startOffset: Int64, segmentDataEnd: Int64?) throws {
            reader = EBMLStreamingRangeReader(byteSource: byteSource, start: 0, length: Int(byteSource.fileLength),
                bufferSize: 4096, context: EBMLIndexProvider.activeContext, useSequentialPreference: false)
            fileLength = byteSource.fileLength
            // Scans usually start at a cue-referenced cluster, past the Segment header that would set this limit.
            segmentEndLimit = segmentDataEnd.map { min($0, byteSource.fileLength) }
            try reader.seek(to: startOffset)
        }

        var reachesEnd: Bool { reader.absoluteOffset >= (segmentEndLimit ?? fileLength) }
    }

    private func collectAllClusterDescriptors(byteSource: MKVByteSource, startOffset: Int64 = 0, stopAfter: Int64? = nil) async throws -> (descriptors: [ClusterDescriptor], reachesEnd: Bool) {
        let scan = try ClusterDescriptorScan(byteSource: byteSource, startOffset: startOffset, segmentDataEnd: segmentDataEnd)
        var descriptors: [ClusterDescriptor] = []
        while let descriptor = try await nextClusterDescriptor(scan, byteSource: byteSource, stopAfter: stopAfter) {
            descriptors.append(descriptor)
        }
        return (descriptors, scan.reachesEnd)
    }

    private func parseCanonicalClustersForward(byteSource: MKVByteSource, startOffset: Int64, stopAfter: Int64?,
                                              selectedTrackNumbers: Set<Int>?) async throws -> (descriptors: [ClusterDescriptor], reachesEnd: Bool) {
        let scan = try ClusterDescriptorScan(byteSource: byteSource, startOffset: startOffset, segmentDataEnd: segmentDataEnd)
        let maxInFlight = max(1, byteSource.maxConcurrentRangeParses
            ?? (byteSource.preferredSequentialReadSize >= 256 * 1024 ? 6 : 1))
        let execution = sampleExecutionContext(
            trackInfo: makeTrackInfoByTrackNumber(selectedTrackNumbers: nil),
            indexingContext: workerIndexingContext(parallel: maxInFlight > 1)
        )
        let executor = EBMLClusterExecutor(execution: execution)
        var descriptors: [ClusterDescriptor] = []
        var nextIndex = 0
        var nextToMerge = 0
        var inFlightCount = 0
        var completed: [Int: (ClusterDescriptor, [Int: [MKVSampleModel]])] = [:]
        var scanExhausted = false
        var firstError: Error?

        await withTaskGroup(
            of: (Int, ClusterDescriptor, Result<[Int: [MKVSampleModel]], Error>).self
        ) { group in
            func enqueueUpToLimit() async {
                while inFlightCount < maxInFlight && !scanExhausted && firstError == nil {
                    do {
                        try checkCancelled()
                        guard let descriptor = try await nextClusterDescriptor(scan, byteSource: byteSource, stopAfter: stopAfter) else {
                            scanExhausted = true
                            break
                        }
                        let index = nextIndex
                        nextIndex += 1
                        inFlightCount += 1
                        group.addTask {
                            do {
                                let records = try await executor.parseClusterDescriptor(descriptor, byteSource: byteSource)
                                return (index, descriptor, .success(records))
                            } catch {
                                MKVIndexingLog.cues.error("cluster.parse.failed offset=\(descriptor.elementOffset, privacy: .public) size=\(descriptor.totalElementSize, privacy: .public) error=\(String(describing: error), privacy: .public)")
                                return (index, descriptor, .failure(error))
                            }
                        }
                    } catch {
                        firstError = firstError ?? error
                        group.cancelAll()
                        break
                    }
                }
            }

            await enqueueUpToLimit()
            while let (completedIndex, descriptor, result) = await group.next() {
                inFlightCount -= 1
                switch result {
                case let .success(records):
                    completed[completedIndex] = (descriptor, records)
                case let .failure(error):
                    firstError = firstError ?? error
                    group.cancelAll()
                }
                if firstError != nil { break }

                do {
                    while let (readyDescriptor, records) = completed.removeValue(forKey: nextToMerge) {
                        try checkCancelled()
                        for (track, samples) in records {
                            if let selectedTrackNumbers, !selectedTrackNumbers.contains(track) { continue }
                            trackBuilders[track]?.samples.append(contentsOf: samples)
                        }
                        descriptors.append(readyDescriptor)
                        emitPhase(.clusterRangeIndexed(readyDescriptor.elementOffset..<readyDescriptor.elementDataEndOffset))
                        nextToMerge += 1
                        if descriptors.count.isMultiple(of: 2),
                           (!scanExhausted || nextToMerge < nextIndex) {
                            try await Self.activeContext?.reconstructionCheckpoint()
                        }
                    }
                } catch {
                    firstError = firstError ?? error
                    group.cancelAll()
                    break
                }

                await enqueueUpToLimit()
            }
        }
        if let firstError { throw firstError }
        try checkCancelled()
        return (descriptors, scan.reachesEnd)
    }

    private func nextClusterDescriptor(_ scan: ClusterDescriptorScan, byteSource: MKVByteSource,
                                       stopAfter: Int64?) async throws -> ClusterDescriptor? {
        let reader = scan.reader
        while !scan.reachesEnd {
            try checkCancelled()
            if let stopAfter, reader.absoluteOffset >= stopAfter { break }
            if case .canonicalRangeProbe = Self.activeContext?.intent,
               let cached = clusterMetadataCache.descriptor(fileName: byteSource.fileName,
                   fileLength: byteSource.fileLength, at: reader.absoluteOffset),
               cached.elementDataEndOffset <= (scan.segmentEndLimit ?? byteSource.fileLength) {
                try reader.seek(to: cached.elementDataEndOffset)
                return cached
            }
            let idVINT = try await reader.readVINT()
            let sizeVINT = try await reader.readVINT()
            let isUnknownSize = EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length)
            let activeLimit = scan.segmentEndLimit ?? byteSource.fileLength
            if idVINT.rawID != ID.segment.rawValue {
                try validateFiniteElementBounds(
                    dataOffset: reader.absoluteOffset,
                    sizeVINT: sizeVINT,
                    limit: activeLimit,
                    context: "Cluster descriptor element"
                )
            }
            let dataEnd = resolvedElementDataEnd(
                dataOffset: reader.absoluteOffset,
                sizeVINT: sizeVINT,
                fileSize: byteSource.fileLength,
                parentLimit: activeLimit
            )
            switch idVINT.rawID {
            case ID.segment.rawValue:
                if isUnknownSize {
                    scan.segmentEndLimit = nil
                } else {
                    try validateFiniteElementBounds(
                        dataOffset: reader.absoluteOffset,
                        sizeVINT: sizeVINT,
                        limit: byteSource.fileLength,
                        context: "Segment descriptor scan"
                    )
                    scan.segmentEndLimit = dataEnd
                }
                continue
            case ID.cluster.rawValue:
                let clusterElementOffset = reader.absoluteOffset - Int64(sizeVINT.length) - Int64(idVINT.length)
                let clusterStart = reader.absoluteOffset
                if isUnknownSize {
                    let clusterEnd = try await scanUnknownSizedClusterEnd(
                        clusterDataStart: clusterStart,
                        byteSource: byteSource,
                        parentEnd: scan.segmentEndLimit
                    )
                    let clusterSize = max(0, clusterEnd - clusterStart)
                    try reader.seek(to: clusterEnd)
                    if clusterSize <= Int64(Int.max) {
                        return ClusterDescriptor(elementOffset: clusterElementOffset,
                            payloadOffset: clusterStart, payloadSize: Int(clusterSize))
                    }
                } else {
                    let payloadSize = try finitePayloadSize(sizeVINT, context: "Cluster descriptor scan")
                    try reader.seek(to: dataEnd)
                    return ClusterDescriptor(elementOffset: clusterElementOffset,
                        payloadOffset: clusterStart, payloadSize: payloadSize)
                }
            default:
                try reader.seek(to: dataEnd)
            }
        }
        return nil
    }

    private func scanUnknownSizedClusterEnd(
        clusterDataStart: Int64,
        byteSource: MKVByteSource,
        parentEnd: Int64?
    ) async throws -> Int64 {
        let end = min(parentEnd ?? byteSource.fileLength, byteSource.fileLength)
        let tailLength = end - clusterDataStart
        guard tailLength > 0 else { return clusterDataStart }
        guard tailLength <= Int64(Int.max) else {
            throw MKVProviderError.invalidData("Unknown-sized cluster exceeds supported scan length")
        }
        let reader = EBMLStreamingRangeReader(
            byteSource: byteSource,
            start: clusterDataStart,
            length: Int(tailLength),
            bufferSize: streamingClusterBufferSize, context: Self.activeContext
        )
        while reader.absoluteOffset < end {
            try checkCancelled()
            let elementStart = reader.absoluteOffset
            let idVINT = try await reader.readVINT()
            if MKVDemuxSession.ID.topLevel.contains(idVINT.rawID) {
                try reader.seek(to: elementStart)
                break
            }
            let sizeVINT = try await reader.readVINT()
            guard !EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) else {
                throw MKVProviderError.invalidData("Unknown-sized nested element inside unknown-sized cluster")
            }
            let elementSize = Int64(sizeVINT.value)
            let elementDataEnd = reader.absoluteOffset + elementSize
            if elementSize < 0 || elementDataEnd > end {
                throw MKVProviderError.invalidData("Unknown-sized cluster element overran file bounds")
            }
            try reader.seek(to: elementDataEnd)
        }
        return reader.absoluteOffset
    }

    private func parseSeekHead(reader: inout EBMLReader, limit: Int64) throws -> Int64? {
        var cuesSeekPosition: Int64?
        while reader.offset < limit {
            try checkCancelled()
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            guard sizeVINT.value >= 0 else {
                throw MKVProviderError.invalidData("Negative SeekHead element size")
            }
            let size = sizeVINT.value
            let dataEnd = try checkedAddInt64(reader.offset, size, context: "SeekHead element end")
            guard dataEnd <= limit else {
                throw MKVProviderError.invalidData("SeekHead element overran bounds")
            }
            guard idVINT.rawID == ID.seek.rawValue else {
                reader.seek(to: dataEnd)
                continue
            }

            var targetID: Int64?
            var targetPosition: Int64?
            while reader.offset < dataEnd {
                try checkCancelled()
                let seekEntryID = try reader.readVINT()
                let seekEntrySizeVINT = try reader.readVINT()
                guard seekEntrySizeVINT.value >= 0 else {
                    throw MKVProviderError.invalidData("Negative Seek entry element size")
                }
                let seekEntrySize = seekEntrySizeVINT.value
                let seekEntryEnd = try checkedAddInt64(reader.offset, seekEntrySize, context: "Seek entry element end")
                guard seekEntryEnd <= dataEnd else {
                    throw MKVProviderError.invalidData("Seek element overran bounds")
                }
                let seekEntrySizeInt = try checkedInt(
                    from: UInt64(seekEntrySize),
                    context: "Seek entry element size"
                )
                switch seekEntryID.rawID {
                case ID.seekID.rawValue:
                    let bytes = try reader.read(size: seekEntrySizeInt)
                    var raw: Int64 = 0
                    for byte in bytes {
                        raw = (raw << 8) | Int64(byte)
                    }
                    targetID = raw
                case ID.seekPosition.rawValue:
                    let rawPosition = try reader.readUInt(size: seekEntrySizeInt)
                    targetPosition = try checkedInt64(from: rawPosition, context: "Seek entry position")
                default:
                    reader.seek(to: seekEntryEnd)
                }
            }

            if targetID == ID.cues.rawValue, let targetPosition {
                cuesSeekPosition = targetPosition
            }
        }
        return cuesSeekPosition
    }

    private var cuesParser: EBMLCuesParser {
        EBMLCuesParser(segmentOffset: segmentOffset, timecodeScale: timecodeScale,
            trackNumbers: Array(trackBuilders.keys), execution: sampleExecutionContext(trackInfo: [:]))
    }

    private func loadCueIndexFromSeekPosition(
        _ cuesSeekPosition: Int64,
        byteSource: MKVByteSource
    ) async throws -> CueIndex? {
        try checkCancelled()
        guard segmentOffset > 0 else { return nil }
        let cueElementOffset = try checkedAddInt64(
            segmentOffset,
            cuesSeekPosition,
            context: "Cue element offset"
        )
        guard cueElementOffset >= 0, cueElementOffset < byteSource.fileLength else {
            throw MKVProviderError.invalidData("Cue element offset out of bounds")
        }
        let cueHeader = try await readElementHeader(
            byteSource: byteSource,
            at: cueElementOffset
        )
        guard cueHeader.id == ID.cues.rawValue else { return nil }
        let cuesData = try await readRangeAsync(
            byteSource: byteSource,
            offset: cueHeader.dataOffset,
            length: cueHeader.size
        )
        try checkCancelled()
        return try cuesParser.parseCuesPayload(cuesData)
    }

    private func readElementHeader(
        byteSource: MKVByteSource,
        at elementOffset: Int64
    ) async throws -> (id: Int64, dataOffset: Int64, size: Int) {
        let headerData = try await readRangeAsync(
            byteSource: byteSource,
            offset: elementOffset,
            length: 64
        )
        var reader = EBMLDataReader(data: headerData)
        let idVINT = try reader.readVINT()
        let sizeVINT = try reader.readVINT()
        let payloadSize = try finitePayloadSize(sizeVINT, context: "Element header")
        return (idVINT.rawID, elementOffset + Int64(reader.offset), payloadSize)
    }

    private func readRangeAsync(byteSource: MKVByteSource, offset: Int64, length: Int) async throws -> Data {
        try await sampleExecutionContext(trackInfo: [:]).readRange(byteSource: byteSource, offset: offset, length: length)
    }

    private func parseInfo(reader: inout EBMLReader, limit: Int64, initialScale: UInt64, initialDuration: Double) throws -> (scale: UInt64, duration: Double) {
        var timecodeScale = initialScale
        var durationTicks: Double?
        while reader.offset < limit {
            try checkCancelled()
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            if EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) {
                throw MKVProviderError.invalidData("Unknown-sized element not supported in Info")
            }
            try validateFiniteElementBounds(
                dataOffset: reader.offset,
                sizeVINT: sizeVINT,
                limit: limit,
                context: "Info element"
            )
            let size = sizeVINT.value
            guard size <= Int64(Int.max) else {
                throw MKVProviderError.invalidData("Invalid payload size in Info element")
            }
            let dataEnd = reader.offset + size
            switch idVINT.rawID {
            case ID.timecodeScale.rawValue:
                timecodeScale = try reader.readUInt(size: Int(size))
            case ID.duration.rawValue:
                durationTicks = try reader.readFloat(size: Int(size))
                if reader.offset != dataEnd {
                    reader.seek(to: dataEnd)
                }
            default:
                reader.seek(to: dataEnd)
            }
        }
        let durationSeconds = durationTicks.map { $0 * Double(timecodeScale) / 1_000_000_000.0 } ?? initialDuration
        return (timecodeScale, durationSeconds)
    }

    private func validateFiniteElementBounds(
        dataOffset: Int64,
        sizeVINT: (value: Int64, length: Int, rawID: Int64),
        limit: Int64,
        context: String
    ) throws {
        guard limit >= dataOffset else {
            throw MKVProviderError.invalidData("\(context) overran bounds")
        }
        if EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) {
            return
        }
        guard sizeVINT.value >= 0 else {
            throw MKVProviderError.invalidData("Invalid payload size in \(context)")
        }
        guard sizeVINT.value <= (limit - dataOffset) else {
            throw MKVProviderError.invalidData("\(context) overran bounds")
        }
    }
    
    private func parseTracksPayload(_ tracksData: Data) throws {
        let parser = EBMLTrackParser()
        let parsedTracks = try parser.parseTracks(data: tracksData)
        for track in parsedTracks {
            let builder = TrackBuilder(
                index: track.trackNumber - 1,
                type: track.trackType,
                codec: track.codecID,
                languageTag: track.languageTag,
                title: track.title,
                width: track.width,
                height: track.height,
                extradata: track.extradata,
                dolbyVisionConfigurationData: track.dolbyVisionConfigurationData,
                fourcc: track.fourcc,
                timescale: 1_000_000_000,
                nominalFPS: track.nominalFPS,
                frameDuration: track.frameDurationNanoseconds,
                sampleRate: track.sampleRate,
                channels: track.channels,
                audioBitDepth: track.audioBitDepth,
                samplesPerFrame: track.samplesPerFrame,
                codecDelaySeconds: track.codecDelaySeconds,
                seekPreRollSeconds: track.seekPreRollSeconds,
                isEnabledTrack: track.isEnabledTrack,
                isDefaultTrack: track.isDefaultTrack,
                containerVideoMetadata: track.containerVideoMetadata
            )
            builder.strippedHeader = track.strippedHeader
            trackBuilders[track.trackNumber] = builder
        }
    }
}
