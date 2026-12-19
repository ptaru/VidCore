import AppKit
import Observation
import UniformTypeIdentifiers
import VidCoreEngine

@Observable
@MainActor
final class ExportController {
    enum Phase: Equatable {
        case editing
        case exporting(ExportProgress)
        case finished(URL, note: String?)
        case failed(String)
    }

    enum Mode: Equatable {
        case export
        case save(requiresReencoding: Bool)
    }

    static let heights = ExportSettings.offeredHeights

    let sourceURL: URL
    let trimSelection: ClosedRange<Double>?
    var settings: ExportSettings
    var usesTrimSelection: Bool
    private(set) var source: ExportSource?
    private(set) var phase = Phase.editing
    private(set) var mode = Mode.export
    var isSaving: Bool { if case .save = mode { return true }; return false }
    var saveRequiresReencoding: Bool { if case .save(let reencodes) = mode { return reencodes }; return false }
    let audioTracks: [AudioTrackInfo]
    let subtitleTracks: [SubtitleTrackInfo]
    /// Whether Dolby Vision Profile 7 has a full enhancement layer; nil until decoded.
    let hasFullEnhancementLayer: Bool?
    let hasBlackBarMetadata: Bool
    /// Whether playback has decoded HDR10+ metadata in the exported stream.
    private let hasHDR10Plus: Bool
    private let baseVideoInfo: VideoInfo?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Set for a Save: runs once with whether the file was written, the settings used, and any note.
    @ObservationIgnored private var onSaveFinished: ((Bool, ExportSettings?, String?) -> Void)?
    @ObservationIgnored private var onSaveStarted: (() -> Void)?
    @ObservationIgnored private var onSaveDismissed: (() -> Void)?
    @ObservationIgnored private var savesByCopying = false

    /// Starts from window picture settings, orientation and trim selection; playback-only stages excluded.
    init(viewModel: PlayerViewModel) {
        sourceURL = viewModel.url
        trimSelection = ExportSettings.effectiveTrimSelection(viewModel.editRange, duration: viewModel.duration)
        usesTrimSelection = trimSelection != nil
        var settings = ExportSettings()
        settings.picture = viewModel.player.pictureAdjustments
        settings.picture.comparison = .off
        settings.geometry = viewModel.geometryOverrides
        settings.hardware = .preferences(forExport: true)
        // Export the video track being previewed, not the file's default.
        let videoStream = viewModel.player.decoder?.selectedVideoStreamIndex
        settings.videoStreamIndex = videoStream
        settings.prepareTextSubtitles(from: viewModel.player, file: viewModel.url)
        self.settings = settings
        audioTracks = viewModel.player.audioTracks.filter { $0.sourceURL == nil }
        subtitleTracks = viewModel.player.subtitleTracks.filter { $0.sourceURL == nil }
        let track = viewModel.player.videoTracks.first { $0.streamIndex == videoStream }
        hasFullEnhancementLayer = track?.dolbyVisionFEL
        hasHDR10Plus = track?.hasHDR10Plus ?? false
        hasBlackBarMetadata = viewModel.player.hasBlackBarMetadata
        baseVideoInfo = viewModel.player.videoInfo
    }

    /// Configures a Save: trimmed span, every track, source container. When `copies`, video is
    /// stream-copied from the keyframe at/before trim start with rotation/flips as display matrix;
    /// otherwise export options open, set to re-encode with the window's picture.
    func configureForSaving(
        copies: Bool,
        onStarted: @escaping () -> Void,
        onFinished: @escaping (Bool, ExportSettings?, String?) -> Void,
        onDismissed: @escaping () -> Void
    ) {
        mode = .save(requiresReencoding: !copies)
        onSaveStarted = onStarted
        onSaveFinished = onFinished
        onSaveDismissed = onDismissed
        savesByCopying = copies
        usesTrimSelection = trimSelection != nil
        settings.container = .forSaving(sourceURL)
        settings.videoCodec = copies ? .copy : .hevc
        settings.conformCodecToContainer()
        settings.audio = .all
        settings.subtitles = .all
        // A Save keeps the file as it is; adding tracks is for Export.
        settings.textSubtitles = []
    }

    /// Saves after asking where; false (show export options) when re-encoding or source can't be copied.
    func save(window: NSWindow?) async -> Bool {
        await load()
        guard !Task.isCancelled, savesByCopying, problems.isEmpty, source != nil else { return false }
        export(window: window)
        return true
    }

    func load() async {
        guard source == nil else { return }
        source = await MediaExporter.source(of: sourceURL, videoStreamIndex: settings.videoStreamIndex)
        // Plain HDR10 offers Dolby Vision only once its pictures have shown HDR10+.
        source?.hasHDR10Plus = hasHDR10Plus
    }

    var effectiveDisplayGeometry: VideoDisplayGeometry {
        baseVideoInfo?.displayGeometry(overrides: settings.geometry) ?? VideoDisplayGeometry()
    }

    /// Disabled for Dolby Vision: the RPU carries Level 5 black-bar metadata for players.
    var showBlackBars: Bool {
        guard let source else { return false }
        return effectiveSettings.color(for: source) != .dolbyVision
    }

    var processingContext: VideoProcessingContext {
        settings.processingContext(for: source, geometry: effectiveDisplayGeometry)
    }

    /// Valid range choices for the current source, container and codec; empty when only SDR is possible.
    var dynamicRanges: [ExportDynamicRange] {
        guard let source else { return [] }
        return settings.dynamicRanges(for: source)
    }

    var isGIF: Bool { settings.container == .gif }

    var reconstructionNote: String? {
        guard let source else { return nil }
        return source.reconstructionNote(
            color: effectiveSettings.color(for: source), hasFullEnhancementLayer: hasFullEnhancementLayer)
    }

    // MARK: - Tracks

    func isCopied(_ streamIndex: Int, audio: Bool) -> Bool {
        let selection = audio ? settings.audio : settings.subtitles
        switch selection {
        case .none: return false
        case .all: return true
        case .streams(let indices): return indices.contains(streamIndex)
        }
    }

    func setCopied(_ copied: Bool, streamIndex: Int, audio: Bool) {
        let all = audio ? audioTracks.map(\.streamIndex) : subtitleTracks.map(\.streamIndex)
        var indices = Set(all.filter { isCopied($0, audio: audio) })
        if copied { indices.insert(streamIndex) } else { indices.remove(streamIndex) }
        let selection: ExportTrackSelection = indices.isEmpty ? .none
            : indices.count == all.count ? .all : .streams(all.filter(indices.contains))
        if audio { settings.audio = selection } else { settings.subtitles = selection }
    }

    var containers: [ExportContainer] {
        isSaving ? ExportContainer.allCases.filter { $0 != .gif } : ExportContainer.allCases
    }

    var codecs: [ExportVideoCodec] {
        let supported = settings.container.codecs
        return saveRequiresReencoding ? supported.filter { $0 != .copy } : supported
    }

    var problems: [String] {
        guard let source else { return [] }
        return effectiveSettings.problemMessages(for: source)
    }

    var effectiveSettings: ExportSettings {
        settings.effective(range: usesTrimSelection ? trimSelection : nil)
    }

    var canExport: Bool { source != nil && problems.isEmpty && phase == .editing }

    func containerChanged() {
        settings.conformCodecToContainer()
        codecChanged()
    }

    func codecChanged() {
        settings.conformDynamicRange(to: source)
    }

    func export(window: NSWindow?) {
        let panel = NSSavePanel()
        let container = settings.container
        panel.allowedContentTypes = [UTType(filenameExtension: container.fileExtension) ?? .movie]
        panel.nameFieldStringValue = suggestedName
        panel.directoryURL = sourceURL.deletingLastPathComponent()
        // The view model owns this controller while the panel is up, so it needn't keep itself alive.
        let start = { [weak self] (response: NSApplication.ModalResponse) in
            guard let self else { return }
            guard response == .OK, let url = panel.url else {
                finishSave(false, exported: nil, note: nil)
                return
            }
            self.start(output: url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: start) } else { start(panel.runModal()) }
    }

    /// Source name with container extension, marked so it never names the source itself.
    var suggestedName: String { effectiveSettings.suggestedName(for: sourceURL) }

    private func start(output: URL) {
        let runSettings = effectiveSettings
        let exporter = MediaExporter(source: sourceURL, output: output, settings: runSettings)
        phase = .exporting(ExportProgress(fraction: 0, pictures: 0))
        onSaveStarted?()
        onSaveStarted = nil
        let accessing = output.startAccessingSecurityScopedResource()
        task = Task { [weak self] in
            defer { if accessing { output.stopAccessingSecurityScopedResource() } }
            do {
                let outcome = try await exporter.run { progress in
                    Task { @MainActor in
                        guard let self, case .exporting = self.phase else { return }
                        self.phase = .exporting(progress)
                    }
                }
                guard let self else { return }
                if onSaveFinished != nil {
                    if outcome.note != nil {
                        phase = .finished(output, note: outcome.note)
                    }
                    finishSave(true, exported: runSettings, note: outcome.note)
                } else {
                    phase = .finished(output, note: outcome.note)
                }
            } catch is CancellationError {
                self?.phase = .editing
                self?.finishSave(false, exported: nil, note: nil)
            } catch {
                self?.phase = .failed(error.localizedDescription)
                self?.finishSave(false, exported: nil, note: nil)
            }
        }
    }

    private func finishSave(_ saved: Bool, exported: ExportSettings?, note: String?) {
        let finished = onSaveFinished
        onSaveFinished = nil
        onSaveStarted = nil
        if !saved || note == nil {
            onSaveDismissed = nil
        }
        finished?(saved, exported, note)
    }

    func sheetDidDisappear() {
        cancel()
        let dismissed = onSaveDismissed
        onSaveDismissed = nil
        dismissed?()
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func reveal() {
        if case .finished(let url, _) = phase { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    func dismissResult() { phase = .editing }
}
