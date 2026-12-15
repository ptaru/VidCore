import Foundation
import MKV
import OSLog

extension MKVFormatReader {
    private struct IndexingMetrics {
        private let mode: MKVDiagnosticsMode
        init(mode: MKVDiagnosticsMode) { self.mode = mode }
        private var byteWindowHitCount = 0
        private var packetLimitHitCount = 0
        private var lastSummaryDate: Date = .distantPast


        mutating func recordLimiterHit(_ hit: ProbeLimiterHit) {
            guard mode == .detailed else { return }
            switch hit {
            case .byteWindowHit:
                byteWindowHitCount += 1
            case .packetLimitHit:
                packetLimitHitCount += 1
            @unknown default:
                break
            }
        }

        mutating func emitSummaryIfNeeded(force: Bool = false) {
            guard mode == .detailed else { return }
            let now = Date()
            if !force && now.timeIntervalSince(lastSummaryDate) < 10 {
                return
            }
            lastSummaryDate = now
            let summary = self
            MKVIndexingLog.indexing.debug("metrics byteWindowHitCount=\(summary.byteWindowHitCount) packetLimitHitCount=\(summary.packetLimitHitCount)")
        }
    }

    private enum RequestClass: Hashable {
        case header
        case boundedRange
    }

    private struct RequestKey: Hashable {
        let fileName: String
        let fileLength: Int64
        let intent: IndexingIntent
        let asyncEnabled: Bool
    }

    actor IndexingCoordinator {
        private struct InFlightRequest {
            let requestClass: RequestClass
            let generation: Int
            let token: IndexingCancellationToken
            let workPriority: IndexingWorkPriority
            let task: Task<MKVIndexSnapshot, Error>
        }

        private struct SeekOperationKey: Hashable {
            let range: Range<Int64>
            let trackIndex: Int?
        }

        private let byteSource: MKVByteSource
        private var mkvByteSource: MKVByteSource { byteSource }
        private let providerFactory: (() -> any MKVUnifiedIndexing)?
        private let asyncEnabled: Bool
        private let probeBudget: MKVProbeBudgetPolicy
        private lazy var headerProvider: any MKVUnifiedIndexing = makeIndexProvider()
        private var structuralCache: MKVIndexSnapshot?
        private let rangeNormalizationBucketBytes: Int64 = 512 * 1024
        private var inFlight: [RequestKey: InFlightRequest] = [:]
        private var isTornDown = false
        private var nextRequestGeneration: Int = 0
        private var diagnosticDate: Date { byteSource.diagnosticsMode == .detailed ? Date() : Date(timeIntervalSinceReferenceDate: 0) }
        private var metrics: IndexingMetrics


        init(byteSource: MKVByteSource, asyncEnabled: Bool, probeBudget: MKVProbeBudgetPolicy, providerFactory: (() -> any MKVUnifiedIndexing)? = nil) {
            self.byteSource = byteSource
            self.metrics = IndexingMetrics(mode: byteSource.diagnosticsMode)
            self.providerFactory = providerFactory
            self.asyncEnabled = asyncEnabled
            self.probeBudget = probeBudget
            if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.readiness.info(
                "readiness strategy selected strategy=\("cue-first+tiny-probe", privacy: .public) file=\(byteSource.fileName, privacy: .public) indexingMode=\("onDemandWindowed", privacy: .public) packetProbeLimit=\(probeBudget.packetProbeLimit, privacy: .public) minProbeWindowMB=\(probeBudget.minProbeWindowBytes / (1024 * 1024), privacy: .public) maxProbeWindowMB=\(probeBudget.maxProbeWindowBytes / (1024 * 1024), privacy: .public) hydrationCeilingMB=\(probeBudget.hydrationHardCeilingBytes / (1024 * 1024), privacy: .public)"
            ) }
        }

        private func makeIndexProvider() -> any MKVUnifiedIndexing {
            if let providerFactory { return providerFactory() }
            return MKVUnifiedIndexer(
                probeBudget: probeBudget,
                limiterHitHandler: { [weak self] hit, context in
                    Task {
                        await self?.recordLimiterHit(hit, context: context)
                    }
                }
            )
        }

        func requestHeader() async throws -> MKVIndexSnapshot {
            guard !isTornDown else { throw MKVProviderError.cancelled }
            if let structuralCache {
                if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.cache.debug(
                    "cache hit type=\("structural", privacy: .public) file=\(self.byteSource.fileName, privacy: .public)"
                ) }
                return structuralCache
            }
            if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.cache.debug(
                "cache miss type=\("structural", privacy: .public) file=\(self.byteSource.fileName, privacy: .public)"
            ) }
            return try await request(intent: .header)
        }

        private let canonicalTimeline = MKVCanonicalTimelineStore()
        private let refillScheduler = MKVRefillScheduler()
        private struct SequentialInterest {
            var token: SequentialObservationToken? = nil
            var eventGeneration: UInt64 = 0
            var track: Int
            var offset: Int64
            var seconds: Double
            var direction: SeekContinuationDirection
            var streak: Int
            var generation: UUID
            var seen: Date
        }
        private var sequentialInterests: [String: SequentialInterest] = [:]
        private var prefetchTasks: [Int: Task<Void, Never>] = [:]
        private var refillLatencies: [Double] = []
        private var canonicalJobs: [SeekOperationKey: (id: UUID, task: Task<MKVSampleChunk, Error>, workPriority: IndexingWorkPriority)] = [:]
        private var lastInterestCheck: [Int: Date] = [:]

        func cachedAdjacentChunk(trackIndex: Int, anchorOffset: Int64, direction: SeekContinuationDirection) -> MKVSampleChunk? {
            canonicalTimeline.adjacentChunk(trackIndex: trackIndex, anchorOffset: anchorOffset, direction: direction, limit: 512)
        }

        func processSequentialEvent(_ event: SequentialObservationEvent) {
            guard !isTornDown, event.token.consume(event) else { return }
            let id = event.token.id
            if event.kind != .observation { endSequentialInterest(cursorID: id); return }
            if let old = sequentialInterests[id], old.eventGeneration != event.generation {
                endSequentialInterest(cursorID: id)
            }
            observeSequential(cursorID: id, trackIndex: event.token.track, offset: event.offset,
                seconds: event.seconds, direction: event.direction)
            sequentialInterests[id]?.token = event.token
            sequentialInterests[id]?.eventGeneration = event.generation
        }

        func observeSequential(cursorID: String, trackIndex: Int, offset: Int64, seconds: Double, direction: SeekContinuationDirection) {
            guard !isTornDown else { return }
            let now = Date()
            sequentialInterests = sequentialInterests.filter { now.timeIntervalSince($0.value.seen) < 10 }
            let old = sequentialInterests[cursorID]
            if old == nil {
                let candidates = sequentialInterests.filter { $0.value.track == trackIndex }
                if candidates.count >= 32 {
                    // One-off host copies cannot accumulate an unbounded registry.
                    let pending = candidates.filter { $0.value.streak < 2 }
                    if let oldest = (pending.isEmpty ? candidates : pending).min(by: { $0.value.seen < $1.value.seen }) {
                        sequentialInterests.removeValue(forKey: oldest.key)
                    }
                }
            }
            let continuous = old.map { $0.direction == direction && abs(seconds - $0.seconds) < 1 && (direction == .forward ? offset > $0.offset : offset < $0.offset) } ?? false
            let streak = continuous ? (old!.streak + 1) : 1
            sequentialInterests[cursorID] = .init(track: trackIndex, offset: offset, seconds: seconds, direction: direction, streak: streak, generation: continuous ? old!.generation : UUID(), seen: now)
            guard streak >= 2 else { return }
            // Reporters and this per-track gate both limit bookkeeping to 10 Hz.
            guard now.timeIntervalSince(lastInterestCheck[trackIndex] ?? .distantPast) >= 0.1 else { return }
            lastInterestCheck[trackIndex] = now
            let interests = sequentialInterests.values.filter { $0.track == trackIndex && $0.streak >= 2 }.sorted { $0.seen < $1.seen }.suffix(2)
            canonicalTimeline.protect(trackIndex: trackIndex, offsets: interests.map(\.offset))
            guard prefetchTasks[trackIndex] == nil else { return }
            let sorted = refillLatencies.sorted()
            let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
            // Host reads can advance ahead of playback; reserve enough lead for source latency before a demand cursor hits the edge.
            let low = min(16, max(6, p95 * 8))
            guard let cached = canonicalTimeline.adjacentChunk(trackIndex: trackIndex, anchorOffset: offset, direction: direction, allowAnchorOnly: true),
                  let slice = cached.tracks.first else { return }
            let edge = direction == .forward ? slice.samples.last! : slice.samples.first!
            let lead = abs((edge.dts ?? edge.pts) - seconds)
            guard lead < low, !(direction == .forward ? slice.reachesTrackTail : slice.reachesTrackHead) else { return }
            let generation = sequentialInterests[cursorID]!.generation
            prefetchTasks[trackIndex] = Task { [weak self] in
                guard let self else { return }
                await self.runLookahead(cursorID: cursorID, trackIndex: trackIndex, initialOffset: offset, generation: generation, direction: direction, highWater: min(32, low * 2))
                await self.finishLookahead(trackIndex: trackIndex)
            }
        }

        func endSequentialInterest(cursorID: String) {
            guard let old = sequentialInterests.removeValue(forKey: cursorID) else { return }
            if !sequentialInterests.values.contains(where: { $0.track == old.track && $0.streak >= 2 }) {
                canonicalTimeline.protect(trackIndex: old.track, offsets: [])
            }
        }

        func sequentialInterestCount(trackIndex: Int) -> Int {
            sequentialInterests.values.filter { $0.track == trackIndex }.count
        }

        func refillCacheState() -> (resolutions: Int, pages: Int, bytes: Int) {
            (canonicalTimeline.resolutionCount, canonicalTimeline.pageCount, canonicalTimeline.residentBytes)
        }

        private func finishLookahead(trackIndex: Int) { prefetchTasks.removeValue(forKey: trackIndex) }

        private func runLookahead(cursorID: String, trackIndex: Int, initialOffset: Int64, generation: UUID, direction: SeekContinuationDirection, highWater: Double) async {
            // Each slice is a bounded metadata probe, then yield to queued demand.
            var previousEdge: Int64?
            var previousBytes: Int64 = 0
            for _ in 0..<3 {
                guard !isTornDown, !Task.isCancelled, let interest = sequentialInterests[cursorID],
                      interest.generation == generation, interest.token?.permits(generation: interest.eventGeneration) ?? true, interest.direction == direction, abs(interest.offset - initialOffset) < 128 * 1024 * 1024,
                      let cached = canonicalTimeline.adjacentChunk(trackIndex: trackIndex, anchorOffset: interest.offset, direction: direction, allowAnchorOnly: true),
                      let slice = cached.tracks.first, let first = slice.samples.first, let last = slice.samples.last else { return }
                let edge = direction == .forward ? last : first
                let lead = abs((edge.dts ?? edge.pts) - interest.seconds)
                if lead >= highWater || (direction == .forward ? slice.reachesTrackTail : slice.reachesTrackHead) { return }
                let spanSeconds = max(0.25, (last.dts ?? last.pts) - (first.dts ?? first.pts))
                let bytesPerSecond = Double(max(1, last.offset - first.offset)) / spanSeconds
                var bytes = min(Int64(32 * 1024 * 1024), max(Int64(1 * 1024 * 1024), Int64(bytesPerSecond * (highWater - lead))))
                // Raw metadata can extend beyond the last publishable timing unit; repeating the same cached range cannot resolve that edge.
                if previousEdge == edge.offset {
                    guard previousBytes < 32 * 1024 * 1024 else { return }
                    bytes = max(bytes, min(32 * 1024 * 1024, previousBytes * 2))
                }
                previousEdge = edge.offset
                previousBytes = bytes
                let lower = direction == .forward ? max(0, last.offset - 512 * 1024) : max(0, first.offset - bytes)
                let upper = direction == .forward ? min(byteSource.fileLength, last.offset + bytes) : min(byteSource.fileLength, first.offset + 512 * 1024)
                guard lower < upper else { return }
                do { _ = try await requestCanonicalChunk(lower..<upper, trackIndex: trackIndex, priority: 2, operationID: "prefetch:" + cursorID) }
                catch { if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.seek.debug("lookahead failed track=\(trackIndex) error=\(String(describing: error), privacy: .public)") }; return }
                await Task.yield()
            }
        }

        func requestCanonicalChunk(_ range: Range<Int64>, trackIndex: Int?, priority: Int = 0, operationID: String? = nil) async throws -> MKVSampleChunk {
            guard !isTornDown else { throw MKVProviderError.cancelled }
            _ = try await requestHeader()
            guard !isTornDown else { throw MKVProviderError.cancelled }
            if let trackIndex, let cached = try canonicalTimeline.cachedChunk(for: range, trackIndex: trackIndex) { return cached }
            let normalized = normalizeRange(range)
            let key = SeekOperationKey(range: normalized, trackIndex: trackIndex)
            if let existing = canonicalJobs[key] {
                existing.workPriority.promote(to: priority)
                await refillScheduler.promote(key: String(describing: IndexingIntent.canonicalRangeProbe(normalized, trackIndex: trackIndex)), priority: priority)
                return try await existing.task.value
            }
            let id = UUID()
            let workPriority = IndexingWorkPriority(priority: priority)
            let task = Task { try await self.reconstructCanonicalChunk(normalized, trackIndex: trackIndex, priority: priority, operationID: operationID, workPriority: workPriority) }
            canonicalJobs[key] = (id, task, workPriority)
            defer { if canonicalJobs[key]?.id == id { canonicalJobs.removeValue(forKey: key) } }
            return try await task.value
        }

        private func reconstructCanonicalChunk(_ range: Range<Int64>, trackIndex: Int?, priority: Int, operationID: String?, workPriority: IndexingWorkPriority) async throws -> MKVSampleChunk {
            let startedAt = Date()
            let jobKey = String(describing: IndexingIntent.canonicalRangeProbe(range, trackIndex: trackIndex))
            try await refillScheduler.acquire(key: jobKey, priority: priority)
            let queueMs = byteSource.diagnosticsMode == .detailed ? Date().timeIntervalSince(startedAt) * 1000 : 0
            if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.seek.info("refill operation=\(operationID ?? "targeted", privacy: .public) priority=\(priority) range=\(String(describing: range), privacy: .public)") }
            if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.seek.info("canonical probe started file=\(self.byteSource.fileName, privacy: .public) track=\(String(describing: trackIndex), privacy: .public) range=\(String(describing: range), privacy: .public)") }
            do {
                let snapshot = try await request(intent: .canonicalRangeProbe(normalizeRange(range), trackIndex: trackIndex), priority: priority, operationID: operationID, workPriority: workPriority)
                let resolverStart = diagnosticDate
                let input = canonicalTimeline.reconstructionInput(snapshot)
                let diagnosticsMode = byteSource.diagnosticsMode
                let prepared = try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do { continuation.resume(returning: try MKVIndexingLog.$mode.withValue(diagnosticsMode) {
                            try MKVCanonicalTimelineStore.prepare(input, trackIndex: trackIndex)
                        }) }
                        catch { continuation.resume(throwing: error) }
                    }
                }
                guard !isTornDown else { throw CancellationError() }
                let resolverMs = diagnosticDate.timeIntervalSince(resolverStart) * 1000
                let chunk = try canonicalTimeline.install(prepared)
                await refillScheduler.release(key: jobKey)
                refillLatencies.append(Date().timeIntervalSince(startedAt))
                if refillLatencies.count > 64 { refillLatencies.removeFirst() }
                let rawCount = snapshot.tracks.reduce(0) { $0 + $1.samples.count }
                let publishedCount = chunk.tracks.reduce(0) { $0 + $1.samples.count }
                if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.seek.info("canonical probe completed file=\(self.byteSource.fileName, privacy: .public) track=\(String(describing: trackIndex), privacy: .public) rawSamples=\(rawCount, privacy: .public) publishedSamples=\(publishedCount, privacy: .public) coverage=\(String(describing: snapshot.parsedCoverage), privacy: .public) queueMs=\(queueMs) resolverMs=\(resolverMs) residentBytes=\(self.canonicalTimeline.residentBytes) pages=\(self.canonicalTimeline.pageCount) elapsedMs=\(Date().timeIntervalSince(startedAt) * 1000, privacy: .public)") }
                return chunk
            } catch {
                await refillScheduler.release(key: jobKey)
                MKVIndexingLog.seek.error("canonical probe failed file=\(self.byteSource.fileName, privacy: .public) track=\(String(describing: trackIndex), privacy: .public) range=\(String(describing: range), privacy: .public) elapsedMs=\(Date().timeIntervalSince(startedAt) * 1000, privacy: .public) error=\(String(describing: error), privacy: .public)")
                throw error
            }
        }

        /// Metadata probing consumes unpublished records from the same bounded cluster path as canonical reconstruction.
        /// Codec recovery must precede publication when the reorder configuration is incomplete.
        func requestTrackMetadata(_ range: Range<Int64>, trackIndex: Int?) async throws -> MKVIndexSnapshot {
            _ = try await requestHeader()
            return try await request(intent: .metadataRangeProbe(normalizeRange(range), trackIndex: trackIndex))
        }

        private func normalizeRange(_ range: Range<Int64>) -> Range<Int64> {
            guard range.upperBound > range.lowerBound else { return range }
            let fileLength = max(Int64(1), byteSource.fileLength)
            guard rangeNormalizationBucketBytes > 0 else {
                let lower = min(max(0, range.lowerBound), fileLength - 1)
                let upper = min(fileLength, max(lower + 1, range.upperBound))
                return lower..<upper
            }
            let lowerBucket = max(0, (range.lowerBound / rangeNormalizationBucketBytes) * rangeNormalizationBucketBytes)
            let upperBucket = ((range.upperBound + rangeNormalizationBucketBytes - 1) / rangeNormalizationBucketBytes) * rangeNormalizationBucketBytes
            let lower = min(lowerBucket, fileLength - 1)
            let upper = min(fileLength, max(lower + 1, upperBucket))
            return lower..<upper
        }

        func cancelAll() {
            isTornDown = true
            for task in prefetchTasks.values { task.cancel() }
            prefetchTasks.removeAll(); sequentialInterests.removeAll()
            for job in canonicalJobs.values { job.task.cancel() }
            canonicalJobs.removeAll()
            Task { await refillScheduler.stop() }
            let requests = inFlight.values
            inFlight.removeAll()
            for request in requests {
                request.token.cancel()
                request.task.cancel()
                if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.concurrency.debug(
                    "request cancelled reason=\("reader deinit", privacy: .public) requestClass=\(String(describing: request.requestClass), privacy: .public) generation=\(request.generation, privacy: .public)"
                ) }
            }

        }

        private func request(intent: IndexingIntent, priority: Int = 0, operationID: String? = nil, workPriority: IndexingWorkPriority? = nil) async throws -> MKVIndexSnapshot {
            guard !isTornDown else { throw MKVProviderError.cancelled }
            let key = RequestKey(
                fileName: byteSource.fileName,
                fileLength: byteSource.fileLength,
                intent: intent,
                asyncEnabled: asyncEnabled
            )
            if let existing = inFlight[key] {
                existing.workPriority.promote(to: priority)
                if case .canonicalRangeProbe = intent {
                    await refillScheduler.promote(key: String(describing: intent), priority: priority)
                }
                if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.concurrency.debug(
                    "request coalesced intent=\(String(describing: intent), privacy: .public) generation=\(existing.generation, privacy: .public)"
                ) }
                return try await existing.task.value
            }

            let requestClass = classForIntent(intent)
            nextRequestGeneration &+= 1
            let generation = nextRequestGeneration
            if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.concurrency.debug(
                "request spawned intent=\(String(describing: intent), privacy: .public) requestClass=\(String(describing: requestClass), privacy: .public) generation=\(generation, privacy: .public)"
            ) }

            let token = IndexingCancellationToken()
            let startDate = diagnosticDate
            let capturedPriority = workPriority ?? IndexingWorkPriority(priority: priority)
            let context = IndexingContext(
                intent: intent,
                cancellationToken: token,
                operationID: operationID,
                workPriority: capturedPriority,
                reconstructionCheckpoint: {
                    if case .canonicalRangeProbe = intent {
                        try await self.refillScheduler.checkpoint(key: String(describing: intent))
                    }
                }
            )

            let task = Task<MKVIndexSnapshot, Error> { [weak self] in
                guard let self else { throw MKVProviderError.cancelled }
                return try await self.executeRequest(intent: intent, context: context, requestClass: requestClass, generation: generation)
            }
            inFlight[key] = InFlightRequest(
                requestClass: requestClass,
                generation: generation,
                token: token,
                workPriority: capturedPriority,
                task: task
            )

            do {
                let snapshot = try await task.value
                if inFlight[key]?.generation == generation { inFlight.removeValue(forKey: key) }
                if requestClass == .header {
                    structuralCache = snapshot
                    if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.readiness.debug(
                        "snapshot published scope=\("header", privacy: .public) trackCount=\(snapshot.tracks.count, privacy: .public)"
                    ) }
                }
                let latencyMs = diagnosticDate.timeIntervalSince(startDate) * 1000
                if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.concurrency.debug(
                    "request completed intent=\(String(describing: intent), privacy: .public) requestClass=\(String(describing: requestClass), privacy: .public) generation=\(generation, privacy: .public) latencyMs=\(latencyMs, privacy: .public) trackCount=\(snapshot.tracks.count, privacy: .public)"
                ) }
                metrics.emitSummaryIfNeeded()
                return snapshot
            } catch {
                if inFlight[key]?.generation == generation { inFlight.removeValue(forKey: key) }
                MKVIndexingLog.indexing.error(
                    "request failed intent=\(String(describing: intent), privacy: .public) error=\(String(describing: error), privacy: .public)"
                )
                throw error
            }
        }

        private func executeRequest(
            intent: IndexingIntent,
            context: IndexingContext,
            requestClass: RequestClass,
            generation: Int
        ) async throws -> MKVIndexSnapshot {
            let snapshot: MKVIndexSnapshot
            switch intent {
            case .header:
                snapshot = try await headerProvider.load(byteSource: mkvByteSource, context: context)
                synchronizeReusableStructuralCueState(from: headerProvider)
            case .metadataRangeProbe:
                let provider = makeRangeIndexProvider()
                snapshot = try await provider.load(
                    byteSource: mkvByteSource, context: context
                )
                synchronizeReusableStructuralCueState(from: provider)
            case .canonicalRangeProbe:
                let provider = makeRangeIndexProvider()
                snapshot = try await provider.load(
                    byteSource: mkvByteSource, context: context
                )
            @unknown default:
                throw MKVProviderError.unsupported("Unknown indexing intent")
            }
            guard !context.cancellationToken.isCancelled, !Task.isCancelled else {
                throw MKVProviderError.cancelled
            }
            return snapshot
        }

        private func synchronizeReusableStructuralCueState(from provider: any MKVUnifiedIndexing) {
            // Export only after a provider's operation has completed.
            if let state = provider.exportReusableState(for: mkvByteSource) { reusableState = state.mergingMetadata(from: reusableState) }
        }

        private var reusableState: MKVReusableIndexState?
        private func makeRangeIndexProvider() -> any MKVUnifiedIndexing {
            let provider = makeIndexProvider()
            if let reusableState { provider.importReusableState(reusableState) }
            return provider
        }

        private func classForIntent(_ intent: IndexingIntent) -> RequestClass {
            switch intent {
            case .header:
                return .header
            case .canonicalRangeProbe, .metadataRangeProbe:
                return .boundedRange
            @unknown default:
                return .boundedRange
            }
        }

        func recordLimiterHit(_ hit: ProbeLimiterHit, context: String) async {
            metrics.recordLimiterHit(hit)
            if byteSource.diagnosticsMode == .detailed { MKVIndexingLog.readiness.debug(
                "readiness limiter hit type=\(hit.rawValue, privacy: .public) context=\(context, privacy: .public)"
            ) }
            metrics.emitSummaryIfNeeded()
        }
    }
}
