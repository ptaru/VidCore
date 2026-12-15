@preconcurrency import CoreML
import CryptoKit
import Foundation
import os

enum NeuralModelError: LocalizedError {
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let reason): "The model isn't supported: \(reason)"
        }
    }
}

/// Compiled `.mlmodelc` bundles of user models in Caches, keyed by source path, sizes,
/// dates and OS version; entries are disposable and never touch the source. Compilation writes
/// to a temporary directory and renames into place, so racing compiles lose harmlessly.
enum NeuralModelCompilationCache {
    private static let logger = Logger(subsystem: "VidCore", category: "NeuralModels")

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VidCore/CompiledModels", isDirectory: true)
    }

    private static let cacheFormatVersion = "v2"
    private static let tempFallbackPrefix = "VidCoreCompiledModel-"
    private static let activeKeysLock = OSAllocatedUnfairLock(initialState: Set<String>())

    static func key(for source: URL) -> String {
        let manager = FileManager.default
        let resolved = source.standardizedFileURL.resolvingSymlinksInPath()
        let basePath = resolved.path
        var parts = [cacheFormatVersion, basePath, ProcessInfo.processInfo.operatingSystemVersionString]
        var files = [resolved]
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .creationDateKey, .isDirectoryKey]
        if let enumerator = manager.enumerator(at: resolved, includingPropertiesForKeys: keys) {
            files += enumerator.compactMap { $0 as? URL }
        }
        for file in files.sorted(by: { $0.path < $1.path }) {
            let relative = file.path.hasPrefix(basePath)
                ? String(file.path.dropFirst(basePath.count))
                : file.lastPathComponent
            do {
                let values = try file.resourceValues(forKeys: Set(keys))
                let size = values.fileSize ?? -1
                let mtime = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
                let ctime = values.creationDate?.timeIntervalSinceReferenceDate ?? 0
                parts.append("\(relative):\(values.isDirectory == true ? "d" : "f"):\(size):\(String(format: "%.6f", mtime)):\(String(format: "%.6f", ctime))")
            } catch {
                // Unreadable: a key no later read matches, so the model compiles afresh.
                parts.append("\(relative):\(UUID().uuidString)")
            }
        }
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The compiled model for `source`, compiling it unless a current entry exists.
    /// `replacing` names a damaged entry to discard first.
    static func compiled(
        _ source: URL, replacing damaged: URL? = nil, cacheDirectory: URL = directory
    ) async throws -> URL {
        let manager = FileManager.default
        let cacheKey = key(for: source)
        activeKeysLock.withLock { _ = $0.insert(cacheKey) }
        let entry = cacheDirectory.appendingPathComponent("\(cacheKey).mlmodelc", isDirectory: true)
        if let damaged { remove(damaged) }
        if manager.fileExists(atPath: entry.path) { return entry }
        let compiled = try await MLModel.compileModel(at: source)
        var movedOrCopied = false
        defer { if !movedOrCopied, manager.fileExists(atPath: compiled.path) { remove(compiled) } }
        do {
            try manager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try manager.moveItem(at: compiled, to: entry)
            movedOrCopied = true
        } catch where manager.fileExists(atPath: entry.path) {
            // Another load cached it first; defer cleans up `compiled`.
        } catch {
            // No cache: keep a named fallback in temp so `prune` can clean it up later.
            let fallback = manager.temporaryDirectory.appendingPathComponent("\(tempFallbackPrefix)\(UUID().uuidString).mlmodelc")
            try manager.moveItem(at: compiled, to: fallback)
            movedOrCopied = true
            return fallback
        }
        return entry
    }

    /// Removes bundles whose key is not in `keeping` (always preserving those in use) and
    /// leftover temporary fallback bundles.
    static func prune(keeping activeKeys: Set<String>, in cacheDirectory: URL = directory) {
        let protected = activeKeysLock.withLock { activeKeys.union($0) }
        let manager = FileManager.default
        do {
            let items = try manager.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)
            for item in items where item.pathExtension.lowercased() == "mlmodelc" {
                let stem = item.deletingPathExtension().lastPathComponent
                if !protected.contains(stem) { remove(item) }
            }
        } catch {
        }
        do {
            let tempItems = try manager.contentsOfDirectory(at: manager.temporaryDirectory, includingPropertiesForKeys: nil)
            for item in tempItems where item.lastPathComponent.hasPrefix(tempFallbackPrefix) {
                remove(item)
            }
        } catch {
        }
    }

    private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.warning("Could not remove compiled model \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
