import AppKit
import MediaCore
import SwiftUI
import VidCoreEngine

private struct AddOnFileActions: View {
    let url: URL
    let trash: () -> Void

    var body: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } label: {
            Image(systemName: "magnifyingglass")
        }
        .buttonStyle(.borderless)
        .help("Show in Finder")
        .accessibilityLabel("Show in Finder")
        Button(action: trash) {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .help("Move to Trash")
        .accessibilityLabel("Move to Trash")
    }
}

struct AddOnsSettingsView: View {
    @State private var store = ModelPackStore.shared
    @State private var confirmingRemoval: ModelPack?
    @State private var confirmingUnlistedRemoval: UnlistedModelPack?
    @State private var confirmingTrash: NeuralModelInfo?
    @State private var models: [NeuralModelInfo] = []
    @State private var shaders: [UserShaderInfo] = []
    @State private var confirmingShaderTrash: UserShaderInfo?
    @State private var trashError: String?

    private var bundledModels: [NeuralModelInfo] { models.filter(\.isBundled) }
    private var userModels: [NeuralModelInfo] {
        models.filter { !$0.isBundled && !store.owns($0.name, in: .models) }
    }
    @State private var stemModels: [StemModelInfo] = []
    @State private var confirmingStemTrash: StemModelInfo?
    private var userStemModels: [StemModelInfo] {
        stemModels.filter { !store.owns($0.name, in: .models) }
    }
    private var bundledShaders: [UserShaderInfo] {
        shaders.filter { UserShaderLibrary.bundledShaderNames.contains($0.name) }
    }
    private var userShaders: [UserShaderInfo] {
        shaders.filter { !UserShaderLibrary.bundledShaderNames.contains($0.name) && !store.owns($0.name, in: .shaders) }
    }

    var body: some View {
        Form {
            Section {
                if store.manifest.isEmpty {
                    placeholder
                } else {
                    ForEach(store.manifest) { pack in
                        packRow(pack)
                    }
                }
            } header: {
                Text("Downloads")
            } footer: {
                Text("Add-ons are downloaded from Hugging Face (\(ModelPackStore.repository)) and keep their own licences. Each download is checked before it is installed.")
                    .foregroundStyle(.secondary)
            }

            if !store.isLoadingManifest, !store.unlisted.isEmpty {
                Section {
                    ForEach(store.unlisted) { pack in
                        HStack(spacing: 12) {
                            Text(pack.title)
                            Spacer()
                            Button("Remove") { confirmingUnlistedRemoval = pack }
                        }
                    }
                } header: {
                    Text("Other Installed Add-ons")
                } footer: {
                    Text("Installed add-ons that aren’t in the download list.")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Bundled Models") {
                if bundledModels.isEmpty {
                    Text("No bundled models.").foregroundStyle(.secondary)
                }
                ForEach(bundledModels) { info in
                    modelRow(info)
                }
            }

            Section {
                if userModels.isEmpty && userStemModels.isEmpty {
                    Text("No models of your own yet.").foregroundStyle(.secondary)
                }
                ForEach(userModels) { info in
                    modelRow(info, isUserModel: true)
                }
                ForEach(userStemModels) { info in
                    stemModelRow(info)
                }
                if let trashError {
                    Text(trashError).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Your Models")
            } footer: {
                Text("Drop .mlpackage, .mlmodelc or .mlmodel files into the Models folder. Place a matching .metal file beside a model to pair a companion shader. A model with a matching .stems.json manifest separates stems for Karaoke in Audio settings.")
                    .foregroundStyle(.secondary)
            }

            Section("Bundled Shaders") {
                ForEach(bundledShaders) { info in
                    shaderRow(info)
                }
            }

            Section {
                if userShaders.isEmpty {
                    Text("No shaders of your own yet.").foregroundStyle(.secondary)
                }
                ForEach(userShaders) { info in
                    shaderRow(info, isUserShader: true)
                }
            } header: {
                Text("Your Shaders")
            } footer: {
                Text("Drop .metal files into the Shaders folder. A shader beside a model in the Models folder is that model’s companion and isn’t listed here.")
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Button("Open Models Folder") {
                        NeuralModelLibrary.prepareDirectory()
                        NSWorkspace.shared.open(NeuralModelLibrary.directory)
                    }
                    Button("Open Shaders Folder") {
                        UserShaderLibrary.prepareDirectory()
                        NSWorkspace.shared.open(UserShaderLibrary.directory)
                    }
                    Spacer()
                    Button("Check for Updates") {
                        Task { await store.refreshManifest() }
                    }
                    .disabled(store.isLoadingManifest)
                }
            }
        }
        .task { await store.refreshManifest() }
        .task { await reloadModels() }
        .onReceive(NotificationCenter.default.publisher(for: .modelPacksDidChange)) { _ in
            Task { await reloadModels() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await reloadModels() }
        }
        .confirmationDialog(
            "Move \(confirmingTrash?.displayName ?? "model") to the Trash?",
            isPresented: Binding(get: { confirmingTrash != nil }, set: { if !$0 { confirmingTrash = nil } }),
            presenting: confirmingTrash
        ) { info in
            Button("Move to Trash", role: .destructive) { trash(info) }
        } message: { info in
            Text(info.hasCompanionShader
                 ? "Its companion shader goes to the Trash too. Windows already using it keep it until they close."
                 : "Windows already using it keep it until they close.")
        }
        .confirmationDialog(
            "Move \(confirmingStemTrash?.displayName ?? "model") to the Trash?",
            isPresented: Binding(get: { confirmingStemTrash != nil }, set: { if !$0 { confirmingStemTrash = nil } }),
            presenting: confirmingStemTrash
        ) { info in
            Button("Move to Trash", role: .destructive) { trash(info) }
        } message: { _ in
            Text("Its .stems.json manifest goes to the Trash too. Windows already using it keep it until they close.")
        }
        .confirmationDialog(
            "Move \(confirmingShaderTrash?.name ?? "shader") to the Trash?",
            isPresented: Binding(get: { confirmingShaderTrash != nil }, set: { if !$0 { confirmingShaderTrash = nil } }),
            presenting: confirmingShaderTrash
        ) { info in
            Button("Move to Trash", role: .destructive) { trash(info) }
        } message: { _ in
            Text("Windows already using it keep it until they close.")
        }
        .confirmationDialog(
            "Remove \(confirmingRemoval?.title ?? "pack")?",
            isPresented: Binding(get: { confirmingRemoval != nil }, set: { if !$0 { confirmingRemoval = nil } }),
            presenting: confirmingRemoval
        ) { pack in
            Button("Remove", role: .destructive) { store.remove(pack) }
        } message: { _ in
            Text("Its files are deleted. Windows already using it keep it until they close. You can download it again later.")
        }
        .confirmationDialog(
            "Remove \(confirmingUnlistedRemoval?.title ?? "pack")?",
            isPresented: Binding(
                get: { confirmingUnlistedRemoval != nil }, set: { if !$0 { confirmingUnlistedRemoval = nil } }),
            presenting: confirmingUnlistedRemoval
        ) { pack in
            Button("Remove", role: .destructive) { store.remove(id: pack.id) }
        } message: { _ in
            Text("Its files are deleted. It isn’t in the download list, so you might not be able to download it again.")
        }
    }

    private func reloadModels() async {
        models = await Self.scanModels()
        stemModels = await StemPreferences.scan()
        shaders = await Self.scanShaders()
    }

    @concurrent private static func scanShaders() async -> [UserShaderInfo] {
        UserShaderLibrary.prepareDirectory()
        return UserShaderLibrary.availableShaders()
    }

    private func trash(_ info: UserShaderInfo) {
        let url = UserShaderLibrary.directory.appendingPathComponent(info.name)
        NSWorkspace.shared.recycle([url]) { _, error in
            Task { @MainActor in
                trashError = error.map { "Couldn’t move \(info.name) to the Trash: \($0.localizedDescription)" }
                await reloadModels()
            }
        }
    }

    private func shaderRow(_ info: UserShaderInfo, isUserShader: Bool = false) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text((info.name as NSString).deletingPathExtension)
                if !info.description.isEmpty {
                    Text(info.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            if isUserShader {
                AddOnFileActions(url: UserShaderLibrary.directory.appendingPathComponent(info.name)) {
                    confirmingShaderTrash = info
                }
            }
        }
    }

    @concurrent private static func scanModels() async -> [NeuralModelInfo] {
        NeuralModelLibrary.prepareDirectory()
        return NeuralModelLibrary.availableModels()
    }

    private func trash(_ info: NeuralModelInfo) {
        let urls = [info.url] + (info.companionShaderURL.map { [$0] } ?? [])
        NSWorkspace.shared.recycle(urls) { _, error in
            Task { @MainActor in
                trashError = error.map { "Couldn’t move \(info.displayName) to the Trash: \($0.localizedDescription)" }
                await reloadModels()
            }
        }
    }

    private func trash(_ info: StemModelInfo) {
        NSWorkspace.shared.recycle([info.url, info.manifestURL]) { _, error in
            Task { @MainActor in
                trashError = error.map { "Couldn’t move \(info.displayName) to the Trash: \($0.localizedDescription)" }
                await reloadModels()
            }
        }
    }

    private func stemModelRow(_ info: StemModelInfo) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.displayName)
                if let problem = info.problem {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                } else if info.name != info.displayName {
                    Text(info.name).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Label("Stems", systemImage: "waveform")
                .font(.caption2)
                .foregroundStyle(.secondary)
            AddOnFileActions(url: info.url) {
                confirmingStemTrash = info
            }
        }
    }

    private func modelRow(_ info: NeuralModelInfo, isUserModel: Bool = false) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.displayName)
                if info.name != info.displayName {
                    Text(info.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if info.hasCompanionShader {
                Label("Shader", systemImage: "wand.and.stars")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if isUserModel {
                AddOnFileActions(url: info.url) {
                    confirmingTrash = info
                }
            }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        if store.isLoadingManifest {
            HStack(spacing: 6) {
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
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(pack.title)
                    if store.isInstalled(pack) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .help("Installed")
                    }
                }
                Text(pack.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let stems = pack.stemsTitle {
                    Text(stems)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Text(pack.typeTitle)
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: pack.size, countStyle: .file))
                    Text("·")
                    Link(pack.license, destination: pack.licenseURL)
                    Text("·")
                    Link("Project", destination: pack.homepage)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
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
                }
            }
            Spacer()
            actions(for: pack)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func actions(for pack: ModelPack) -> some View {
        switch store.state(of: pack) {
        case .downloading(let fraction):
            HStack(spacing: 8) {
                ProgressView(value: fraction)
                    .frame(width: 90)
                Button {
                    store.cancel(pack)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Cancel download")
                .accessibilityLabel("Cancel download")
            }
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
        case .idle, .failed:
            if store.isInstalled(pack) {
                HStack(spacing: 8) {
                    if store.hasUpdate(pack) {
                        Button("Update") { store.install(pack) }
                    }
                    Button("Remove") { confirmingRemoval = pack }
                }
            } else {
                Button("Download") { store.install(pack) }
                    .disabled(!pack.isCompatible)
            }
        }
    }
}
