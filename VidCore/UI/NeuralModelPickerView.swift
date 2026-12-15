#if os(macOS)
import AppKit
#endif
import SwiftUI
import VidCoreEngine

struct NeuralModelPickerView: View {
    @Binding var selection: String?
    let models: [NeuralModelInfo]
    let tree: [NeuralModelNode]
    let onReload: () -> Void
    var isInline: Bool = false

    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.importAddOn) private var importAddOn
    #endif
    @State private var query = ""

    private var filteredModels: [NeuralModelInfo] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return models }
        return models.filter {
            $0.displayName.localizedCaseInsensitiveContains(trimmed)
                || $0.name.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isInline {
                HStack {
                    Text("Neural Models")
                        .font(.headline)
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 6)
            }

            Form {
                Section {
                    TextField("Filter models…", text: $query)
                        .textFieldStyle(.plain)
                }

                Section {
                    modelRow(
                        title: "Off",
                        subtitle: "Disable CoreML neural processing",
                        isSelected: selection == nil,
                        isBundled: false,
                        hasShader: false
                    ) {
                        selection = nil
                    }
                    if let current = selection,
                       !models.contains(where: { $0.name == current }) {
                        modelRow(
                            title: "\(current) (missing)",
                            subtitle: missingModelSubtitle,
                            isSelected: true,
                            isBundled: false,
                            hasShader: false
                        ) {
                            selection = current
                        }
                    }
                }

                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    treeSections(tree)
                } else {
                    Section("Matches") {
                        ForEach(filteredModels) { info in
                            modelRow(
                                title: info.displayName,
                                subtitle: info.name == info.displayName ? nil : info.name,
                                isSelected: selection == info.name,
                                isBundled: info.isBundled,
                                hasShader: info.hasCompanionShader
                            ) {
                                selection = info.name
                            }
                        }
                    }
                }

                Section {
                    HStack {
                        #if os(macOS)
                        Button("Open Models Folder") {
                            NeuralModelLibrary.prepareDirectory()
                            NSWorkspace.shared.open(NeuralModelLibrary.directory)
                        }
                        #else
                        Button("Import Core ML Model…") { importAddOn?(.model) }
                        #endif
                        Spacer()
                        Button("Reload") { onReload() }
                    }
                } footer: {
                    #if os(iOS)
                    Text("Import .mlpackage, .mlmodelc or .mlmodel files in Settings → Add-ons, or with the Import Core ML Model button below (luma [1, H, W] or RGB [3, H, W]; 1× filters or 2×–4× upscalers). Add a companion .metal shader in Settings → Add-ons under Your Models. Download CuNNy and DDColor in Settings → Add-ons.")
                        .foregroundStyle(.secondary)
                    #else
                    Text("Drop .mlpackage, .mlmodelc, or .mlmodel files into Models (luma [1, H, W] or RGB [3, H, W]; 1× filters or 2×–4× upscalers). Place a matching .metal file beside a model to pair a companion shader. Download CuNNy and DDColor in Settings → Add-ons.")
                        .foregroundStyle(.secondary)
                    #endif
                }
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: isInline ? nil : 440, minHeight: isInline ? nil : 420)
        .navigationTitle("Neural Models")
    }

    private var missingModelSubtitle: String {
        #if os(iOS)
        "Model file not found"
        #else
        "Model file not found in Models folder"
        #endif
    }

    private static func directModels(in nodes: [NeuralModelNode]) -> [NeuralModelInfo] {
        nodes.compactMap { if case .model(let info) = $0 { info } else { nil } }
    }

    private static func folders(in nodes: [NeuralModelNode]) -> [(name: String, path: String, children: [NeuralModelNode])] {
        nodes.compactMap { if case .folder(let name, let path, let children) = $0 { (name, path, children) } else { nil } }
    }

    @ViewBuilder
    private func treeSections(_ nodes: [NeuralModelNode]) -> some View {
        let direct = Self.directModels(in: nodes)
        let folders = Self.folders(in: nodes)

        if !direct.isEmpty {
            Section("Models") {
                ForEach(direct) { info in
                    modelRow(
                        title: info.displayName,
                        subtitle: nil,
                        isSelected: selection == info.name,
                        isBundled: info.isBundled,
                        hasShader: info.hasCompanionShader
                    ) {
                        selection = info.name
                    }
                }
            }
        }

        ForEach(folders, id: \.1) { folder in
            Section(folder.0) {
                folderRows(folder.2, depth: 0)
            }
        }
    }

    private func folderRows(_ nodes: [NeuralModelNode], depth: Int) -> AnyView {
        AnyView(
            ForEach(nodes) { node in
                switch node {
                case .model(let info):
                    modelRow(
                        title: info.displayName,
                        subtitle: nil,
                        isSelected: selection == info.name,
                        isBundled: info.isBundled,
                        hasShader: info.hasCompanionShader
                    ) {
                        selection = info.name
                    }
                    .padding(.leading, CGFloat(depth * 14))
                case .folder(let name, _, let children):
                    Label(name, systemImage: "folder")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, CGFloat(depth * 14))
                    folderRows(children, depth: depth + 1)
                }
            }
        )
    }

    private func modelRow(
        title: String,
        subtitle: String?,
        isSelected: Bool,
        isBundled: Bool,
        hasShader: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if hasShader {
                    Label("Shader", systemImage: "wand.and.stars")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                if isBundled {
                    Text("Bundled")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
