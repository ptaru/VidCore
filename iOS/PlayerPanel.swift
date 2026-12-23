import VidCoreEngine
import SwiftUI
import UniformTypeIdentifiers
import VideoToolbox

private func adjust(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double = 0.01) -> some View {
    VStack {
        HStack {
            Text(name)
            Spacer()
            Text(value.wrappedValue, format: .number.precision(.fractionLength(2))).monospacedDigit().foregroundStyle(.secondary)
        }
        Slider(value: value, in: range, step: step).accessibilityLabel(name)
    }
}

struct PlayerPanel: View {
    @Bindable var session: PhoneSession
    let panel: PhonePanel
    @Environment(\.dismiss) private var dismiss
    /// Presented from here, outside the form: a sheet on a form row is dismissed when
    /// the rows are rebuilt, as they are when an export finishes.
    @State private var exportShare: ShareFile?
    @State private var export = ExportRun()
    @State private var importKind: PhoneImport?
    @State private var pickingImport = false
    private var player: MediaPlayer { session.player }

    var body: some View {
        NavigationStack {
            Form {
                switch panel {
                case .settings: PhoneSettingsView(session: session)
                case .export: ExportControls(session: session, run: export, share: $exportShare)
                }
            }
            .navigationTitle(panel.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if panel == .settings {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.disabled(session.busy)
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            export.task?.cancel()
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if export.isFinished {
                            Button("Done") { dismiss() }
                        } else {
                            Button("Export") { export.start?() }
                                .disabled(!export.canStart || !export.isEditing)
                        }
                    }
                }
            }
        }
        .environment(\.importAddOn, ImportAddOnAction { kind in
            importKind = kind
            pickingImport = true
        })
        .fileImporter(isPresented: $pickingImport, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            guard let kind = importKind else { return }
            do {
                let urls = try result.get()
                Task { await session.load(urls, as: kind) }
            } catch { session.error = error.localizedDescription }
        }
        .sheet(item: $exportShare) { ShareSheet(file: $0, removesWhenDone: false).tint(.accentColor) }
        .onDisappear { export.finish() }
        .interactiveDismissDisabled(session.busy)
        .modifier(PlayerPanelPresentation(session: session, panel: panel))
    }
}

/// Regular-width iPad gets a page-sized sheet; iPhone keeps compact detents and background interaction.
private struct PlayerPanelPresentation: ViewModifier {
    let session: PhoneSession
    let panel: PhonePanel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.prefersSheets) private var prefersSheets

    @ViewBuilder func body(content: Content) -> some View {
        if horizontalSizeClass == .regular && !prefersSheets {
            content
                .presentationSizing(.page)
        } else {
            content
                .playerSheet(session: session)
        }
    }
}

private struct ExportControls: View {
    /// Mirrors the Mac `ExportController` phases.
    private enum Phase {
        case editing
        case exporting(ExportProgress)
        case finished(URL, note: String?)
        case failed(String)
    }

    @Bindable var session: PhoneSession
    let run: ExportRun
    @Binding var share: ShareFile?
    @State private var settings = ExportSettings()
    @State private var source: ExportSource?
    @State private var trimSelection: ClosedRange<Double>?
    @State private var usesTrimSelection = false
    @State private var audioTracks: [AudioTrackInfo] = []
    @State private var subtitleTracks: [SubtitleTrackInfo] = []
    @State private var hasFullEnhancementLayer: Bool?
    @State private var hasBlackBarMetadata = false
    @State private var baseVideoInfo: VideoInfo?
    @State private var phase = Phase.editing
    private var isEditing: Bool {
        if case .editing = phase { true } else { false }
    }
    private var isFinished: Bool {
        if case .finished = phase { true } else { false }
    }
    private var player: MediaPlayer { session.player }

    var body: some View {
        Group {
            switch phase {
            case .editing: options
            case .exporting(let progress): progressSection(progress)
            case .finished(let url, let note): finished(url, note: note)
            case .failed(let message): failed(message)
            }
        }
        // `Group` hands these to whichever section shows; `configure` runs once.
        .onAppear(perform: configure)
        .onChange(of: canExport, initial: true) { run.canStart = canExport }
        .onChange(of: isEditing, initial: true) { run.isEditing = isEditing }
        .onChange(of: isFinished, initial: true) { run.isFinished = isFinished }
        .onAppear { run.start = { export() } }
    }

    // MARK: Options

    @ViewBuilder private var options: some View {
        Section {
            if trimSelection != nil {
                Picker("Range", selection: $usesTrimSelection) {
                    Text("Trim Selection").tag(true)
                    Text("Whole File").tag(false)
                }
            }
            LabeledContent(trimSelection != nil ? "Span" : "Range") {
                Text("\(timeLabel(displayedRange.lowerBound, span: player.duration)) – \(timeLabel(displayedRange.upperBound, span: player.duration))")
                    .monospacedDigit()
            }
        } footer: {
            Text(trimSelection == nil
                 ? "Choose Trim from the player menu to export part of it."
                 : usesTrimSelection
                 ? "Choose Trim from the player menu to change the span."
                 : "The current trim is ignored.")
        }
        Section {
            Picker("Format", selection: $settings.container) {
                ForEach(containers, id: \.self) { container in
                    Text(container.label).tag(container)
                }
            }
            .onChange(of: settings.container) { _, _ in
                settings.conformCodecToContainer()
                conformDynamicRange()
            }
            if isGIF {
                Picker("Frame Rate", selection: $settings.gif.frameRate) {
                    ForEach([10.0, 12.5, 15, 20, 25, 50], id: \.self) { Text("\($0.formatted()) fps").tag($0) }
                }
                Toggle("Loop", isOn: $settings.gif.loops)
                Toggle("Dither", isOn: $settings.gif.dithers)
            } else {
                Picker("Video", selection: $settings.videoCodec) {
                    // Copy first: it is the fast choice whenever it is possible.
                    ForEach(codecs, id: \.self) { Text($0.label).tag($0) }
                }
                .onChange(of: settings.videoCodec) { _, _ in conformDynamicRange() }
                if settings.videoCodec != .copy {
                    if !dynamicRanges.isEmpty {
                        Picker("Dynamic Range", selection: $settings.dynamicRange) {
                            ForEach(dynamicRanges, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                    if settings.videoCodec != .proRes422HQ {
                        adjust("Quality", $settings.quality, 0.3...1)
                    }
                }
            }
        } header: {
            Text("Output")
        } footer: {
            if let note = codecNote { Text(note) }
        }
        if settings.videoCodec != .copy || isGIF {
            Section("Picture") {
                Picker("Size", selection: $settings.size) {
                    Text("Same as Source").tag(ExportSize.source)
                    Text("2× Source").tag(ExportSize.scale(2))
                    Text("½ Source").tag(ExportSize.scale(0.5))
                    ForEach(ExportSettings.offeredHeights, id: \.self) { Text("\($0)p").tag(ExportSize.height($0)) }
                }
                NavigationLink("Adjustments & Geometry") {
                    Form {
                        VideoAdjustmentsControls(
                            picture: $settings.picture,
                            geometry: $settings.geometry,
                            effectiveGeometry: effectiveDisplayGeometry,
                            showBlackBars: showBlackBars,
                            hasBlackBarMetadata: hasBlackBarMetadata
                        )
                    }
                    .navigationTitle("Adjustments & Geometry")
                    .navigationBarTitleDisplayMode(.inline)
                }
                NavigationLink("Processing") {
                    Form {
                        VideoProcessingControls(
                            settings: $settings.picture.processing,
                            context: processingContext,
                            usesInlineNavigation: true
                        )
                    }
                    .navigationTitle("Processing")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        if !isGIF {
            trackSection("Audio", tracks: audioTracks.map { ($0.streamIndex, $0.displayName) }, audio: true)
            trackSection("Subtitles", tracks: subtitleTracks.map { ($0.streamIndex, $0.displayName) }, audio: false)
            ExportTextSubtitleSection(settings: $settings, audioTracks: audioTracks, subtitleTracks: subtitleTracks)
        }
        Section {
            if let note = reconstructionNote {
                Label(note, systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
            ForEach(problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if leavesEditsUnsaved {
                Label("This export doesn't include all your edits, so they'll stay unsaved.",
                      systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func trackSection(_ title: String, tracks: [(index: Int, name: String)], audio: Bool) -> some View {
        if !tracks.isEmpty {
            Section(title) {
                ForEach(tracks, id: \.index) { track in
                    Toggle(track.name, isOn: Binding(
                        get: { isCopied(track.index, audio: audio) },
                        set: { setCopied($0, streamIndex: track.index, audio: audio) }))
                }
            }
        }
    }

    private var isGIF: Bool { settings.container == .gif }

    private var activeRange: ClosedRange<Double>? { usesTrimSelection ? trimSelection : nil }

    private var displayedRange: ClosedRange<Double> {
        activeRange ?? (0...max(0, player.duration))
    }

    private var effectiveDisplayGeometry: VideoDisplayGeometry {
        baseVideoInfo?.displayGeometry(overrides: settings.geometry) ?? VideoDisplayGeometry()
    }

    /// Disabled for Dolby Vision: the RPU carries Level 5 black-bar metadata for players.
    private var showBlackBars: Bool {
        guard let source else { return false }
        return effectiveSettings.color(for: source) != .dolbyVision
    }

    private var processingContext: VideoProcessingContext {
        settings.processingContext(for: source, geometry: effectiveDisplayGeometry)
    }

    private var dynamicRanges: [ExportDynamicRange] {
        guard let source else { return [] }
        return settings.dynamicRanges(for: source)
    }

    private var reconstructionNote: String? {
        guard let source, settings.videoCodec != .copy || isGIF else { return nil }
        return source.reconstructionNote(
            color: effectiveSettings.color(for: source), hasFullEnhancementLayer: hasFullEnhancementLayer)
    }

    private var containers: [ExportContainer] { ExportContainer.allCases }

    private var codecs: [ExportVideoCodec] {
        let codecs = settings.container.codecs
        return codecs.filter { $0 == .copy } + codecs.filter { $0 != .copy }
    }

    private var codecNote: String? {
        guard !isGIF else { return "Animated GIFs are always drawn again." }
        if settings.videoCodec == .copy {
            return "Copies the video without re-encoding, so it is quick. A trimmed copy starts at the keyframe at or before the trim start."
        }
        if let reason = copyProblems.first {
            return "Re-encodes every picture, which takes a while. Copy isn't possible: \(reason)"
        }
        return "Re-encodes every picture, which takes a while. Choose Copy to export quickly."
    }

    /// The file has edits this export wouldn't write: the same check that marks them saved.
    private var leavesEditsUnsaved: Bool {
        session.isEdited && !session.currentEdits.matches(
            exported: effectiveSettings, baseline: session.baselineEdits, duration: player.duration)
    }

    private var effectiveSettings: ExportSettings {
        settings.effective(range: activeRange)
    }

    private var problems: [String] {
        guard let source else { return [] }
        return effectiveSettings.problemMessages(for: source)
    }

    private var canExport: Bool {
        source != nil && problems.isEmpty && displayedRange.upperBound > displayedRange.lowerBound && session.file != nil
    }

    /// Checks whether stream-copying is valid, including picture/geometry/size that `effective(range:)` strips.
    private var copyProblems: [String] {
        guard let source else { return [] }
        var copy = settings
        copy.videoCodec = .copy
        copy.range = activeRange
        return copy.problemMessages(for: source)
    }

    private func isCopied(_ streamIndex: Int, audio: Bool) -> Bool {
        let selection = audio ? settings.audio : settings.subtitles
        switch selection {
        case .none: return false
        case .all: return true
        case .streams(let indices): return indices.contains(streamIndex)
        }
    }

    private func setCopied(_ copied: Bool, streamIndex: Int, audio: Bool) {
        let all = audio ? audioTracks.map(\.streamIndex) : subtitleTracks.map(\.streamIndex)
        var indices = Set(all.filter { isCopied($0, audio: audio) })
        if copied { indices.insert(streamIndex) } else { indices.remove(streamIndex) }
        let selection: ExportTrackSelection = indices.isEmpty ? .none
            : indices.count == all.count ? .all : .streams(all.filter(indices.contains))
        if audio { settings.audio = selection } else { settings.subtitles = selection }
    }

    private func conformDynamicRange() {
        settings.conformDynamicRange(to: source)
    }

    /// Mirrors Mac Save: source container, stream copy unless processed, keeping every track and trimmed span.
    private func configure() {
        guard case .editing = phase, source == nil, let file = session.file, let decoder = player.decoder else { return }
        session.commitEdits()
        player.pause()
        trimSelection = ExportSettings.effectiveTrimSelection(player.editRange, duration: player.duration)
        usesTrimSelection = trimSelection != nil
        var inspected = MediaExporter.source(decoder)
        let videoStream = decoder.selectedVideoStreamIndex
        let track = player.videoTracks.first { $0.streamIndex == videoStream }
        hasFullEnhancementLayer = track?.dolbyVisionFEL
        hasBlackBarMetadata = player.hasBlackBarMetadata
        baseVideoInfo = player.videoInfo
        // Plain HDR10 offers Dolby Vision only once its pictures have shown HDR10+.
        inspected.hasHDR10Plus = track?.hasHDR10Plus ?? false
        audioTracks = player.audioTracks.filter { $0.sourceURL == nil }
        subtitleTracks = player.subtitleTracks.filter { $0.sourceURL == nil }
        source = inspected
        settings.videoStreamIndex = inspected.videoStreamIndex
        settings.hardware = .preferences(forExport: true)
        settings.picture = player.pictureAdjustments
        settings.picture.comparison = .off
        settings.geometry = player.geometryOverrides
        settings.prepareTextSubtitles(from: player, file: file)
        settings.container = .forSaving(file)
        settings.videoCodec = .copy
        if session.isEdited {
            // An edited file starts as a Save: every source track, so finishing records the edits.
            settings.audio = .all
            settings.subtitles = .all
            settings.textSubtitles = []
        }
        if session.saveNeedsReencoding || !copyProblems.isEmpty {
            settings.videoCodec = .hevc
        }
        settings.conformCodecToContainer()
        conformDynamicRange()
    }

    // MARK: Export

    private func export() {
        guard let file = session.file else { return }
        session.commitEdits()
        player.pause()
        let plan = effectiveSettings
        let savedEdits = session.currentEdits
        let savedBaseline = session.baselineEdits
        let savedDuration = player.duration
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(plan.suggestedName(for: file))
        session.busy = true
        player.pause()
        phase = .exporting(ExportProgress(fraction: 0, pictures: 0))
        run.removeOutput()
        run.folder = folder
        run.task = Task {
            defer { session.busy = false; run.task = nil }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let outcome = try await MediaExporter(source: file, output: url, settings: plan).run { update in
                    Task { @MainActor in
                        if case .exporting = phase { phase = .exporting(update) }
                    }
                }
                // Records the edits as saved only when this file includes all of them.
                session.markSaved(
                    edits: savedEdits, baseline: savedBaseline,
                    duration: savedDuration, exported: plan)
                phase = .finished(url, note: outcome.note)
                share = ShareFile(url: url)
            } catch is CancellationError {
                phase = .editing
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Progress and results

    private func progressSection(_ progress: ExportProgress) -> some View {
        Section {
            if case .preparing = progress.phase {
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else {
                ProgressView(value: progress.fraction)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(progress.activityText)
                if let detail = progress.detailText {
                    Text(detail).monospacedDigit()
                }
                if !progress.stages.isEmpty {
                    Text("Processing: " + progress.stages.joined(separator: " → ")).lineLimit(2)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            Button("Stop", role: .cancel) { run.task?.cancel() }
        } header: {
            Text("Exporting \(session.file?.lastPathComponent ?? "")…")
        }
    }

    private func finished(_ url: URL, note: String?) -> some View {
        Section {
            Label("Exported \(url.lastPathComponent)", systemImage: "checkmark.circle")
            if let note { Text(note).foregroundStyle(.secondary).font(.callout) }
            Button("Share…") { share = ShareFile(url: url) }
            Button("Change Options") { phase = .editing }
        }
    }

    private func failed(_ message: String) -> some View {
        Section {
            Label("Export Failed", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Text(message).foregroundStyle(.secondary).textSelection(.enabled)
            Button("Back") { phase = .editing }
        }
    }
}

extension View {
    /// Partial-height player sheet: medium/large detents, background interaction and default accent.
    func playerSheet(session: PhoneSession) -> some View {
        self
            .tint(.accentColor)
            .modifier(PlayerSheetDetents())
            .presentationContentInteraction(.scrolls)
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            .modifier(ReportsSheetTop(session: session))
    }
}

/// Running export and output owned by the panel, so the export outlives form sections that come and go.
@MainActor @Observable final class ExportRun {
    @ObservationIgnored var task: Task<Void, Never>?
    /// Form state for the sheet toolbar, which sits outside the form's sections.
    var canStart = false
    var isEditing = true
    var isFinished = false
    @ObservationIgnored var start: (() -> Void)?
    /// The temporary folder holding the last export, kept for sharing again.
    @ObservationIgnored var folder: URL?

    func removeOutput() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }

    func finish() {
        task?.cancel()
        task = nil
        removeOutput()
    }
}

struct PlayerSheetDetents: ViewModifier {
    @State private var detent: PresentationDetent = .medium
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let partial = detent == .medium && verticalSizeClass != .compact
        content
            .scrollContentBackground(partial ? .hidden : .automatic)
            .background {
                Color.black.opacity(partial ? 0.32 : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: partial)
            }
            .presentationDetents([.medium, .large], selection: $detent)
    }
}

struct ReportsSheetTop: ViewModifier {
    let session: PhoneSession

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { session.sheetTop = $0 }
            .onDisappear { session.sheetTop = nil }
    }
}
