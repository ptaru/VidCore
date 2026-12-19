// Optional model packs kept out of the app bundle for licensing and size, downloaded from the
// VidCore Hugging Face repo. Each is an LZFSE Apple Archive listed in manifest.json with size
// and SHA-256, verified and staged before moving into Models/ or Shaders/.

import AppleArchive
import CryptoKit
import Foundation
import Observation
import System
import VidCoreEngine
import os

struct ModelPack: Codable, Identifiable, Hashable, Sendable {
    enum Destination: String, Codable, Sendable {
        case models, shaders

        var directory: URL {
            switch self {
            case .models: NeuralModelLibrary.directory
            case .shaders: UserShaderLibrary.directory
            }
        }
    }

    let id: String
    let title: String
    let summary: String
    let version: String
    let license: String
    let licenseURL: URL
    let homepage: URL
    let destination: Destination
    /// Top-level files or folders the archive installs into `destination`.
    let items: [String]
    let archive: String
    let size: Int64
    let sha256: String
    /// Oldest VidCore version (`CFBundleShortVersionString`) that can use this pack; absent means any.
    var minimumAppVersion: String?

    var isCompatible: Bool {
        guard let minimumAppVersion else { return true }
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return current.compare(minimumAppVersion, options: .numeric) != .orderedAscending
    }
}

struct ModelPackManifest: Codable, Sendable {
    let packs: [ModelPack]
}

/// Installed pack record, kept in the support folder's `.model-packs.json`.
struct InstalledModelPack: Codable, Hashable, Sendable {
    let version: String
    let destination: ModelPack.Destination
    let items: [String]
}

enum ModelPackError: LocalizedError {
    case badResponse(Int)
    case checksumMismatch
    case unsafeArchive
    case missingItem(String)

    var errorDescription: String? {
        switch self {
        case .badResponse(let status): "The server responded with status \(status)."
        case .checksumMismatch: "The download was damaged (checksum mismatch). Try again."
        case .unsafeArchive: "The archive contains files outside the pack."
        case .missingItem(let name): "The archive is missing \(name)."
        }
    }
}

/// Downloads, installs and removes model packs. Main-actor state; file work runs off the main
/// actor in `@concurrent` helpers. Only one operation per pack runs at a time.
@MainActor @Observable
final class ModelPackStore {
    static let shared = ModelPackStore()

    nonisolated static let repository = "ptaru/vidcore-models"
    nonisolated static let revision = "main"

    enum PackState: Equatable {
        case idle
        case downloading(fraction: Double)
        case installing
        case failed(String)
    }

    private(set) var manifest: [ModelPack] = []
    private(set) var installed: [String: InstalledModelPack] = [:]
    private(set) var states: [String: PackState] = [:]
    private(set) var isLoadingManifest = false
    private(set) var manifestError: String?

    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let logger = Logger(subsystem: "VidCore", category: "ModelPacks")

    private init() {
        installed = Self.readInstalled()
    }

    nonisolated static func fileURL(_ path: String) -> URL? {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(encoded)")
    }

    nonisolated private static var installedURL: URL {
        SupportDirectory.root.appendingPathComponent(".model-packs.json")
    }

    nonisolated private static func readInstalled() -> [String: InstalledModelPack] {
        (try? Data(contentsOf: installedURL))
            .flatMap { try? JSONDecoder().decode([String: InstalledModelPack].self, from: $0) } ?? [:]
    }

    private func writeInstalled() {
        do {
            try FileManager.default.createDirectory(at: SupportDirectory.root, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(installed).write(to: Self.installedURL, options: .atomic)
        } catch {
            logger.error("Could not record installed packs: \(error.localizedDescription, privacy: .public)")
        }
    }

    func state(of pack: ModelPack) -> PackState { states[pack.id] ?? .idle }

    func isInstalled(_ pack: ModelPack) -> Bool { installed[pack.id] != nil }

    /// Whether a path relative to Models/ or Shaders was installed by a pack.
    func owns(_ name: String, in destination: ModelPack.Destination) -> Bool {
        guard let top = name.split(separator: "/").first.map(String.init) else { return false }
        return installed.values.contains { $0.destination == destination && $0.items.contains(top) }
    }

    func hasUpdate(_ pack: ModelPack) -> Bool {
        guard let record = installed[pack.id], pack.isCompatible else { return false }
        return record.version != pack.version
    }

    /// Fetches the manifest. Installed packs stay usable when this fails.
    func refreshManifest() async {
        guard !isLoadingManifest else { return }
        isLoadingManifest = true
        defer { isLoadingManifest = false }
        installed = Self.readInstalled()
        do {
            guard let url = Self.fileURL("manifest.json") else {
                throw URLError(.badURL)
            }
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            try Self.check(response)
            let decoded = try JSONDecoder().decode(ModelPackManifest.self, from: data)
            manifest = decoded.packs
            manifestError = nil
        } catch {
            manifestError = error.localizedDescription
            logger.error("Manifest fetch failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func install(_ pack: ModelPack) {
        guard tasks[pack.id] == nil, pack.isCompatible else { return }
        states[pack.id] = .downloading(fraction: 0)
        tasks[pack.id] = Task {
            defer { tasks[pack.id] = nil }
            do {
                let archive = try await download(pack)
                defer { try? FileManager.default.removeItem(at: archive) }
                try Task.checkCancellation()
                states[pack.id] = .installing
                let previous = installed[pack.id]
                try await Self.install(pack, from: archive, replacing: previous)
                installed[pack.id] = InstalledModelPack(
                    version: pack.version, destination: pack.destination, items: pack.items)
                writeInstalled()
                states[pack.id] = .idle
                NotificationCenter.default.post(name: .modelPacksDidChange, object: nil)
            } catch is CancellationError {
                states[pack.id] = .idle
            } catch let error as URLError where error.code == .cancelled {
                states[pack.id] = .idle
            } catch {
                logger.error("Install of \(pack.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                states[pack.id] = .failed(error.localizedDescription)
            }
        }
    }

    func cancel(_ pack: ModelPack) {
        tasks[pack.id]?.cancel()
    }

    func remove(_ pack: ModelPack) {
        guard tasks[pack.id] == nil, let record = installed[pack.id] else { return }
        let directory = record.destination.directory
        for item in record.items where Self.isSafeItemName(item) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(item))
        }
        installed[pack.id] = nil
        states[pack.id] = .idle
        writeInstalled()
        NotificationCenter.default.post(name: .modelPacksDidChange, object: nil)
    }

    // MARK: - Download

    private func download(_ pack: ModelPack) async throws -> URL {
        let packID = pack.id
        let delegate = DownloadProgressDelegate { [weak self] written, expected in
            let total = expected > 0 ? expected : pack.size
            let fraction = total > 0 ? min(Double(written) / Double(total), 1) : 0
            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.states[packID] else { return }
                self.states[packID] = .downloading(fraction: fraction)
            }
        }
        guard let url = Self.fileURL(pack.archive) else {
            throw URLError(.badURL)
        }
        let (tempURL, response) = try await URLSession.shared.download(
            from: url, delegate: delegate)
        try Self.check(response)

        // The system deletes the temporary file once this returns to the run loop, so keep it.
        let staging = Self.stagingDirectory
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let archive = staging.appendingPathComponent("\(pack.id)-\(UUID().uuidString).aar")
        try FileManager.default.moveItem(at: tempURL, to: archive)

        let expected = pack.sha256.lowercased()
        guard try await Self.sha256(of: archive) == expected else {
            try? FileManager.default.removeItem(at: archive)
            throw ModelPackError.checksumMismatch
        }
        return archive
    }

    nonisolated private static func check(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ModelPackError.badResponse(http.statusCode)
        }
    }

    @concurrent nonisolated private static func sha256(of url: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Install

    nonisolated private static var stagingDirectory: URL {
        SupportDirectory.root.appendingPathComponent(".downloads", isDirectory: true)
    }

    nonisolated private static func isSafeItemName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }

    @concurrent nonisolated private static func install(
        _ pack: ModelPack, from archive: URL, replacing previous: InstalledModelPack?
    ) async throws {
        try extract(pack, from: archive, replacing: previous)
    }

    /// Extracts into a fresh staging folder, then swaps each top-level item into place.
    nonisolated private static func extract(
        _ pack: ModelPack, from archive: URL, replacing previous: InstalledModelPack?
    ) throws {
        let fm = FileManager.default
        guard pack.items.allSatisfy(isSafeItemName) else { throw ModelPackError.unsafeArchive }
        let staging = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        var unsafe = false
        let filter: ArchiveHeader.EntryFilter = { _, path, _ in
            if path.isAbsolute || path.components.contains(where: { $0.string == ".." }) {
                unsafe = true
                return .cancel
            }
            return .ok
        }
        try ArchiveByteStream.withFileStream(
            path: FilePath(archive.path), mode: .readOnly, options: [],
            permissions: FilePermissions(rawValue: 0o644)
        ) { file in
            try ArchiveByteStream.withDecompressionStream(readingFrom: file) { decompressed in
                try ArchiveStream.withDecodeStream(readingFrom: decompressed) { decoder in
                    try ArchiveStream.withExtractStream(
                        extractingTo: FilePath(staging.path), selectUsing: filter,
                        flags: [.ignoreOperationNotPermitted]
                    ) { extractor in
                        _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
                    }
                }
            }
        }
        if unsafe { throw ModelPackError.unsafeArchive }

        for item in pack.items where !fm.fileExists(atPath: staging.appendingPathComponent(item).path) {
            throw ModelPackError.missingItem(item)
        }

        let destination = pack.destination.directory
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        // Drop items an earlier version installed that this one no longer ships.
        if let previous {
            for item in previous.items where isSafeItemName(item) && !pack.items.contains(item) {
                try? fm.removeItem(at: previous.destination.directory.appendingPathComponent(item))
            }
        }
        for item in pack.items {
            let source = staging.appendingPathComponent(item)
            let target = destination.appendingPathComponent(item)
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: source)
            } else {
                try fm.moveItem(at: source, to: target)
            }
        }
    }
}

extension Notification.Name {
    /// Posted on the main thread after a model pack is installed or removed.
    static let modelPacksDidChange = Notification.Name("VidCoreModelPacksDidChange")
}

/// Forwards download progress; immutable, so safe to share with URLSession's delegate queue.
private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void

    init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {}
}
