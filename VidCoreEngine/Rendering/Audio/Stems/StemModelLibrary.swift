import Foundation
import MediaCore
import os

/// A source-separation model in the Models folder: a Core ML model with a `.stems.json` manifest beside it.
public struct StemModelInfo: Identifiable, Hashable, Sendable {
    /// Path relative to the Models folder, e.g. `"VocalSplit/VocalSplit.mlpackage"`.
    public let name: String
    public let url: URL
    public let manifestURL: URL
    /// Nil when the manifest is missing or invalid; `problem` says why.
    public let manifest: StemModelManifest?
    public let problem: String?

    public var id: String { name }

    public var displayName: String {
        manifest?.title ?? ((name as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    public var isUsable: Bool { manifest != nil }
}

/// Which compute units a separation model runs on. The apps leave it to the manifest; `vidcore-cli` can override it.
public enum StemComputePreference: String, CaseIterable, Sendable {
    /// What the model's manifest asks for, else all units.
    case automatic
    case neuralEngine
    case gpu
    case cpu
}

public enum StemModelLibrary {
    private static let extensions: Set<String> = ["mlpackage", "mlmodelc", "mlmodel"]

    /// Shared Models folder; `.stems.json` beside a model marks a separation model (`NeuralModelLibrary` skips them).
    public static var directory: URL { NeuralModelLibrary.directory }

    public static func hasManifest(_ modelURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: StemModelManifest.manifestURL(forModel: modelURL).path)
    }

    public static func prepareDirectory(in directory: URL = directory) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            StemSeparator.logger.error("Could not create \(directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Finds separation models recursively under `directory` (blocking file work: call off the main actor).
    public static func availableModels(in directory: URL = directory) -> [StemModelInfo] {
        let root = directory.resolvingSymlinksInPath()
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }
        let rootPath = root.standardizedFileURL.path
        var models: [StemModelInfo] = []
        for case let url as URL in enumerator where extensions.contains(url.pathExtension.lowercased()) {
            enumerator.skipDescendants()
            let path = url.standardizedFileURL.path
            let name = path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : url.lastPathComponent
            let manifestURL = StemModelManifest.manifestURL(forModel: url)
            // Without a manifest it is a video model.
            guard FileManager.default.fileExists(atPath: manifestURL.path) else { continue }
            var manifest: StemModelManifest?
            var problem: String?
            do {
                manifest = try StemModelManifest.load(from: manifestURL)
            } catch let error as DecodingError {
                problem = "The manifest could not be read: \(Self.describe(error))"
            } catch {
                problem = error.localizedDescription
            }
            models.append(StemModelInfo(name: name, url: url, manifestURL: manifestURL, manifest: manifest, problem: problem))
        }
        return models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, _): "missing \(key.stringValue)."
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            "\(context.codingPath.map(\.stringValue).joined(separator: ".")): \(context.debugDescription)"
        @unknown default: error.localizedDescription
        }
    }
}

extension StemModelLibrary {
    /// Loads `info` once to warm Core ML's caches (first Neural Engine compile takes tens of seconds).
    public static func prepare(_ info: StemModelInfo) async throws {
        _ = try await StemSeparationModel.load(info, preference: .automatic)
    }
}
