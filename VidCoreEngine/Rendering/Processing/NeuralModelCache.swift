@preconcurrency import CoreML
import Foundation
import os

/// Background-loading cache of compiled `MLModel` instances.
/// Sendable: models, pending loads and waiters live in `state`.
final class NeuralModelCache: @unchecked Sendable {
    private static let logger = Logger(subsystem: "VidCore", category: "NeuralModels")

    private enum Entry {
        case loading(generation: UInt64)
        case ready(MLModel, fingerprint: String, sourceURL: URL)
        case failed(String)
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var companionShaders: [String: URL] = [:]
        var loadHandler: (@Sendable (String) -> Void)?
        /// Callers of `loadedModel` waiting for a key to finish loading.
        var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
        /// Monotonic generation bumped on invalidation to fence in-flight loads.
        var generation: UInt64 = 0
        var prunedCache = false
    }

    private let directory: URL
    private let fallbacksFile: URL
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(directory: URL = NeuralModelLibrary.directory,
         fallbacksFile: URL = NeuralModelComputeUnitFallbacks.defaultFile) {
        self.directory = directory
        self.fallbacksFile = fallbacksFile
    }

    func setLoadHandler(_ handler: @escaping @Sendable (String) -> Void) {
        state.withLock { $0.loadHandler = handler }
    }

    /// Returns a ready `MLModel` for `name`, or starts loading/compiling it in the background.
    /// `computeUnits` other than `.all` load a separate instance, such as a GPU one to run
    /// beside the Neural Engine.
    func model(named name: String, computeUnits: MLComputeUnits = .all) -> MLModel? {
        let key = computeUnits == .all ? name : "\(name)|\(computeUnits.rawValue)"
        let loadGeneration: UInt64? = state.withLock { state in
            switch state.entries[key] {
            case .ready: return nil
            case .loading, .failed: return nil
            case nil:
                state.generation &+= 1
                let gen = state.generation
                state.entries[key] = .loading(generation: gen)
                return gen
            }
        }
        if let loadGeneration {
            let directory = self.directory
            let fallbacksFile = self.fallbacksFile
            Task.detached { [state] in
                let result: Result<(MLModel, String, URL), Error>
                var availableURLsForPrune: [URL] = []
                do {
                    let available = NeuralModelLibrary.availableModels(in: directory)
                    availableURLsForPrune = available.map(\.url)
                    guard let info = available.first(where: { $0.name == name }) else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    state.withLock { state in
                        if case .loading(let gen) = state.entries[key], gen == loadGeneration {
                            state.companionShaders[name] = info.companionShaderURL
                        }
                    }
                    let fingerprint = NeuralModelCompilationCache.key(for: info.url)
                    let isCompiled = info.url.pathExtension.lowercased() == "mlmodelc"
                    var compiledURL = isCompiled ? info.url : try await NeuralModelCompilationCache.compiled(info.url)
                    // A model that failed on `.all` before (same file, same OS) skips straight
                    // to `.cpuAndGPU`.
                    let knownFallback = computeUnits == .all
                        && NeuralModelComputeUnitFallbacks.needsFallback(fingerprint, file: fallbacksFile)
                    let config = MLModelConfiguration()
                    config.computeUnits = knownFallback ? .cpuAndGPU : computeUnits
                    func load() throws -> MLModel {
                        do {
                            return try MLModel(contentsOf: compiledURL, configuration: config)
                        } catch where config.computeUnits == .all {
                            // The same model on the GPU, not a substitute.
                            Self.logger.warning("CoreML model \(name, privacy: .public) failed on .all (\(error.localizedDescription, privacy: .public)); falling back to .cpuAndGPU")
                            config.computeUnits = .cpuAndGPU
                            let model = try MLModel(contentsOf: compiledURL, configuration: config)
                            NeuralModelComputeUnitFallbacks.record(fingerprint, file: fallbacksFile)
                            return model
                        }
                    }
                    if knownFallback {
                        Self.logger.info("CoreML model \(name, privacy: .public) loads on .cpuAndGPU (remembered fallback)")
                    }
                    let loaded: MLModel
                    do {
                        loaded = try load()
                    } catch where !isCompiled {
                        // A damaged cache entry: compile again once.
                        Self.logger.warning("Recompiling CoreML model \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        config.computeUnits = knownFallback ? .cpuAndGPU : computeUnits
                        compiledURL = try await NeuralModelCompilationCache.compiled(info.url, replacing: compiledURL)
                        loaded = try load()
                    }
                    // Only a model the runner can drive is offered as loaded.
                    if let problem = NeuralModelRunner.incompatibility(of: loaded) {
                        throw NeuralModelError.unsupported(problem)
                    }
                    // Pay the cold first prediction here, off the render thread and before
                    // playback gets the model, so the first frame doesn't spike.
                    NeuralModelRunner.warmUp(loaded, name: name)
                    result = .success((loaded, fingerprint, info.url))
                } catch {
                    Self.logger.error("Failed to load CoreML model \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    result = .failure(error)
                }
                let prunableURLs = availableURLsForPrune
                let (handler, waiters, shouldPrune, cachedFingerprints) = state.withLock { state -> ((@Sendable (String) -> Void)?, [CheckedContinuation<Void, Never>], Bool, [String]) in
                    // Fence against invalidation or replacement while this load was in flight.
                    guard case .loading(let currentGen) = state.entries[key], currentGen == loadGeneration else {
                        return (nil, [], false, [])
                    }
                    switch result {
                    case .success(let (model, fingerprint, sourceURL)):
                        state.entries[key] = .ready(model, fingerprint: fingerprint, sourceURL: sourceURL)
                    case .failure(let error):
                        state.entries[key] = .failed(error.localizedDescription)
                    }
                    let prune = !state.prunedCache && !prunableURLs.isEmpty
                    if prune { state.prunedCache = true }
                    let fingerprints: [String] = state.entries.values.compactMap { entry in
                        if case .ready(_, let fp, _) = entry { return fp }
                        return nil
                    }
                    return (state.loadHandler, state.waiters.removeValue(forKey: key) ?? [], prune, fingerprints)
                }
                if shouldPrune {
                    var activeKeys = Set(cachedFingerprints)
                    for url in prunableURLs where url.pathExtension.lowercased() != "mlmodelc" {
                        activeKeys.insert(NeuralModelCompilationCache.key(for: url))
                    }
                    NeuralModelCompilationCache.prune(keeping: activeKeys)
                }
                handler?(name)
                for waiter in waiters { waiter.resume() }
            }
        }
        return state.withLock {
            if case .ready(let model, _, _) = $0.entries[key] { return model }
            return nil
        }
    }

    /// Drops cached in-memory entries for `name` (across all compute-unit variants).
    func invalidate(named name: String) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.generation &+= 1
            let keys = state.entries.keys.filter { $0 == name || $0.hasPrefix("\(name)|") }
            var resumed: [CheckedContinuation<Void, Never>] = []
            for key in keys {
                state.entries.removeValue(forKey: key)
                resumed += state.waiters.removeValue(forKey: key) ?? []
            }
            state.companionShaders.removeValue(forKey: name)
            return resumed
        }
        for waiter in waiters { waiter.resume() }
    }

    func invalidateAll() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.generation &+= 1
            state.entries.removeAll()
            state.companionShaders.removeAll()
            let resumed = state.waiters.values.flatMap { $0 }
            state.waiters.removeAll()
            return resumed
        }
        for waiter in waiters { waiter.resume() }
    }

    func companionShaderURL(named name: String) -> URL? {
        state.withLock { $0.companionShaders[name] }
    }

    func error(named name: String) -> String? {
        state.withLock { if case .failed(let message) = $0.entries[name] { return message }; return nil }
    }

    /// Loads `name` (compiling if needed) and waits for success or failure, for callers
    /// such as export that must not run without it. Revalidates against the on-disk source.
    func load(named name: String, computeUnits: MLComputeUnits = .all) async -> Bool {
        let key = computeUnits == .all ? name : "\(name)|\(computeUnits.rawValue)"
        let existing: (fingerprint: String, sourceURL: URL)? = state.withLock {
            if case .ready(_, let fingerprint, let sourceURL) = $0.entries[key] {
                return (fingerprint, sourceURL)
            }
            return nil
        }
        if let existing {
            let current = NeuralModelCompilationCache.key(for: existing.sourceURL)
            if current == existing.fingerprint { return true }
            invalidate(named: name)
        }
        if model(named: name, computeUnits: computeUnits) != nil { return true }
        // The model stays in the cache; waiters only learn that loading settled.
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state in
                guard case .loading = state.entries[key] else { return false }
                state.waiters[key, default: []].append(continuation)
                return true
            }
            if !waits { continuation.resume() }
        }
        return model(named: name, computeUnits: computeUnits) != nil
    }
}
