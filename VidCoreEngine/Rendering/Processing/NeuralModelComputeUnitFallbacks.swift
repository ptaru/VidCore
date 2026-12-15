import Foundation
import os

/// Fingerprints (`NeuralModelCompilationCache.key(for:)`) of models that failed on `.all`,
/// remembered in a Caches plist so later launches go straight to `.cpuAndGPU`. A changed model
/// or OS changes the fingerprint and retries `.all`; losing the store costs one failed load.
enum NeuralModelComputeUnitFallbacks {
    private static let logger = Logger(subsystem: "VidCore", category: "NeuralModels")
    /// Old fingerprints beyond this many are dropped, oldest first.
    static let limit = 64
    /// Serialises read-modify-write of the file within the process.
    private static let fileLock = OSAllocatedUnfairLock()

    static var defaultFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VidCore/ComputeUnitFallbacks.plist")
    }

    static func needsFallback(_ fingerprint: String, file: URL = defaultFile) -> Bool {
        fileLock.withLock { read(file).contains(fingerprint) }
    }

    static func record(_ fingerprint: String, file: URL = defaultFile) {
        fileLock.withLock {
            var entries = read(file).filter { $0 != fingerprint }
            entries.append(fingerprint)
            if entries.count > limit { entries.removeFirst(entries.count - limit) }
            do {
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
                try data.write(to: file, options: .atomic)
            } catch {
                logger.warning("Could not save the CoreML compute-unit fallback: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func read(_ file: URL) -> [String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        do {
            let data = try Data(contentsOf: file)
            return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String] ?? []
        } catch {
            // Unreadable: treated as empty, so models try `.all` again.
            logger.warning("Could not read the CoreML compute-unit fallbacks: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }
}
