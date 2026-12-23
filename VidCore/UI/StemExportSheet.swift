import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

@MainActor @Observable
final class StemExport: Identifiable {
    enum Phase {
        case preparing
        case needsModel
        /// Nil until the model has loaded and separated its first chunk.
        case exporting(Double?)
        /// With false when the tags were wanted but couldn't be copied.
        case finished(URL, copiedTags: Bool)
        case failed(String)
    }

    let part: StemExporter.Part
    private(set) var phase = Phase.preparing
    private let source: StemExporter.Source
    private let output: URL
    /// iOS exports to a temporary folder to share from; removed once the sheet closes.
    private let temporaryFolder: URL?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(part: StemExporter.Part, source: StemExporter.Source, output: URL, temporaryFolder: URL? = nil) {
        self.part = part
        self.source = source
        self.output = output
        self.temporaryFolder = temporaryFolder
    }

    /// Whether exports take the song's tags and artwork; on unless turned off.
    static let copiesTagsKey = "stemExportCopiesTags"
    private static var copiesTags: Bool { UserDefaults.standard.object(forKey: copiesTagsKey) as? Bool ?? true }

    static func suggestedName(for source: StemExporter.Source, part: StemExporter.Part) -> String {
        "\(source.url.deletingPathExtension().lastPathComponent) (\(part.title)).\(source.fileExtension)"
    }

    /// Finds a model and exports, or asks for one. Karaoke needn't be on.
    func start() {
        task?.cancel()
        phase = .preparing
        task = Task {
            let models = await StemPreferences.scan()
            guard !Task.isCancelled else { return }
            // The karaoke model if it separates vocals, else any that does.
            let candidates = [StemPreferences.resolve(in: models)].compactMap { $0 } + models
            guard let model = candidates.first(where: { $0.isUsable && StemExporter.vocalStem(of: $0) != nil }) else {
                phase = .needsModel
                return
            }
            await export(with: model)
        }
    }

    private func export(with model: StemModelInfo) async {
        phase = .exporting(nil)
        let accessing = output.startAccessingSecurityScopedResource()
        defer { if accessing { output.stopAccessingSecurityScopedResource() } }
        do {
            if let temporaryFolder {
                try FileManager.default.createDirectory(at: temporaryFolder, withIntermediateDirectories: true)
            }
            let exporter = StemExporter(source: source, part: part, model: model)
            let copied = try await exporter.run(to: output, copyingTags: Self.copiesTags) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, case .exporting = self.phase else { return }
                    self.phase = .exporting(fraction)
                }
            }
            phase = .finished(output, copiedTags: copied)
        } catch is CancellationError {
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Stops an unfinished export and drops the shared copy.
    func close() {
        let task = task
        task?.cancel()
        self.task = nil
        guard let temporaryFolder else { return }
        Task {
            await task?.value
            try? FileManager.default.removeItem(at: temporaryFolder)
        }
    }
}

extension PlayerViewModel {
    var canExportStems: Bool { stemExport == nil && player.stemExportSource != nil }

    func endStemExport() {
        stemExport?.close()
        stemExport = nil
    }

    #if os(macOS)
    func beginStemExport(_ part: StemExporter.Part, window: NSWindow?) {
        guard canExportStems, let source = player.stemExportSource else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: source.fileExtension) ?? .audio]
        panel.nameFieldStringValue = StemExport.suggestedName(for: source, part: part)
        panel.directoryURL = source.url.deletingLastPathComponent()
        let begin = { [weak self] (response: NSApplication.ModalResponse) in
            guard let self, response == .OK, let output = panel.url, !didCleanup, stemExport == nil else { return }
            startStemExport(StemExport(part: part, source: source, output: output))
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: begin) } else { begin(panel.runModal()) }
    }
    #else
    func beginStemExport(_ part: StemExporter.Part) {
        guard canExportStems, let source = player.stemExportSource else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        startStemExport(StemExport(
            part: part, source: source,
            output: folder.appendingPathComponent(StemExport.suggestedName(for: source, part: part)), temporaryFolder: folder))
    }
    #endif

    private func startStemExport(_ export: StemExport) {
        pause()
        stemExport = export
        export.start()
    }
}

struct StemExportButtons: View {
    let model: PlayerViewModel
    @AppStorage(StemExport.copiesTagsKey) private var copiesTags = true

    var body: some View {
        ForEach(StemExporter.Part.allCases, id: \.self) { part in
            #if os(macOS)
            Button("\(part.title)…") { model.beginStemExport(part, window: NSApp.mainWindow) }
                .disabled(!model.canExportStems)
            #else
            Button(part.title, systemImage: part == .vocals ? "music.mic" : "pianokeys") {
                model.beginStemExport(part)
            }
            .disabled(!model.canExportStems)
            #endif
        }
        Divider()
        Toggle("Include Tags and Artwork", isOn: $copiesTags)
    }
}

extension View {
    func stemExportSheet(model: PlayerViewModel) -> some View {
        sheet(item: Binding(get: { model.stemExport }, set: { if $0 == nil { model.endStemExport() } })) { export in
            StemExportSheet(export: export)
        }
    }
}

private struct StemExportSheet: View {
    let export: StemExport
    @Environment(\.dismiss) private var dismiss

    private var name: String { export.part.title }

    private var isExporting: Bool {
        if case .exporting = export.phase { true } else { false }
    }

    var body: some View {
        if case .needsModel = export.phase {
            KaraokeDownloadPrompt(purpose: .export) { export.start() } declined: {}
        } else {
            VStack(spacing: 14) { content }
                .padding(24)
                #if os(macOS)
                .frame(width: 360)
                #else
                .frame(maxWidth: 420)
                .presentationDetents([.medium])
                #endif
                .foregroundStyle(.primary)
                .tint(Color.accentColor)
                .controlSize(.large)
                .interactiveDismissDisabled(isExporting)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch export.phase {
        case .preparing, .needsModel:
            progress(nil)
        case .exporting(let fraction):
            progress(fraction)
        case .finished(let url, let copiedTags):
            heading("\(name) Exported", symbol: "checkmark.circle", detail: url.lastPathComponent)
            if !copiedTags {
                Text(url.pathExtension == "wav"
                    ? "WAV files don’t include the song’s tags and artwork."
                    : "The song’s tags and artwork couldn’t be copied.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack {
                #if os(macOS)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .buttonStyle(.bordered)
                #else
                ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.bordered)
                #endif
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
        case .failed(let message):
            heading("Export Failed", symbol: "exclamationmark.triangle", detail: message)
            HStack {
                Button("Close") { dismiss() }
                    .buttonStyle(.bordered)
                Button("Try Again") { export.start() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func progress(_ fraction: Double?) -> some View {
        heading("Exporting \(name)", symbol: export.part == .vocals ? "music.mic" : "pianokeys", detail: nil)
        KaraokeProgressBar(
            fraction: fraction ?? 0,
            caption: fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "Preparing model…")
        Button("Cancel") { dismiss() }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            .padding(.top, 8)
    }

    @ViewBuilder
    private func heading(_ title: String, symbol: String, detail: String?) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 36, weight: .medium))
            .foregroundStyle(.tint)
            .padding(.bottom, 4)
        Text(title).font(.title2.bold()).multilineTextAlignment(.center)
        if let detail {
            Text(verbatim: detail)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
