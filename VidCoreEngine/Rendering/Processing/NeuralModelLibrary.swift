import Foundation
import os

/// A discoverable CoreML neural model, optionally paired with a sidecar `.metal` shader.
public struct NeuralModelInfo: Identifiable, Hashable, Sendable {
    /// Relative path from the models root (e.g. `"ArtCNN/ArtCNN_C4F32.mlmodelc"` or `"CuNNy/DS/CuNNy-4x32-DS.mlmodelc"`).
    public let name: String
    public let url: URL
    public let isBundled: Bool
    /// Optional companion `.metal` shader with the same stem in the same directory.
    public let companionShaderURL: URL?

    public var id: String { name }

    public var displayName: String {
        ((name as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    public var hasCompanionShader: Bool { companionShaderURL != nil }
}

/// Tree node mirroring the folder hierarchy of bundled and user models.
public enum NeuralModelNode: Identifiable, Hashable, Sendable {
    case folder(name: String, path: String, children: [NeuralModelNode])
    case model(NeuralModelInfo)

    public var id: String {
        switch self {
        case .folder(_, let path, _): return "folder:\(path)"
        case .model(let info): return "model:\(info.name)"
        }
    }
}

public enum NeuralModelLibrary {
    private static let logger = Logger(subsystem: "VidCore", category: "NeuralModels")
    private static let supportedExtensions: Set<String> = ["mlmodelc", "mlpackage", "mlmodel"]

    /// Folder for user-supplied CoreML models.
    public static var directory: URL {
        SupportDirectory.root.appendingPathComponent("Models", isDirectory: true)
    }

    public static func prepareDirectory(in directory: URL = directory) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private static func companionShader(for modelURL: URL) -> URL? {
        let candidate = modelURL.deletingPathExtension().appendingPathExtension("metal")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Recursively collects models under `root`, treating `.mlmodelc`/`.mlpackage` directories as leaves.
    private static func scan(root: URL, isBundled: Bool, into byName: inout [String: NeuralModelInfo]) {
        let fm = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath()
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let rootPath = resolvedRoot.standardizedFileURL.path
        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            if supportedExtensions.contains(ext) {
                let fullPath = url.standardizedFileURL.path
                let rel = fullPath.hasPrefix(rootPath + "/")
                    ? String(fullPath.dropFirst(rootPath.count + 1))
                    : url.lastPathComponent
                byName[rel] = NeuralModelInfo(
                    name: rel, url: url, isBundled: isBundled,
                    companionShaderURL: companionShader(for: url))
                enumerator.skipDescendants()
            }
        }
    }

    /// Available models (flat list): bundled `.mlmodelc` models plus user models in `directory`.
    public static func availableModels(in directory: URL = directory) -> [NeuralModelInfo] {
        var byName: [String: NeuralModelInfo] = [:]

        let bundle = Bundle(for: NeuralModelCache.self)
        if let modelsRoot = bundle.resourceURL?.appendingPathComponent("Models", isDirectory: true),
           FileManager.default.fileExists(atPath: modelsRoot.path) {
            scan(root: modelsRoot, isBundled: true, into: &byName)
        }

        // User models override bundled ones with the same relative path.
        scan(root: directory, isBundled: false, into: &byName)

        return byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func modelTree(in directory: URL = directory) -> [NeuralModelNode] {
        buildTree(from: availableModels(in: directory), prefix: "")
    }

    private static func buildTree(from models: [NeuralModelInfo], prefix: String) -> [NeuralModelNode] {
        var directModels: [NeuralModelInfo] = []
        var grouped: [String: [NeuralModelInfo]] = [:]

        for model in models {
            let remainder = prefix.isEmpty ? model.name : String(model.name.dropFirst(prefix.count))
            if let slash = remainder.firstIndex(of: "/") {
                let folder = String(remainder[..<slash])
                grouped[folder, default: []].append(model)
            } else {
                directModels.append(model)
            }
        }

        var nodes: [NeuralModelNode] = directModels
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            .map { .model($0) }

        for folder in grouped.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let folderPath = prefix + folder
            let children = buildTree(from: grouped[folder]!, prefix: folderPath + "/")
            nodes.append(.folder(name: folder, path: folderPath, children: children))
        }
        return nodes
    }
}
