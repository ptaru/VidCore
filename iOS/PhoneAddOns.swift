import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VidCoreEngine

/// Sendable to cross back from `@concurrent` import helpers.
struct PhoneAddOnImportResult: Sendable {
    var imported: [String] = []
    var failures: [String] = []

    var failureMessage: String? {
        failures.isEmpty ? nil : failures.joined(separator: "\n")
    }
}

/// File work runs off the main actor in `@concurrent` helpers so large models never block the interface.
enum PhoneAddOnInstaller {
    struct Lists: Sendable {
        var models: [NeuralModelInfo]
        var stemModels: [StemModelInfo]
        var shaders: [UserShaderInfo]
        var luts: [String]
    }

    private static let modelExtensions: Set<String> = ["mlpackage", "mlmodelc", "mlmodel"]
    private static let shaderExtensions: Set<String> = ["metal"]
    private static let lutExtensions: Set<String> = ["cube"]

    static func topLevelNames(for urls: [URL]) -> [String] {
        urls.map(\.lastPathComponent)
    }

    @concurrent static func scan() async -> Lists {
        NeuralModelLibrary.prepareDirectory()
        UserShaderLibrary.prepareDirectory()
        CalibrationLUTLibrary.prepareDirectory()
        return Lists(
            models: NeuralModelLibrary.availableModels(),
            stemModels: StemModelLibrary.availableModels(),
            shaders: UserShaderLibrary.availableShaders(),
            luts: CalibrationLUTLibrary.availableLUTs()
        )
    }

    @concurrent static func importModels(_ urls: [URL]) async -> PhoneAddOnImportResult {
        var result = PhoneAddOnImportResult()
        let folder = NeuralModelLibrary.directory
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            result.failures.append("Couldn’t prepare the Models folder: \(error.localizedDescription)")
            return result
        }
        for source in urls {
            let name = source.lastPathComponent
            // A separation model's manifest travels beside it.
            let isStemManifest = name.lowercased().hasSuffix(".stems.json")
            guard isStemManifest || modelExtensions.contains(source.pathExtension.lowercased()) else {
                result.failures.append(
                    "“\(name)” isn’t a Core ML model (.mlpackage, .mlmodelc or .mlmodel) or a .stems.json manifest.")
                continue
            }
            do {
                try withSecurityScope(source) {
                    try withStaging { staging in
                        let staged = try copyForImport(source, named: name, into: staging)
                        try installItem(staged, at: folder.appendingPathComponent(name))
                    }
                }
                result.imported.append(name)
            } catch {
                result.failures.append("Couldn’t import “\(name)”: \(error.localizedDescription)")
            }
        }
        return result
    }

    /// Imports a folder's nested model hierarchy (e.g. `CuNNy/DS/…` under Models).
    @concurrent static func importModelFolder(_ url: URL) async -> PhoneAddOnImportResult {
        let name = url.lastPathComponent
        if modelExtensions.contains(url.pathExtension.lowercased()) {
            // A package chosen through the folder picker is a model on its own.
            return await importModels([url])
        }
        var result = PhoneAddOnImportResult()
        do {
            try withSecurityScope(url) {
                guard isDirectory(url) else { throw PhoneAddOnInstallerError.notAFolder(name) }
                try withStaging { staging in
                    let root = url.standardizedFileURL
                    let rootPath = root.path
                    guard let enumerator = FileManager.default.enumerator(
                        at: root,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    ) else {
                        throw PhoneAddOnInstallerError.unreadableFolder(name)
                    }
                    var modelRelatives: [String] = []
                    for case let fileURL as URL in enumerator {
                        guard modelExtensions.contains(fileURL.pathExtension.lowercased()) else { continue }
                        let fullPath = fileURL.standardizedFileURL.path
                        let relative = fullPath.hasPrefix(rootPath + "/")
                            ? String(fullPath.dropFirst(rootPath.count + 1))
                            : fileURL.lastPathComponent
                        modelRelatives.append(relative)
                        // Keep .mlpackage and .mlmodelc folders as single leaves.
                        enumerator.skipDescendants()
                    }
                    guard !modelRelatives.isEmpty else {
                        throw PhoneAddOnInstallerError.noModelsInFolder(name)
                    }

                    // Bring matching companion shaders and separation manifests along with their models.
                    var relatives = modelRelatives
                    let fm = FileManager.default
                    for modelRelative in modelRelatives {
                        let base = (modelRelative as NSString).deletingPathExtension
                        for companionRelative in [base + ".metal", base + ".stems.json"] {
                            let companionSource = root.appendingPathComponent(companionRelative)
                            if fm.fileExists(atPath: companionSource.path),
                               !relatives.contains(companionRelative) {
                                relatives.append(companionRelative)
                            }
                        }
                    }

                    let stagedRoot = staging.appendingPathComponent(name, isDirectory: true)
                    for relative in relatives {
                        let source = root.appendingPathComponent(relative)
                        let target = stagedRoot.appendingPathComponent(relative)
                        try fm.createDirectory(
                            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.copyItem(at: source, to: target)
                    }
                    let destination = NeuralModelLibrary.directory
                        .appendingPathComponent(name, isDirectory: true)
                    try installItem(stagedRoot, at: destination)
                }
            }
            result.imported.append(name)
        } catch {
            result.failures.append("Couldn’t import “\(name)”: \(error.localizedDescription)")
        }
        return result
    }

    @concurrent static func importShaders(_ urls: [URL]) async -> PhoneAddOnImportResult {
        UserShaderLibrary.prepareDirectory()
        return importFiles(
            urls,
            into: UserShaderLibrary.directory,
            extensions: shaderExtensions,
            description: ".metal shader"
        )
    }

    @concurrent static func importLUTs(_ urls: [URL]) async -> PhoneAddOnImportResult {
        CalibrationLUTLibrary.prepareDirectory()
        return importFiles(
            urls,
            into: CalibrationLUTLibrary.directory,
            extensions: lutExtensions,
            description: ".cube LUT"
        )
    }

    /// Copies a `.metal` file beside `model` with the model's stem so `companionShaderURL` finds it.
    @concurrent static func installCompanionShader(
        from source: URL, for model: NeuralModelInfo
    ) async -> String? {
        let name = source.lastPathComponent
        guard source.pathExtension.lowercased() == "metal" else {
            return "“\(name)” isn’t a .metal shader."
        }
        guard FileManager.default.fileExists(atPath: model.url.path) else {
            return "“\(model.displayName)” is no longer installed."
        }
        do {
            try withSecurityScope(source) {
                guard !isDirectory(source) else {
                    throw PhoneAddOnInstallerError.notAFile(name, expected: ".metal shader")
                }
                try withStaging { staging in
                    let destination = model.url.deletingPathExtension().appendingPathExtension("metal")
                    let staged = try copyForImport(
                        source, named: destination.lastPathComponent, into: staging)
                    try installItem(staged, at: destination)
                }
            }
            return nil
        } catch {
            return "Couldn’t add the companion shader for “\(model.displayName)”: \(error.localizedDescription)"
        }
    }

    /// Deletes a user model and its companion shader; bundled models and the Shaders folder are never touched.
    @concurrent static func deleteModel(_ info: NeuralModelInfo) async -> String? {
        let fm = FileManager.default
        var errors: [String] = []
        if fm.fileExists(atPath: info.url.path) {
            do {
                try fm.removeItem(at: info.url)
            } catch {
                errors.append("“\(info.url.lastPathComponent)” couldn’t be deleted: \(error.localizedDescription)")
            }
        }
        if let companion = info.companionShaderURL, fm.fileExists(atPath: companion.path) {
            do {
                try fm.removeItem(at: companion)
            } catch {
                errors.append("Its companion shader couldn’t be deleted: \(error.localizedDescription)")
            }
        }
        return errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    @concurrent static func deleteItem(at url: URL) async -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        do {
            try fm.removeItem(at: url)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - File helpers

    private static func importFiles(
        _ urls: [URL], into folder: URL, extensions: Set<String>, description: String
    ) -> PhoneAddOnImportResult {
        var result = PhoneAddOnImportResult()
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            result.failures.append("Couldn’t prepare the destination folder: \(error.localizedDescription)")
            return result
        }
        for source in urls {
            let name = source.lastPathComponent
            guard extensions.contains(source.pathExtension.lowercased()) else {
                result.failures.append("“\(name)” isn’t a \(description).")
                continue
            }
            do {
                try withSecurityScope(source) {
                    guard !isDirectory(source) else {
                        throw PhoneAddOnInstallerError.notAFile(name, expected: description)
                    }
                    try withStaging { staging in
                        let staged = try copyForImport(source, named: name, into: staging)
                        try installItem(staged, at: folder.appendingPathComponent(name))
                    }
                }
                result.imported.append(name)
            } catch {
                result.failures.append("Couldn’t import “\(name)”: \(error.localizedDescription)")
            }
        }
        return result
    }

    private static func withSecurityScope<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    private static func withStaging<T>(_ body: (URL) throws -> T) throws -> T {
        let fm = FileManager.default
        let root = SupportDirectory.root.appendingPathComponent(".imports", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        return try body(staging)
    }

    private static func copyForImport(_ source: URL, named name: String, into staging: URL) throws -> URL {
        let staged = staging.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: staged)
        return staged
    }

    /// Moves a staged item into place, keeping a backup of the old item until the swap succeeds.
    private static func installItem(_ staged: URL, at destination: URL) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            let backup = parent.appendingPathComponent(
                ".\(destination.lastPathComponent).backup-\(UUID().uuidString)")
            try fm.moveItem(at: destination, to: backup)
            do {
                try fm.moveItem(at: staged, to: destination)
            } catch {
                try? fm.moveItem(at: backup, to: destination)
                throw error
            }
            try? fm.removeItem(at: backup)
        } else {
            try fm.moveItem(at: staged, to: destination)
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }
}

private enum PhoneAddOnInstallerError: LocalizedError {
    case notAFolder(String)
    case unreadableFolder(String)
    case noModelsInFolder(String)
    case notAFile(String, expected: String)

    var errorDescription: String? {
        switch self {
        case .notAFolder(let name):
            "“\(name)” isn’t a folder."
        case .unreadableFolder(let name):
            "Couldn’t read the contents of “\(name)”."
        case .noModelsInFolder(let name):
            "No Core ML models (.mlpackage, .mlmodelc or .mlmodel) were found in “\(name)”."
        case .notAFile(let name, let expected):
            "“\(name)” is a folder, not a \(expected)."
        }
    }
}

struct PhoneAddOnsSettingsView: View {
    @State private var store = ModelPackStore.shared
    @State private var models: [NeuralModelInfo] = []
    @State private var shaders: [UserShaderInfo] = []
    @State private var luts: [String] = []
    @State private var errorMessage: String?
    @State private var pendingRemoval: PendingRemoval?
    @State private var importMode: ImportMode?
    @State private var isImporting = false
    @State private var companionTarget: NeuralModelInfo?
    @State private var isImportingFiles = false
    @State private var reloadGeneration = 0

    private enum ImportMode: Sendable, Equatable {
        case modelFiles
        case modelFolder
        case shaderFiles
        case lutFiles
        case companionShader

        var allowedContentTypes: [UTType] {
            switch self {
            case .modelFiles:
                [AddOnContentTypes.mlpackage, AddOnContentTypes.mlmodelc, AddOnContentTypes.mlmodel, .json]
            case .modelFolder:
                [.folder]
            case .shaderFiles, .companionShader:
                [AddOnContentTypes.metal]
            case .lutFiles:
                [AddOnContentTypes.cube]
            }
        }

        var allowsMultipleSelection: Bool {
            switch self {
            case .modelFiles, .shaderFiles, .lutFiles:
                true
            case .modelFolder, .companionShader:
                false
            }
        }
    }

    private enum AddOnContentTypes {
        static var mlpackage: UTType {
            UTType("com.apple.coreml.mlpackage")
                ?? UTType(filenameExtension: "mlpackage") ?? .package
        }

        static var mlmodelc: UTType {
            UTType("com.apple.coreml.mlmodelc")
                ?? UTType(filenameExtension: "mlmodelc") ?? .package
        }

        static var mlmodel: UTType {
            UTType("com.apple.coreml.model")
                ?? UTType(filenameExtension: "mlmodel") ?? .data
        }

        static var metal: UTType {
            UTType("com.apple.metal") ?? UTType(filenameExtension: "metal") ?? .data
        }

        static var cube: UTType {
            UTType("com.apple.videoapps.cube") ?? UTType(filenameExtension: "cube") ?? .data
        }
    }

    private enum PendingRemoval {
        case model(NeuralModelInfo)
        case stemModel(StemModelInfo)
        case shader(UserShaderInfo)
        case lut(String)
        case pack(ModelPack)
        case unlistedPack(UnlistedModelPack)
    }

    private var bundledModels: [NeuralModelInfo] {
        models.filter(\.isBundled)
    }

    private var userModels: [NeuralModelInfo] {
        models.filter { !$0.isBundled && !store.owns($0.name, in: .models) }
    }

    @State private var stemModels: [StemModelInfo] = []

    private var userStemModels: [StemModelInfo] {
        stemModels.filter { !store.owns($0.name, in: .models) }
    }

    private var bundledShaders: [UserShaderInfo] {
        shaders.filter { UserShaderLibrary.bundledShaderNames.contains($0.name) }
    }

    private var userShaders: [UserShaderInfo] {
        shaders.filter {
            !UserShaderLibrary.bundledShaderNames.contains($0.name)
                && !store.owns($0.name, in: .shaders)
        }
    }

    var body: some View {
        Form {
            if isImportingFiles {
                Section {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Importing…").foregroundStyle(.secondary)
                    }
                }
            }
            downloadsSection
            unlistedSection
            bundledModelsSection
            yourModelsSection
            bundledShadersSection
            yourShadersSection
            lutsSection
        }
        .task { await store.refreshManifest() }
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .modelPacksDidChange)) { _ in
            Task { await reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await reload() }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: importMode?.allowedContentTypes ?? [.item],
            allowsMultipleSelection: importMode?.allowsMultipleSelection ?? false
        ) { result in
            handleImportResult(result)
        }
        .confirmationDialog(
            removalTitle,
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { removal in
            Button(removalActionTitle(removal), role: .destructive) {
                performRemoval(removal)
            }
            Button("Cancel", role: .cancel) {}
        } message: { removal in
            Text(removalMessage(removal))
        }
        .alert(
            "Add-ons",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Downloads

    private var downloadsSection: some View {
        Section {
            if store.manifest.isEmpty {
                manifestPlaceholder
            } else {
                ForEach(store.manifest) { pack in
                    packRow(pack)
                }
                if let error = store.manifestError {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Couldn’t refresh the add-on list", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Button {
                Task { await store.refreshManifest() }
            } label: {
                HStack(spacing: 8) {
                    if store.isLoadingManifest {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(store.isLoadingManifest ? "Checking for Updates…" : "Check for Updates")
                }
            }
            .disabled(store.isLoadingManifest)
        } header: {
            Text("Downloads")
        } footer: {
            Text("Add-ons are downloaded from Hugging Face (\(ModelPackStore.repository)) and keep their own licences. Each download is checked before it is installed.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var unlistedSection: some View {
        if !store.isLoadingManifest, !store.unlisted.isEmpty {
            Section {
                ForEach(store.unlisted) { pack in
                    HStack(spacing: 12) {
                        Text(pack.title)
                        Spacer(minLength: 0)
                        Button("Remove", role: .destructive) {
                            pendingRemoval = .unlistedPack(pack)
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }
                }
            } header: {
                Text("Other Installed Add-ons")
            } footer: {
                Text("Installed add-ons that aren’t in the download list.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var manifestPlaceholder: some View {
        if store.isLoadingManifest {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading available add-ons…").foregroundStyle(.secondary)
            }
        } else if let error = store.manifestError {
            VStack(alignment: .leading, spacing: 4) {
                Label("Couldn’t load the add-on list", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text("No add-ons available.").foregroundStyle(.secondary)
        }
    }

    private func packRow(_ pack: ModelPack) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(pack.title)
                    .font(.headline)
                if store.isInstalled(pack) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel("Installed")
                }
                Spacer(minLength: 0)
            }
            Text(pack.summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let stems = pack.stemsTitle {
                Text(stems)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Version \(pack.version) · \(pack.typeTitle) · \(ByteCountFormatter.string(fromByteCount: pack.size, countStyle: .file))")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Link(
                    pack.license.isEmpty ? "Licence" : "Licence: \(pack.license)",
                    destination: pack.licenseURL)
                Link("Homepage", destination: pack.homepage)
            }
            .font(.caption)
            .buttonStyle(.borderless)
            if store.isInstalled(pack) {
                Text("Installed files: \(pack.items.joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !pack.isCompatible, let minimum = pack.minimumAppVersionTitle {
                Text(store.isInstalled(pack)
                     ? "VidCore \(minimum) or later is needed for the latest version."
                     : "Requires VidCore \(minimum) or later.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if case .failed(let message) = store.state(of: pack) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            packActions(pack)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func packActions(_ pack: ModelPack) -> some View {
        switch store.state(of: pack) {
        case .downloading(let fraction):
            HStack(spacing: 10) {
                ProgressView(value: fraction)
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 40, alignment: .trailing)
                Button("Cancel", role: .cancel) {
                    store.cancel(pack)
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 2)
        case .installing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Installing…").font(.callout).foregroundStyle(.secondary)
            }
        case .preparing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Preparing…").font(.callout).foregroundStyle(.secondary)
            }
            .help("Compiling the model for this device so it starts at once when first used")
            .padding(.top, 2)
        case .idle, .failed:
            HStack(spacing: 10) {
                if store.isInstalled(pack) {
                    if store.hasUpdate(pack) {
                        Button("Update") { store.install(pack) }
                            .buttonStyle(.borderedProminent)
                    }
                    Button("Remove", role: .destructive) {
                        pendingRemoval = .pack(pack)
                    }
                    .buttonStyle(.bordered)
                    // The destructive role alone sometimes draws in the accent colour after the
                    // button replaces Download in place.
                    .tint(.red)
                } else {
                    Button("Download") { store.install(pack) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!pack.isCompatible)
                }
            }
            .padding(.top, 2)
        }
    }

    // MARK: - Bundled and user add-ons

    private var bundledModelsSection: some View {
        Section("Bundled Models") {
            if bundledModels.isEmpty {
                Text("No bundled models.").foregroundStyle(.secondary)
            }
            ForEach(bundledModels) { info in
                modelRow(info)
            }
        }
    }

    private var yourModelsSection: some View {
        Section {
            if userModels.isEmpty && userStemModels.isEmpty {
                Text("No models of your own yet.").foregroundStyle(.secondary)
            }
            ForEach(userStemModels) { info in
                VStack(alignment: .leading, spacing: 2) {
                    Label(info.displayName, systemImage: "waveform")
                    if let problem = info.problem {
                        Text(problem).font(.caption).foregroundStyle(.orange)
                    } else {
                        Text("Stem separation").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        pendingRemoval = .stemModel(info)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
                .contextMenu {
                    Button(role: .destructive) {
                        pendingRemoval = .stemModel(info)
                    } label: {
                        Label("Delete Model", systemImage: "trash")
                    }
                }
            }
            ForEach(userModels) { info in
                modelRow(info, isUserModel: true)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingRemoval = .model(info)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button {
                            beginImport(.companionShader, companion: info)
                        } label: {
                            Label(
                                info.hasCompanionShader ? "Replace Shader" : "Add Shader",
                                systemImage: "wand.and.stars")
                        }
                        .tint(.accentColor)
                    }
            }
            Button {
                beginImport(.modelFiles)
            } label: {
                Label("Import Core ML Models…", systemImage: "square.and.arrow.down")
            }
            .disabled(isImportingFiles)
            Button {
                beginImport(.modelFolder)
            } label: {
                Label("Import Model Folder…", systemImage: "folder")
            }
            .disabled(isImportingFiles)
        } header: {
            Text("Your Models")
        } footer: {
            Text("Supports .mlpackage, .mlmodelc and .mlmodel. Stem separation models need their .stems.json manifest and are used by Karaoke. Use the ••• menu to add or replace a companion shader.")
                .foregroundStyle(.secondary)
        }
    }

    private var bundledShadersSection: some View {
        Section("Bundled Shaders") {
            ForEach(bundledShaders) { info in
                shaderRow(info)
            }
        }
    }

    private var yourShadersSection: some View {
        Section {
            if userShaders.isEmpty {
                Text("No shaders of your own yet.").foregroundStyle(.secondary)
            }
            ForEach(userShaders) { info in
                shaderRow(info, isUserShader: true)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingRemoval = .shader(info)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
            }
            Button {
                beginImport(.shaderFiles)
            } label: {
                Label("Import Metal Shader…", systemImage: "square.and.arrow.down")
            }
            .disabled(isImportingFiles)
        } header: {
            Text("Your Shaders")
        } footer: {
            Text("Supports .metal files and multiple selection. A companion shader beside a model in the Models folder isn’t listed here.")
                .foregroundStyle(.secondary)
        }
    }

    private var lutsSection: some View {
        Section {
            if luts.isEmpty {
                Text("No imported LUTs.").foregroundStyle(.secondary)
            }
            ForEach(luts, id: \.self) { name in
                HStack(alignment: .center, spacing: 12) {
                    Text(name)
                    Spacer(minLength: 0)
                    Menu {
                        Button(role: .destructive) {
                            pendingRemoval = .lut(name)
                        } label: {
                            Label("Delete LUT", systemImage: "trash")
                        }
                    } label: {
                        rowActionMenuLabel
                    }
                    .accessibilityLabel("Actions for \(name)")
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        pendingRemoval = .lut(name)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
            Button {
                beginImport(.lutFiles)
            } label: {
                Label("Import Colour LUT…", systemImage: "square.and.arrow.down")
            }
            .disabled(isImportingFiles)
        } header: {
            Text("Colour LUTs")
        } footer: {
            Text("Supports .cube files and multiple selection.")
                .foregroundStyle(.secondary)
        }
    }

    private func modelRow(_ info: NeuralModelInfo, isUserModel: Bool = false) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(info.displayName)
                if info.name != info.displayName {
                    Text(info.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if info.hasCompanionShader {
                    Label("Companion shader", systemImage: "wand.and.stars")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if isUserModel {
                    Text("No companion shader")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
            if isUserModel {
                Menu {
                    Button {
                        beginImport(.companionShader, companion: info)
                    } label: {
                        Label(
                            info.hasCompanionShader
                                ? "Replace Companion Shader…" : "Add Companion Shader…",
                            systemImage: "wand.and.stars")
                    }
                    Divider()
                    Button(role: .destructive) {
                        pendingRemoval = .model(info)
                    } label: {
                        Label("Delete Model", systemImage: "trash")
                    }
                } label: {
                    rowActionMenuLabel
                }
                .accessibilityLabel("Actions for \(info.displayName)")
            }
        }
    }

    private func shaderRow(_ info: UserShaderInfo, isUserShader: Bool = false) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text((info.name as NSString).deletingPathExtension)
                if !info.description.isEmpty {
                    Text(info.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if isUserShader {
                Menu {
                    Button(role: .destructive) {
                        pendingRemoval = .shader(info)
                    } label: {
                        Label("Delete Shader", systemImage: "trash")
                    }
                } label: {
                    rowActionMenuLabel
                }
                .accessibilityLabel("Actions for \(info.name)")
            }
        }
    }

    private var rowActionMenuLabel: some View {
        Image(systemName: "ellipsis.circle")
            .font(.title3)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    // MARK: - Imports

    private func beginImport(_ mode: ImportMode, companion: NeuralModelInfo? = nil) {
        guard !isImportingFiles else { return }
        companionTarget = companion
        importMode = mode
        isImporting = true
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        guard let mode = importMode else { return }
        let companion = companionTarget
        importMode = nil
        companionTarget = nil
        switch result {
        case .failure(let error):
            guard !isUserCancelled(error) else { return }
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard !urls.isEmpty else { return }
            if mode == .companionShader {
                guard let companion, let source = urls.first else { return }
                Task { await addCompanionShader(source, for: companion) }
                return
            }
            let names = PhoneAddOnInstaller.topLevelNames(for: urls)
            if let conflict = topLevelConflict(names, for: mode) {
                errorMessage = conflict
                return
            }
            Task { await importAddOns(urls, mode: mode) }
        }
    }

    private func isUserCancelled(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
    }

    private func topLevelConflict(_ names: [String], for mode: ImportMode) -> String? {
        let destination: ModelPack.Destination
        switch mode {
        case .modelFiles, .modelFolder:
            destination = .models
        case .shaderFiles:
            destination = .shaders
        case .lutFiles, .companionShader:
            return nil
        }
        let conflicts = names.filter { store.owns($0, in: destination) }
        guard !conflicts.isEmpty else { return nil }
        let labels = conflicts.map { "“\($0)”" }.joined(separator: ", ")
        let verb = conflicts.count == 1 ? "is" : "are"
        let pronoun = conflicts.count == 1 ? "it" : "them"
        return "\(labels) \(verb) managed by an installed add-on. Remove the add-on under Downloads before importing \(pronoun) yourself."
    }

    private func importAddOns(_ urls: [URL], mode: ImportMode) async {
        isImportingFiles = true
        defer { isImportingFiles = false }
        let result: PhoneAddOnImportResult
        switch mode {
        case .modelFiles:
            result = await PhoneAddOnInstaller.importModels(urls)
        case .modelFolder:
            guard let folder = urls.first else { return }
            result = await PhoneAddOnInstaller.importModelFolder(folder)
        case .shaderFiles:
            result = await PhoneAddOnInstaller.importShaders(urls)
        case .lutFiles:
            result = await PhoneAddOnInstaller.importLUTs(urls)
        case .companionShader:
            return
        }
        await reload()
        if !result.imported.isEmpty {
            announceModelPacksDidChange()
        }
        if let message = result.failureMessage {
            errorMessage = result.imported.isEmpty
                ? message
                : "Some items couldn’t be imported:\n\(message)"
        }
    }

    private func addCompanionShader(_ source: URL, for model: NeuralModelInfo) async {
        isImportingFiles = true
        defer { isImportingFiles = false }
        let error = await PhoneAddOnInstaller.installCompanionShader(from: source, for: model)
        await reload()
        if let error {
            errorMessage = error
        } else {
            announceModelPacksDidChange()
        }
    }

    private func announceModelPacksDidChange() {
        NotificationCenter.default.post(name: .modelPacksDidChange, object: nil)
    }

    // MARK: - Removal

    private var removalTitle: String {
        switch pendingRemoval {
        case .model(let info):
            "Delete “\(info.displayName)”?"
        case .stemModel(let info):
            "Delete “\(info.displayName)”?"
        case .shader(let info):
            "Delete “\(info.name)”?"
        case .lut(let name):
            "Delete “\(name)”?"
        case .pack(let pack):
            "Remove “\(pack.title)”?"
        case .unlistedPack(let pack):
            "Remove “\(pack.title)”?"
        case .none:
            "Delete item?"
        }
    }

    private func removalActionTitle(_ removal: PendingRemoval) -> String {
        switch removal {
        case .model, .stemModel:
            "Delete Model"
        case .shader:
            "Delete Shader"
        case .lut:
            "Delete LUT"
        case .pack, .unlistedPack:
            "Remove"
        }
    }

    private func removalMessage(_ removal: PendingRemoval) -> String {
        switch removal {
        case .model(let info):
            info.hasCompanionShader
                ? "The model and its companion shader are permanently deleted from VidCore. You can’t undo this."
                : "The model is permanently deleted from VidCore. You can’t undo this."
        case .stemModel:
            "The model and its .stems.json manifest are permanently deleted from VidCore. You can’t undo this."
        case .shader:
            "The shader is permanently deleted from VidCore. You can’t undo this."
        case .lut:
            "The LUT is permanently deleted from VidCore. You can’t undo this."
        case .pack:
            "Its installed files are permanently deleted. You can download it again later."
        case .unlistedPack:
            "Its installed files are permanently deleted. It isn’t in the download list, so you might not be able to download it again."
        }
    }

    private func performRemoval(_ removal: PendingRemoval) {
        switch removal {
        case .model(let info):
            Task {
                let error = await PhoneAddOnInstaller.deleteModel(info)
                if let error {
                    errorMessage = "Couldn’t delete “\(info.displayName)”.\n\(error)"
                }
                await reload()
                announceModelPacksDidChange()
            }
        case .stemModel(let info):
            Task {
                var errors: [String] = []
                for url in [info.url, info.manifestURL] {
                    if let error = await PhoneAddOnInstaller.deleteItem(at: url) { errors.append(error) }
                }
                if !errors.isEmpty {
                    errorMessage = "Couldn’t delete “\(info.displayName)”.\n" + errors.joined(separator: "\n")
                }
                await reload()
                announceModelPacksDidChange()
            }
        case .shader(let info):
            Task {
                let url = UserShaderLibrary.directory.appendingPathComponent(info.name)
                let error = await PhoneAddOnInstaller.deleteItem(at: url)
                if let error {
                    errorMessage = "Couldn’t delete “\(info.name)”.\n\(error)"
                }
                await reload()
                announceModelPacksDidChange()
            }
        case .lut(let name):
            Task {
                let url = CalibrationLUTLibrary.directory.appendingPathComponent(name)
                let error = await PhoneAddOnInstaller.deleteItem(at: url)
                if let error {
                    errorMessage = "Couldn’t delete “\(name)”.\n\(error)"
                }
                await reload()
                announceModelPacksDidChange()
            }
        case .pack(let pack):
            removePack(id: pack.id, destination: pack.destination, items: pack.items)
        case .unlistedPack(let pack):
            removePack(id: pack.id, destination: pack.record.destination, items: pack.record.items)
        }
    }

    private func removePack(id: String, destination: ModelPack.Destination, items: [String]) {
        // Drop the pack's rows before `store.remove` forgets it owns them, so they don't flash
        // under Your Models or Your Shaders while the rescan runs.
        switch destination {
        case .models:
            stemModels.removeAll { info in
                items.contains(info.name.split(separator: "/").first.map(String.init) ?? info.name)
            }
            models.removeAll { info in
                guard !info.isBundled else { return false }
                let top = info.name.split(separator: "/").first.map(String.init) ?? info.name
                return items.contains(top)
            }
        case .shaders:
            shaders.removeAll { info in
                !UserShaderLibrary.bundledShaderNames.contains(info.name)
                    && items.contains(info.name)
            }
        }
        store.remove(id: id)
    }

    // MARK: - Reloading

    private func reload() async {
        reloadGeneration += 1
        let generation = reloadGeneration
        let lists = await PhoneAddOnInstaller.scan()
        guard generation == reloadGeneration else { return }
        models = lists.models
        stemModels = lists.stemModels
        shaders = lists.shaders
        luts = lists.luts
    }
}
