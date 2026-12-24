// Optional model packs from VidCore's Hugging Face repo, kept out of the bundle for licensing/size:
// Apple Archives (LZFSE or LZMA) listed in manifest.json with size and SHA-256, verified and staged into Models/ or Shaders/.

import AppleArchive
import CryptoKit
import Foundation
import Observation
import System
import VidCoreEngine
import os

struct ModelPack: Codable, Identifiable, Hashable, Sendable {
    enum Destination: String, Codable, Sendable {
        /// Video/separation models (separation carries `.stems.json`).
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
    /// Top-level files/folders installed into `destination`.
    let items: [String]
    let archive: String
    let size: Int64
    let sha256: String
    /// Oldest VidCore that can use this pack (`"1.0-22"` or `"1.0"`); absent means any. Builds before 22
    /// compare only short version, and `"1.0"` sorts before `"1.0-22"`, keeping them out via build number.
    var minimumAppVersion: String?
    /// Extra purpose (`"stemSeparation"`); string not enum so unknown kinds read as ordinary packs.
    var kind: String?
    /// Display stems before download (`.stems.json` runs).
    var stems: [String]?
    /// Platforms served (`"macOS"`, `"iOS"`); absent means all.
    var platforms: [String]?

    static let stemSeparationKind = "stemSeparation"

    var isStemSeparation: Bool { kind == Self.stemSeparationKind }

    static var platform: String {
        #if os(iOS)
        "iOS"
        #else
        "macOS"
        #endif
    }

    var isForThisPlatform: Bool { platforms.map { $0.contains(Self.platform) } ?? true }

    /// Downloads-list label: "Model", "Shader" or "Stem separation model".
    var typeTitle: String {
        if isStemSeparation { return "Stem separation model" }
        return destination == .shaders ? "Shader" : "Model"
    }

    /// "Stems: Vocals, Instrumental" when listed.
    var stemsTitle: String? {
        guard let stems, !stems.isEmpty else { return nil }
        return "Stems: " + stems.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: ", ")
    }

    /// This build in `minimumAppVersion` form: `"1.0-22"`.
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short)-\(build)"
    }

    var isCompatible: Bool {
        guard let minimumAppVersion else { return true }
        return Self.appVersion.compare(minimumAppVersion, options: .numeric) != .orderedAscending
    }

    /// `minimumAppVersion` as About shows it: `"1.0 (22)"`.
    var minimumAppVersionTitle: String? {
        guard let minimumAppVersion else { return nil }
        let parts = minimumAppVersion.split(separator: "-", maxSplits: 1)
        return parts.count == 2 ? "\(parts[0]) (\(parts[1]))" : minimumAppVersion
    }
}

struct ModelPackManifest: Codable, Sendable {
    let packs: [ModelPack]

    /// Skips unreadable packs (e.g. later destination) rather than losing the list.
    init(from decoder: Decoder) throws {
        struct Skipped: Decodable {}
        var container = try decoder.container(keyedBy: CodingKeys.self).nestedUnkeyedContainer(forKey: .packs)
        var packs: [ModelPack] = []
        while !container.isAtEnd {
            if let pack = try? container.decode(ModelPack.self) {
                packs.append(pack)
            } else {
                _ = try container.decode(Skipped.self)
            }
        }
        self.packs = packs
    }
}

/// Installed pack record stored in support folder's `.model-packs.json`.
struct InstalledModelPack: Codable, Hashable, Sendable {
    let version: String
    let destination: ModelPack.Destination
    let items: [String]
    /// Survives manifest removal, so pack keeps a name; nil in older records.
    var title: String?
}

/// Installed pack absent from download list (withdrawn or list load failed).
struct UnlistedModelPack: Identifiable, Hashable, Sendable {
    let id: String
    let record: InstalledModelPack

    var title: String { record.title ?? record.items.joined(separator: ", ") }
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

/// Downloads/installs/removes model packs. Main-actor state; file work runs in `@concurrent` helpers;
/// only one operation per pack runs at a time.
@MainActor @Observable
final class ModelPackStore {
    static let shared = ModelPackStore()

    nonisolated static let repository = "ptaru/vidcore-models"
    nonisolated static let revision = "main"

    enum PackState: Equatable {
        case idle
        case downloading(fraction: Double)
        case installing
        /// Compiling separation model so first use starts at once.
        case preparing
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

    func owns(_ name: String, in destination: ModelPack.Destination) -> Bool {
        guard let top = name.split(separator: "/").first.map(String.init) else { return false }
        return installed.values.contains { $0.destination == destination && $0.items.contains(top) }
    }

    var unlisted: [UnlistedModelPack] { Self.unlisted(installed, manifest: manifest) }

    nonisolated static func unlisted(
        _ installed: [String: InstalledModelPack], manifest: [ModelPack]
    ) -> [UnlistedModelPack] {
        let listed = Set(manifest.map(\.id))
        return installed.filter { !listed.contains($0.key) }
            .map { UnlistedModelPack(id: $0.key, record: $0.value) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    nonisolated static func removableItems(
        of id: String, in installed: [String: InstalledModelPack]
    ) -> [String] {
        guard let record = installed[id] else { return [] }
        let others = installed.filter { $0.key != id && $0.value.destination == record.destination }
        let claimed = Set(others.values.flatMap(\.items))
        return record.items.filter { isSafeItemName($0) && !claimed.contains($0) }
    }

    /// Items the installed version of `pack` leaves behind when updated, other packs' items excepted.
    nonisolated static func supersededItems(
        of previous: InstalledModelPack?, by pack: ModelPack, in installed: [String: InstalledModelPack]
    ) -> [String] {
        guard let previous else { return [] }
        return removableItems(of: pack.id, in: installed).filter {
            previous.destination != pack.destination || !pack.items.contains($0)
        }
    }

    func hasUpdate(_ pack: ModelPack) -> Bool {
        guard let record = installed[pack.id], pack.isCompatible else { return false }
        return record.version != pack.version
    }

    /// Fetches manifest; installed packs stay usable on failure.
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
            manifest = decoded.packs.filter(\.isForThisPlatform)
            recordTitles()
            manifestError = nil
        } catch {
            manifestError = error.localizedDescription
            logger.error("Manifest fetch failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Backfills titles for packs installed before records kept them.
    private func recordTitles() {
        var changed = false
        for pack in manifest where installed[pack.id].map({ $0.title != pack.title }) == true {
            installed[pack.id]?.title = pack.title
            changed = true
        }
        if changed { writeInstalled() }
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
                let superseded = Self.supersededItems(of: previous, by: pack, in: installed)
                try await Self.install(pack, from: archive, replacing: previous, removing: superseded)
                installed[pack.id] = InstalledModelPack(
                    version: pack.version, destination: pack.destination, items: pack.items, title: pack.title)
                writeInstalled()
                if pack.isStemSeparation {
                    states[pack.id] = .preparing
                    await Self.prepareStemModels(in: pack)
                }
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

    /// Preloads each separation model as playback will; failure defers compilation to first playback.
    @concurrent nonisolated private static func prepareStemModels(in pack: ModelPack) async {
        let logger = Logger(subsystem: "VidCore", category: "ModelPacks")
        let models = StemModelLibrary.availableModels().filter { info in
            info.isUsable && pack.items.contains(info.name.split(separator: "/").first.map(String.init) ?? info.name)
        }
        for info in models {
            let start = ContinuousClock.now
            do {
                try await StemModelLibrary.prepare(info)
                logger.info("Prepared \(info.name, privacy: .public) in \((ContinuousClock.now - start).description, privacy: .public)")
            } catch {
                logger.error("Preparing \(info.name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func cancel(_ pack: ModelPack) {
        tasks[pack.id]?.cancel()
    }

    func remove(_ pack: ModelPack) { remove(id: pack.id) }

    func remove(id: String) {
        guard tasks[id] == nil, let record = installed[id] else { return }
        let directory = record.destination.directory
        for item in Self.removableItems(of: id, in: installed) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(item))
        }
        installed[id] = nil
        states[id] = .idle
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
        _ pack: ModelPack, from archive: URL, replacing previous: InstalledModelPack?, removing superseded: [String]
    ) async throws {
        try extract(pack, from: archive, replacing: previous, removing: superseded)
    }

    nonisolated private static func extract(
        _ pack: ModelPack, from archive: URL, replacing previous: InstalledModelPack?, removing superseded: [String]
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
            for item in superseded {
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
    /// Posted on main thread after pack install/remove.
    static let modelPacksDidChange = Notification.Name("VidCoreModelPacksDidChange")
}

/// Forwards download progress; immutable, safe for URLSession delegate queue.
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
