import SwiftUI
import VidCoreEngine

struct ExportSheet: View {
    private enum Subpage: Hashable {
        case adjustments
        case processing

        var title: String {
            switch self {
            case .adjustments: "Adjustments & Geometry"
            case .processing: "Processing"
            }
        }
    }

    @State var controller: ExportController
    @Environment(\.dismiss) private var dismiss
    @State private var window: NSWindow?

    var body: some View {
        Group {
            switch controller.phase {
            case .editing: form
            case .exporting(let progress): progressView(progress).padding(20)
            case .finished(let url, let note): finished(url, note: note).padding(20)
            case .failed(let message): failed(message).padding(20)
            }
        }
        .frame(width: 460)
        .background(WindowReader(window: $window))
        .task { await controller.load() }
        .onDisappear { controller.sheetDidDisappear() }
    }

    // MARK: - Options

    private var form: some View {
        VStack(spacing: 0) {
            NavigationStack {
                Form {
                    Section {
                        Picker("Format", selection: $controller.settings.container) {
                            ForEach(controller.containers, id: \.self) { Text($0.label).tag($0) }
                        }
                        .onChange(of: controller.settings.container) { controller.containerChanged() }

                        if controller.isGIF {
                            gifOptions
                        } else {
                            videoOptions
                        }
                    }

                    if controller.settings.videoCodec != .copy || controller.isGIF {
                        Section("Picture") {
                            pictureOptions
                            if !controller.isSaving {
                                NavigationLink("Adjustments & Geometry", value: Subpage.adjustments)
                                NavigationLink("Processing", value: Subpage.processing)
                            }
                        }
                    }

                    if controller.trimSelection != nil && !controller.isSaving {
                        Section {
                            Picker("Range", selection: $controller.usesTrimSelection) {
                                Text("Trim Selection").tag(true)
                                Text("Whole File").tag(false)
                            }
                        }
                    }

                    if !controller.isGIF {
                        trackSection("Audio", tracks: controller.audioTracks.map { ($0.streamIndex, $0.displayName) }, audio: true)
                        trackSection(
                            "Subtitles", tracks: controller.subtitleTracks.map { ($0.streamIndex, $0.displayName) }, audio: false)
                        if !controller.isSaving {
                            ExportTextSubtitleSection(
                                settings: $controller.settings, audioTracks: controller.audioTracks,
                                subtitleTracks: controller.subtitleTracks)
                        }
                    }
                }
                .formStyle(.grouped)
                .navigationTitle(controller.isSaving ? "Save" : "Export")
                .navigationDestination(for: Subpage.self) { page in
                    Form {
                        switch page {
                        case .adjustments:
                            VideoAdjustmentsControls(
                                picture: $controller.settings.picture,
                                geometry: $controller.settings.geometry,
                                effectiveGeometry: controller.effectiveDisplayGeometry,
                                showBlackBars: controller.showBlackBars,
                                hasBlackBarMetadata: controller.hasBlackBarMetadata
                            )
                        case .processing:
                            VideoProcessingControls(
                                settings: $controller.settings.picture.processing,
                                context: controller.processingContext
                            )
                        }
                    }
                    .formStyle(.grouped)
                    .navigationTitle(page.title)
                }
            }
            .frame(minHeight: 320, idealHeight: 440, maxHeight: 560)
            .disabled(controller.source == nil)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                if let note = controller.reconstructionNote {
                    Label(note, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }

                ForEach(controller.problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }

                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button(controller.isSaving ? "Save…" : "Export…") { controller.export(window: window) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!controller.canExport)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    @ViewBuilder private var videoOptions: some View {
        Picker("Video", selection: $controller.settings.videoCodec) {
            ForEach(controller.codecs, id: \.self) { Text($0.label).tag($0) }
        }
        .onChange(of: controller.settings.videoCodec) { controller.codecChanged() }
        if controller.settings.videoCodec != .copy {
            if !controller.dynamicRanges.isEmpty {
                Picker("Dynamic Range", selection: $controller.settings.dynamicRange) {
                    ForEach(controller.dynamicRanges, id: \.self) { Text($0.label).tag($0) }
                }
            }
            if controller.settings.videoCodec != .proRes422HQ {
                LabeledContent("Quality") {
                    Slider(value: $controller.settings.quality, in: 0.3...1)
                }
            }
        }
    }

    @ViewBuilder private var gifOptions: some View {
        Picker("Frame Rate", selection: $controller.settings.gif.frameRate) {
            ForEach([10.0, 12.5, 15, 20, 25, 50], id: \.self) { Text("\($0.formatted()) fps").tag($0) }
        }
        Toggle("Loop", isOn: $controller.settings.gif.loops)
        Toggle("Dither", isOn: $controller.settings.gif.dithers)
    }

    @ViewBuilder private var pictureOptions: some View {
        Picker("Size", selection: $controller.settings.size) {
            Text("Same as Source").tag(ExportSize.source)
            Text("2× Source").tag(ExportSize.scale(2))
            Text("½ Source").tag(ExportSize.scale(0.5))
            ForEach(ExportController.heights, id: \.self) { Text("\($0)p").tag(ExportSize.height($0)) }
        }
    }

    @ViewBuilder
    private func trackSection(_ title: String, tracks: [(index: Int, name: String)], audio: Bool) -> some View {
        if !tracks.isEmpty {
            Section(title) {
                ForEach(tracks, id: \.index) { track in
                    Toggle(track.name, isOn: Binding(
                        get: { controller.isCopied(track.index, audio: audio) },
                        set: { controller.setCopied($0, streamIndex: track.index, audio: audio) }))
                }
            }
        }
    }

    // MARK: - Progress and Results

    private func progressView(_ progress: ExportProgress) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(controller.isSaving ? "Saving" : "Exporting") \(controller.sourceURL.lastPathComponent)…").font(.headline)
            if case .preparing = progress.phase {
                ProgressView().progressViewStyle(.linear)
            } else {
                ProgressView(value: progress.fraction)
            }
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(progress.activityText)
                    if let detail = progress.detailText {
                        Text(detail).monospacedDigit()
                    }
                    if !progress.stages.isEmpty {
                        Text("Processing: " + progress.stages.joined(separator: " → "))
                            .lineLimit(2)
                            .help(progress.stages.joined(separator: "\n"))
                    }
                }
                .font(.callout)
                Spacer()
                Button("Stop") { controller.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .foregroundStyle(.secondary)
        }
    }

    private func finished(_ url: URL, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(controller.isSaving ? "Saved" : "Exported") \(url.lastPathComponent)", systemImage: "checkmark.circle").font(.headline)
            if let note {
                Text(note).foregroundStyle(.secondary).font(.callout)
            }
            HStack {
                Spacer()
                Button("Show in Finder") { controller.reveal() }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(controller.isSaving ? "Save Failed" : "Export Failed", systemImage: "exclamationmark.triangle").font(.headline)
            Text(message).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Spacer()
                Button("Back") { controller.dismissResult() }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct WindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { window = view.window }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
