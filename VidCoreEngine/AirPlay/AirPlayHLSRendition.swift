// One HLS rendition (video variant, audio rendition or I-frame playlist): lazily builds its generator, generates ahead, caches segments and shuts down when idle.

import Foundation
import os

/// Ownership: the actor owns its generator (created and used only on the actor); one generation task at a time,
/// replaced on seek. Streams share a rendition across live reload: each holds a claim via `retain`/`release`, last release stops it.
actor AirPlayHLSRendition {
    enum Failure: LocalizedError {
        case segmentOutOfRange(Int)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .segmentOutOfRange(let index): "Requested segment \(index) is out of range."
            case .cancelled: "AirPlay segment generation was cancelled."
            }
        }
    }

    typealias GeneratorFactory = @Sendable (AirPlaySegmentWindow) async throws -> sending any AirPlaySegmentGenerator

    static let logger = Logger(subsystem: "com.player", category: "AirPlayHLS")
    private static let lookaheadCount = 2

    nonisolated let id: String
    nonisolated let kind: AirPlayRenditionDiagnostics.Kind
    /// Segment source-time spans; an I-frame window holds its first picture.
    private let windows: [AirPlaySegmentWindow]
    private let makeGenerator: GeneratorFactory
    private let maxCachedSegments: Int
    /// Size bound too: 4K stream-copy segments are tens of megabytes each.
    private let maxCachedBytes: Int

    private var generator: (any AirPlaySegmentGenerator)?
    /// Generator being built; concurrent requests wait for it.
    private var generatorSetup: Task<Void, Error>?
    private var segmentCache: [Int: Data] = [:]
    private var cacheOrder: [Int] = []
    private var cachedBytes = 0
    /// Requests waiting for a segment, by segment index.
    private var waiters: [Int: [Waiter]] = [:]
    private var generatorTask: Task<Void, Never>?
    private var sequentialNextIndex: Int?
    private var currentGeneratingIndex: Int?
    private var highestRequestedIndex = 0
    private var lastRequestedIndex: Int?
    private var lastSegmentIndex: Int?
    private var lastSegmentDuration: Double = 0
    private var lastSegmentGenMs: Double = 0
    private var cacheHits = 0
    private var cacheMisses = 0
    private var seekCount = 0
    private var requests = 0
    /// Segments being built outside the generation loop.
    private var buildsInFlight = 0
    /// Continuations waiting for in-flight on-demand segment builds to finish during `stop()`.
    private var buildDrainWaiters: [CheckedContinuation<Void, Never>] = []
    /// When the client last asked for anything, for idle shutdown.
    private var lastRequest = ContinuousClock.now
    private var isStopped = false
    /// Streams holding this rendition.
    private var owners = 1

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Data, Error>
    }

    init(
        id: String, kind: AirPlayRenditionDiagnostics.Kind, windows: [AirPlaySegmentWindow],
        maxCachedSegments: Int = 16, maxCachedBytes: Int = 160 << 20,
        makeGenerator: @escaping GeneratorFactory
    ) {
        self.id = id
        self.kind = kind
        self.windows = windows
        self.maxCachedSegments = maxCachedSegments
        self.maxCachedBytes = maxCachedBytes
        self.makeGenerator = makeGenerator
    }

    /// Hands over a generator built ahead of the first request, with a segment it built.
    func adopt(_ generator: sending any AirPlaySegmentGenerator, segment: (index: Int, data: Data)? = nil) {
        guard self.generator == nil, !isStopped else {
            generator.stop()
            return
        }
        self.generator = generator
        if let segment { storeInCache(index: segment.index, data: segment.data) }
    }

    /// Init segment; builds the segment at `hintTime` first when the generator needs a first output for configuration.
    func initSegment(hintTime: Double) async throws -> Data {
        requests += 1
        lastRequest = .now
        let index = Self.segmentIndex(forTime: hintTime, in: windows)
        let generator = try await readyGenerator(startingAt: index)
        if let data = generator.initSegment { return data }
        _ = try await segment(index: index, counts: false)
        guard let data = self.generator?.initSegment else { throw Failure.cancelled }
        return data
    }

    /// Builds segment `index` ahead of the client through normal request scheduling, never concurrent with the generator.
    func prime(index: Int) async throws {
        guard windows.indices.contains(index), segmentCache[index] == nil else { return }
        let generator = try await readyGenerator(startingAt: index)
        guard generator.initSegment == nil else { return }
        _ = try await segment(index: index, counts: false)
    }

    func segment(index: Int) async throws -> Data {
        try await segment(index: index, counts: true)
    }

    private func segment(index: Int, counts: Bool) async throws -> Data {
        guard !isStopped else { throw Failure.cancelled }
        guard windows.indices.contains(index) else { throw Failure.segmentOutOfRange(index) }
        if counts {
            requests += 1
            lastRequest = .now
            lastRequestedIndex = index
        }
        if let cached = segmentCache[index] {
            cacheHits += 1
            return cached
        }
        cacheMisses += 1
        let generator = try await readyGenerator(startingAt: index)

        if generator.generatesOnDemand {
            let data = try await generate(index, with: generator)
            guard !isStopped else { throw Failure.cancelled }
            storeInCache(index: index, data: data)
            return data
        }
        // A seeking client abandons its next-segment request at the old position; generation must move to the new one promptly.
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if index < highestRequestedIndex - Self.lookaheadCount {
                    // A seek back: look ahead from here, not from the old position.
                    highestRequestedIndex = index
                } else {
                    highestRequestedIndex = max(highestRequestedIndex, index)
                }
                waiters[index, default: []].append(Waiter(id: id, continuation: continuation))
                scheduleGenerationIfNeeded(for: index)
            }
        } onCancel: {
            Task { await self.abandon(id, index: index) }
        }
    }

    /// Generator built on first use for a client starting at `index`; concurrent first requests share one build.
    private func readyGenerator(startingAt index: Int) async throws -> any AirPlaySegmentGenerator {
        while true {
            guard !isStopped else { throw Failure.cancelled }
            if let generator { return generator }
            if let generatorSetup {
                try await generatorSetup.value
                continue
            }
            let window = windows[windows.indices.contains(index) ? index : 0]
            let setup = Task {
                let made = try await self.makeGenerator(window)
                self.adopt(made)
            }
            generatorSetup = setup
            defer { generatorSetup = nil }
            do {
                try await setup.value
            } catch {
                Self.logger.error("AirPlay rendition \(self.id, privacy: .public) failed to start: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
    }

    /// Drops a waiter whose client has gone and re-schedules generation for segments still wanted.
    private func abandon(_ id: UUID, index: Int) {
        guard var list = waiters[index], let position = list.firstIndex(where: { $0.id == id }) else { return }
        let waiter = list.remove(at: position)
        waiters[index] = list.isEmpty ? nil : list
        waiter.continuation.resume(throwing: CancellationError())
        if let next = waiters.keys.min() {
            scheduleGenerationIfNeeded(for: next)
        }
    }

    func diagnostics() -> AirPlayRenditionDiagnostics {
        var readyAhead = 0.0
        if let lastRequestedIndex {
            var index = lastRequestedIndex + 1
            while segmentCache[index] != nil, windows.indices.contains(index) {
                readyAhead += windows[index].duration
                index += 1
            }
        }
        var result = AirPlayRenditionDiagnostics(
            id: id, kind: kind, requests: requests, isActive: generator != nil,
            segments: AirPlaySegmentDiagnostics(
                totalSegments: windows.count,
                cachedSegments: segmentCache.count,
                cachedBytes: cachedBytes,
                currentGeneratingIndex: currentGeneratingIndex,
                lastSegmentIndex: lastSegmentIndex,
                lastSegmentDuration: lastSegmentDuration,
                lastSegmentGenMs: lastSegmentGenMs,
                waitingRequests: waiters.values.reduce(0) { $0 + $1.count },
                seekCount: seekCount + (generator?.seekCount ?? 0),
                cacheHits: cacheHits,
                cacheMisses: cacheMisses))
        result.lastRequestedIndex = lastRequestedIndex
        result.readyAheadSeconds = readyAhead
        result.idleSeconds = Double((ContinuousClock.now - lastRequest) / .milliseconds(1)) / 1000
        result.usesHardwareEncoder = generator?.usesHardwareEncoder
        result.generatesOnDemand = generator?.generatesOnDemand ?? false
        return result
    }

    /// Shuts the generator down and frees the cache when idle for `idle`; a later request restarts it.
    func suspendIfIdle(for idle: Duration) {
        guard generator != nil, waiters.isEmpty, buildsInFlight == 0, generatorTask == nil,
              ContinuousClock.now - lastRequest >= idle else { return }
        Self.logger.info("AirPlay rendition \(self.id, privacy: .public) idle; shutting it down")
        shutDownGenerator()
    }

    /// Adds an owning stream; false once stopped, when it can't serve again.
    func retain() -> Bool {
        guard !isStopped else { return false }
        owners += 1
        return true
    }

    /// Gives up a stream's claim, stopping the rendition when none is left.
    func release() async {
        owners -= 1
        if owners <= 0 { await stop() }
    }

    func stop() async {
        guard !isStopped else { return }
        isStopped = true
        generatorSetup?.cancel()
        for waiter in waiters.values.joined() {
            waiter.continuation.resume(throwing: Failure.cancelled)
        }
        waiters.removeAll()
        let activeTask = generatorTask
        generatorTask = nil
        activeTask?.cancel()
        await activeTask?.value
        if buildsInFlight > 0 {
            await withCheckedContinuation { continuation in
                buildDrainWaiters.append(continuation)
            }
        }
        shutDownGenerator()
    }

    private func shutDownGenerator() {
        generatorTask?.cancel()
        generatorTask = nil
        sequentialNextIndex = nil
        currentGeneratingIndex = nil
        segmentCache.removeAll()
        cacheOrder.removeAll()
        cachedBytes = 0
        if let generator {
            seekCount += generator.seekCount
            generator.stop()
        }
        generator = nil
    }

    // MARK: - Generation

    private func generate(_ index: Int, with generator: any AirPlaySegmentGenerator) async throws -> Data {
        let start = ContinuousClock.now
        let window = windows[index]
        buildsInFlight += 1
        defer {
            buildsInFlight -= 1
            if buildsInFlight == 0, !buildDrainWaiters.isEmpty {
                let drainWaiters = buildDrainWaiters
                buildDrainWaiters.removeAll()
                for waiter in drainWaiters { waiter.resume() }
            }
        }
        let data = try await generator.segment(for: window)
        lastSegmentIndex = index
        lastSegmentDuration = window.duration
        lastSegmentGenMs = Double((ContinuousClock.now - start) / .milliseconds(1))
        return data
    }

    static func segmentIndex(forTime time: Double, in windows: [AirPlaySegmentWindow]) -> Int {
        guard let first = windows.first, time >= first.start else { return 0 }
        // Windows are contiguous and ascending: the last one starting at or before `time`.
        var lo = 0, hi = windows.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if windows[mid].start <= time { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    private func scheduleGenerationIfNeeded(for requestedIndex: Int) {
        let target = waiters.keys.min() ?? requestedIndex
        if let active = generatorTask {
            let current = currentGeneratingIndex ?? sequentialNextIndex ?? target
            if waiters[current]?.isEmpty == false || (target >= current && target <= current + Self.lookaheadCount + 2) {
                return
            }
            active.cancel()
            sequentialNextIndex = target
            generatorTask = Task { [weak self] in
                await active.value
                await self?.runGenerationLoop(startingAt: target)
            }
            return
        }
        sequentialNextIndex = target
        generatorTask = Task { [weak self] in
            await self?.runGenerationLoop(startingAt: target)
        }
    }

    private func runGenerationLoop(startingAt startIndex: Int) async {
        var index = startIndex
        while !Task.isCancelled, !isStopped, index < windows.count, let generator {
            let hasWaiters = !(waiters[index]?.isEmpty ?? true)
            let withinLookahead = index <= max(startIndex, highestRequestedIndex) + Self.lookaheadCount
            if !hasWaiters && !withinLookahead {
                if let nextWaiter = waiters.keys.min() {
                    index = nextWaiter
                    continue
                }
                break
            }
            if let cached = segmentCache[index] {
                resolveWaiters(for: index, result: .success(cached))
            } else {
                currentGeneratingIndex = index
                do {
                    let data = try await generate(index, with: generator)
                    guard !isStopped else { break }
                    storeInCache(index: index, data: data)
                    resolveWaiters(for: index, result: .success(data))
                } catch is CancellationError {
                    if !isStopped { generator.reset() }
                    break
                } catch {
                    if !isStopped { generator.reset() }
                    resolveWaiters(for: index, result: .failure(error))
                    break
                }
            }
            if let earliest = waiters.keys.min(), earliest != index + 1 {
                index = earliest
            } else {
                index += 1
            }
            sequentialNextIndex = index
        }
        currentGeneratingIndex = nil
        if !Task.isCancelled {
            generatorTask = nil
            if !isStopped, let next = waiters.keys.min() {
                scheduleGenerationIfNeeded(for: next)
            }
        }
    }

    private func resolveWaiters(for index: Int, result: Result<Data, Error>) {
        guard let list = waiters.removeValue(forKey: index) else { return }
        for waiter in list {
            waiter.continuation.resume(with: result)
        }
    }

    /// Caches `data`, evicting oldest beyond count/size bounds; the newest segment is always kept however large.
    private func storeInCache(index: Int, data: Data) {
        if let old = segmentCache.updateValue(data, forKey: index) {
            cachedBytes -= old.count
        } else {
            cacheOrder.append(index)
        }
        cachedBytes += data.count
        var evictions = 0
        while cacheOrder.count - evictions > 1,
              cacheOrder.count - evictions > maxCachedSegments || cachedBytes > maxCachedBytes {
            let evicted = cacheOrder[evictions]
            evictions += 1
            if let removed = segmentCache.removeValue(forKey: evicted) { cachedBytes -= removed.count }
        }
        cacheOrder.removeFirst(evictions)
    }
}
