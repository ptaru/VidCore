// The app's Settings window. Picture and subtitle choices are defaults for new windows;
// changes made from a player window apply only to that window.

import CoreMedia
import SwiftUI
import VideoToolbox
import VidCoreEngine

struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general, video, processing, addOns, audio, subtitles, screenshots, airPlay, system

        var id: Self { self }

        var title: String {
            switch self {
            case .general: "General"
            case .video: "Video"
            case .processing: "Processing"
            case .addOns: "Add-ons"
            case .audio: "Audio"
            case .subtitles: "Subtitles"
            case .screenshots: "Screenshots"
            case .airPlay: "AirPlay"
            case .system: "System"
            }
        }

        var systemImage: String {
            switch self {
            case .general: "gearshape"
            case .video: "film"
            case .processing: "wand.and.stars"
            case .addOns: "square.and.arrow.down"
            case .audio: "waveform"
            case .subtitles: "captions.bubble"
            case .screenshots: "camera"
            case .airPlay: "airplay.video"
            case .system: "puzzlepiece.extension"
            }
        }
    }

    @SceneStorage("settingsPane") private var pane: Pane = .general
    @State private var sheet: SettingsSheet?

    var body: some View {
        TabView(selection: $pane) {
            tab(.general) { GeneralSettingsView() }
            tab(.video) { VideoSettingsView() }
            tab(.processing) { ProcessingSettingsView() }
            tab(.addOns) { AddOnsSettingsView() }
            tab(.audio) { AudioSettingsView() }
            tab(.subtitles) { SubtitleSettingsView() }
            tab(.screenshots) { ScreenshotSettingsView() }
            tab(.airPlay) { AirPlaySettingsView() }
            tab(.system) { SystemSettingsView() }
        }
        .frame(width: 640, height: 520)
        .environment(\.presentSettingsSheet, PresentSettingsSheetAction { sheet = SettingsSheet(content: $0) })
        .sheet(item: $sheet) { sheet in
            // Sheets opened from inside this one attach to it as usual.
            sheet.content.environment(\.presentSettingsSheet, nil)
        }
    }

    private func tab(_ pane: Pane, @ViewBuilder content: () -> some View) -> some View {
        content()
            .formStyle(.grouped)
            .tabItem { Label(pane.title, systemImage: pane.systemImage) }
            .tag(pane)
    }
}

/// Presents a sheet over the Settings window. A `.sheet` attached inside a Settings
/// tab is never shown, so tab content presents through this action instead.
struct PresentSettingsSheetAction {
    fileprivate let present: @MainActor (AnyView) -> Void

    @MainActor
    func callAsFunction(@ViewBuilder _ content: () -> some View) {
        present(AnyView(content()))
    }
}

extension EnvironmentValues {
    /// Set by `SettingsView`; nil outside the Settings window.
    @Entry var presentSettingsSheet: PresentSettingsSheetAction?
}

private struct SettingsSheet: Identifiable {
    let id = UUID()
    let content: AnyView
}

struct RestoreDefaultsSection: View {
    /// Full scope of the reset, shown as the button's tooltip.
    let detail: String
    /// What is kept, shown beside the button when worth stating; nil when reset scope is self-evident.
    var kept: String? = nil
    let action: () -> Void

    var body: some View {
        Section {
            HStack {
                if let kept {
                    Text(kept)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Restore Defaults", action: action)
                    .help(detail)
            }
        }
    }
}

private struct GeneralSettingsView: View {
    @AppStorage(Preferences.Key.resumePlayback) private var resumePlayback = true
    @AppStorage(Preferences.Key.rememberVolume) private var rememberVolume = true
    @AppStorage(Preferences.Key.doubleClickToFullScreen) private var doubleClickToFullScreen = true
    @AppStorage(Preferences.Key.singleClickToPause) private var singleClickToPause = false
    @AppStorage(Preferences.Key.showTimelinePreviews) private var showTimelinePreviews = true
    @AppStorage(Preferences.Key.newWindowSize) private var newWindowSize = NewWindowSize.standard
    @AppStorage(Preferences.Key.lockAspectRatio) private var lockAspectRatio = true
    @AppStorage(Preferences.Key.warnAboutUnsavedEdits) private var warnAboutUnsavedEdits = false

    var body: some View {
        Form {
            Section("Playback") {
                Toggle("Resume playback", isOn: $resumePlayback)
                Toggle("Remember volume", isOn: $rememberVolume)
                Toggle("Double-click to toggle full screen", isOn: $doubleClickToFullScreen)
                Toggle("Click to play or pause", isOn: $singleClickToPause)
                Toggle("Timeline previews", isOn: $showTimelinePreviews)
                    .help("Show video previews when hovering over the timeline. Turn off to avoid decoding extra video frames for previews.")
            }
            Section("Windows") {
                Picker("New windows open at", selection: $newWindowSize) {
                    ForEach(NewWindowSize.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Lock aspect ratio", isOn: $lockAspectRatio)
                Toggle("Ask to save edits", isOn: $warnAboutUnsavedEdits)
                    .help("Applies to trims and picture changes. When off, edits are kept until the window closes, without the Edited mark or save prompts.")
            }
            Section("History") {
                LabeledContent("Recent files") {
                    Button("Clear") { RecentDocuments.shared.clear() }
                        .disabled(RecentDocuments.shared.urls.isEmpty)
                }
                LabeledContent("Saved playback positions") {
                    Button("Clear") { PlaybackHistoryManager.shared.clearResumePositions() }
                }
            }
            RestoreDefaultsSection(detail: "Playback and window options. History is kept.", kept: "History is kept.") {
                Preferences.reset(Preferences.Key.general)
            }
        }
    }
}

private struct VideoSettingsView: View {
    @AppStorage(Preferences.Key.hardwareDecodeH264) private var decodePlaybackH264 = true
    @AppStorage(Preferences.Key.hardwareDecodeHEVC) private var decodePlaybackHEVC = true
    @AppStorage(Preferences.Key.hardwareDecodeVP9) private var decodePlaybackVP9 = true
    @AppStorage(Preferences.Key.hardwareDecodeAV1) private var decodePlaybackAV1 = true
    @AppStorage(Preferences.Key.hardwareDecodeProRes) private var decodePlaybackProRes = true
    @AppStorage(Preferences.Key.hardwareDecodeExportH264) private var decodeExportH264 = true
    @AppStorage(Preferences.Key.hardwareDecodeExportHEVC) private var decodeExportHEVC = true
    @AppStorage(Preferences.Key.hardwareDecodeExportVP9) private var decodeExportVP9 = false
    @AppStorage(Preferences.Key.hardwareDecodeExportAV1) private var decodeExportAV1 = true
    @AppStorage(Preferences.Key.hardwareDecodeExportProRes) private var decodeExportProRes = true
    @AppStorage(Preferences.Key.hardwareEncodeH264) private var hardwareEncodeH264 = true
    @AppStorage(Preferences.Key.hardwareEncodeHEVC) private var hardwareEncodeHEVC = true
    @AppStorage(Preferences.Key.hardwareEncodeProRes) private var hardwareEncodeProRes = true
    @AppStorage(Preferences.Key.deinterlaceMode) private var mode = VideoDeinterlaceMode.automatic
    @AppStorage(Preferences.Key.deinterlaceRate) private var rate = VideoDeinterlaceRate.field
    @AppStorage(Preferences.Key.deinterlaceInterpolation) private var interpolation = VideoDeinterlaceInterpolation.sharp
    @AppStorage(Preferences.Key.deinterlaceDominance) private var dominance = VideoFieldDominance.automatic
    @AppStorage(Preferences.Key.nativeMatroskaDemuxing) private var nativeMatroskaDemuxing = true

    private static let supportsHardwareAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    @ViewBuilder
    private func decodeRow(_ name: String, playback: Binding<Bool>, export: Binding<Bool>) -> some View {
        HStack {
            Text(name)
            Spacer()
            Toggle("", isOn: playback)
                .labelsHidden()
                .frame(width: 64)
            Toggle("", isOn: export)
                .labelsHidden()
                .frame(width: 64)
        }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Codec")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Playback")
                        .foregroundStyle(.secondary)
                        .frame(width: 64)
                    Text("Export")
                        .foregroundStyle(.secondary)
                        .frame(width: 64)
                }
                .font(.caption)
                decodeRow("H.264", playback: $decodePlaybackH264, export: $decodeExportH264)
                decodeRow("HEVC", playback: $decodePlaybackHEVC, export: $decodeExportHEVC)
                decodeRow("VP9", playback: $decodePlaybackVP9, export: $decodeExportVP9)
                if Self.supportsHardwareAV1 {
                    decodeRow("AV1", playback: $decodePlaybackAV1, export: $decodeExportAV1)
                }
                decodeRow("ProRes", playback: $decodePlaybackProRes, export: $decodeExportProRes)
            } header: {
                Text("Hardware Decoding")
            } footer: {
                Text("Hardware is usually faster and uses less power; VP9 software decoding may be faster but uses more power. Playback changes apply to newly opened windows.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("H.264", isOn: $hardwareEncodeH264)
                Toggle("HEVC", isOn: $hardwareEncodeHEVC)
                Toggle("ProRes", isOn: $hardwareEncodeProRes)
            } header: {
                Text("Hardware Encoding")
            } footer: {
                Text("Hardware encoding is generally faster, but may produce larger files at the same quality.")
                    .foregroundStyle(.secondary)
            }
            Section {
                VideoDeinterlaceControls(settings: Binding(
                    get: {
                        var settings = VideoDeinterlaceSettings()
                        settings.mode = mode
                        settings.rate = rate
                        settings.interpolation = interpolation
                        settings.dominance = dominance
                        return settings
                    },
                    set: {
                        mode = $0.mode
                        rate = $0.rate
                        interpolation = $0.interpolation
                        dominance = $0.dominance
                    }
                ))
            } header: {
                Text("Deinterlacing")
            } footer: {
                Text("Open windows follow these unless changed there.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Use VidCore's reader", isOn: $nativeMatroskaDemuxing)
                    .help("Applies to MKV and WebM files in newly opened windows. Files it can't read, and AirPlay, use FFmpeg as before.")
            } header: {
                Text("Matroska")
            } footer: {
                Text("Turn off to open every Matroska file with FFmpeg.")
                    .foregroundStyle(.secondary)
            }
            RestoreDefaultsSection(detail: "Hardware decoding, encoding, deinterlacing and the Matroska reader.") {
                Preferences.reset(Preferences.Key.video)
            }
        }
    }
}

private struct ProcessingSettingsView: View {
    @State private var processing = Preferences.processing

    var body: some View {
        Form {
            VideoProcessingProfilesSection()
            DisplayCalibrationSection()
            VideoProcessingControls(
                settings: $processing,
                shaderFooter: "Run in name order. Applies where no profile matches; open windows follow it unless changed there."
            )
            RestoreDefaultsSection(detail: "Scaling, filters, HDR, shaders and the neural model. Profiles and display calibration are kept.", kept: "Profiles and display calibration are kept.") {
                processing = VideoProcessingSettings()
            }
        }
        .onChange(of: processing) { Preferences.setProcessing(processing) }
    }
}

private struct DisplayCalibrationSection: View {
    @State private var calibrations = Preferences.displayCalibrations
    @State private var connected = DisplayIdentifier.connectedDisplays()
    @State private var luts = CalibrationLUTLibrary.availableLUTs()

    private var entries: [(id: String, name: String, isConnected: Bool)] {
        var list = connected.map { (id: $0.id, name: $0.name, isConnected: true) }
        let connectedIDs = Set(connected.map(\.id))
        for saved in calibrations where !connectedIDs.contains(saved.displayID) {
            list.append((id: saved.displayID, name: saved.displayName, isConnected: false))
        }
        return list
    }

    var body: some View {
        Section {
            ForEach(entries, id: \.id) { entry in
                DisclosureGroup {
                    calibrationForm(for: entry.id, name: entry.name)
                } label: {
                    HStack {
                        Text(entry.name)
                        if !entry.isConnected {
                            Text("Disconnected")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let cal = calibrations.first(where: { $0.displayID == entry.id }), !cal.isEmpty {
                            Text("Custom")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Text("Per-Display Calibration")
        } footer: {
            Text("Switches automatically when a window moves between displays.")
                .foregroundStyle(.secondary)
        }
        .onAppear {
            connected = DisplayIdentifier.connectedDisplays()
            luts = CalibrationLUTLibrary.availableLUTs()
        }
        .onChange(of: calibrations) { Preferences.setDisplayCalibrations(calibrations) }
    }

    private func binding(for id: String, name: String) -> Binding<DisplayCalibration> {
        Binding(
            get: {
                calibrations.first(where: { $0.displayID == id })
                    ?? DisplayCalibration(displayID: id, displayName: name)
            },
            set: { updated in
                if let index = calibrations.firstIndex(where: { $0.displayID == id }) {
                    calibrations[index] = updated
                } else {
                    calibrations.append(updated)
                }
            }
        )
    }

    @ViewBuilder
    private func calibrationForm(for id: String, name: String) -> some View {
        let cal = binding(for: id, name: name)
        Picker("HDR Tone Mapping", selection: cal.toneMapping) {
            Text("Default").tag(VideoHDRToneMapping?.none)
            ForEach(VideoHDRToneMapping.allCases, id: \.self) { mode in
                Text(mode.label).tag(Optional(mode))
            }
        }
        Picker("Target Peak Brightness", selection: cal.hdrTargetPeakNits) {
            Text("Default").tag(Double?.none)
            Text("Automatic (Display Headroom)").tag(Optional(0.0))
            ForEach([100.0, 200.0, 300.0, 400.0, 600.0, 1000.0, 1600.0], id: \.self) { nits in
                Text("\(Int(nits)) nits").tag(Optional(nits))
            }
        }
        Picker("SDR LUT", selection: cal.sdrLUT) {
            Text("Default").tag(String?.none)
            ForEach(luts, id: \.self) { lut in
                Text(lut).tag(Optional(lut))
            }
        }
        Picker("HDR LUT", selection: cal.hdrLUT) {
            Text("Default").tag(String?.none)
            ForEach(luts, id: \.self) { lut in
                Text(lut).tag(Optional(lut))
            }
        }
        if !cal.wrappedValue.isEmpty {
            Button("Reset Calibration") {
                calibrations.removeAll { $0.displayID == id }
            }
        }
    }
}

private struct AudioSettingsView: View {
    @AppStorage("TrueHDNormalisesDialogue") private var normalisesTrueHDDialogue = false
    @AppStorage(TrueHDLayout.preferenceKey) private var spatialLayout = TrueHDLayout.seven.rawValue
    @AppStorage(BitstreamAudioOutput.preferenceKey) private var bitstreamToReceiver = false
    private let outputDevices = AudioOutputDevices.shared

    var body: some View {
        Form {
            Section {
                Picker("Device", selection: Binding(
                    get: { outputDevices.selectedUID },
                    set: { outputDevices.select($0) }
                )) {
                    Text("System Default").tag(nil as String?)
                    ForEach(outputDevices.devices) { device in
                        Text(device.name).tag(device.id as String?)
                    }
                    if outputDevices.isSelectionMissing, let uid = outputDevices.selectedUID {
                        Text("Unavailable Device").tag(uid as String?)
                    }
                }
                .accessibilityLabel("Output Device")
                Toggle("Bitstream to receiver", isOn: $bitstreamToReceiver)
                    .help("Sends AC-3, E-AC-3 and TrueHD to an HDMI receiver undecoded.")
            } header: {
                Text("Output")
            } footer: {
                Text("Bitstreaming takes the device exclusively. Applies from the next file.")
                    .foregroundStyle(.secondary)
            }
            if #available(macOS 26, *) {
                Section {
                    Toggle("Normalise TrueHD dialogue level", isOn: $normalisesTrueHDDialogue)
                    Picker("Speaker layout", selection: $spatialLayout) {
                        Text("Automatic").tag(TrueHDLayout.automatic)
                        ForEach(TrueHDLayout.allCases, id: \.rawValue) { layout in
                            Text(layout.name).tag(layout.rawValue)
                        }
                    }
                    .help("Changes apply when local decoding starts.")
                } header: {
                    Text("TrueHD Atmos and DTS:X")
                } footer: {
                    Text("Automatic uses 9.1.6 when reported, otherwise 7.1.4. Receiver bitstreaming takes priority.")
                }
            }
            RestoreDefaultsSection(detail: "System default output, 7.1.4 spatial audio, no bitstreaming.") {
                spatialLayout = TrueHDLayout.seven.rawValue
                normalisesTrueHDDialogue = false
                outputDevices.select(nil)
                bitstreamToReceiver = false
            }
        }
    }
}

private struct SubtitleSettingsView: View {
    @State private var primary = Preferences.subtitleAppearance(secondary: false)
    @State private var secondary = Preferences.subtitleAppearance(secondary: true)
    @State private var previewSecondary = false

    var body: some View {
        Form {
            Section {
                ZStack {
                    LinearGradient(
                        colors: [Color(white: 0.14), Color(white: 0.24), Color(white: 0.10)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    SubtitleView(
                        subtitle: SubtitleFrame(
                            content: .text("The quick brown fox\njumps over the lazy dog."),
                            startTime: 0, endTime: 1
                        ),
                        appearance: primary
                    )
                    if previewSecondary {
                        SubtitleView(
                            subtitle: SubtitleFrame(
                                content: .text("Secondary subtitle preview"),
                                startTime: 0, endTime: 1
                            ),
                            appearance: secondary
                        )
                    }
                }
                .frame(height: 150)
                .clipShape(.rect(cornerRadius: 8))
                .clipped()
                Toggle("Show secondary subtitle", isOn: $previewSecondary)
            } header: {
                Text("Preview")
            } footer: {
                Text("Plain-text subtitles (SRT, WebVTT) use all controls; ASS/SSA only scale, position and font.")
                    .foregroundStyle(.secondary)
            }
            Section("Primary Subtitles") {
                SubtitleAppearanceControls(appearance: $primary)
            }
            Section {
                SubtitleAppearanceControls(appearance: $secondary, defaultPosition: 1)
            } header: {
                Text("Secondary Subtitles")
            } footer: {
                Text("Open windows follow these unless changed there.")
                    .foregroundStyle(.secondary)
            }
            RestoreDefaultsSection(detail: "Primary and secondary subtitle appearance.") {
                Preferences.reset(Preferences.Key.subtitles(secondary: false) + Preferences.Key.subtitles(secondary: true))
                primary = Preferences.subtitleAppearance(secondary: false)
                secondary = Preferences.subtitleAppearance(secondary: true)
            }
        }
        .onChange(of: primary) { Preferences.setSubtitleAppearance(primary, secondary: false) }
        .onChange(of: secondary) { Preferences.setSubtitleAppearance(secondary, secondary: true) }
    }
}

private struct ScreenshotSettingsView: View {
    @AppStorage(Preferences.Key.includeSubtitlesInScreenshots) private var includeSubtitles = true
    @State private var sdrFormat = ScreenshotFormat.preferred(forHDR: false)
    @State private var hdrFormat = ScreenshotFormat.preferred(forHDR: true)

    var body: some View {
        Form {
            Section("Format") {
                formatPicker("SDR Video", isHDR: false, selection: $sdrFormat)
                formatPicker("HDR Video", isHDR: true, selection: $hdrFormat)
                Toggle("Include subtitles", isOn: $includeSubtitles)
            }
            RestoreDefaultsSection(detail: "Formats and subtitles.") {
                ScreenshotFormat.resetPreferred()
                sdrFormat = ScreenshotFormat.preferred(forHDR: false)
                hdrFormat = ScreenshotFormat.preferred(forHDR: true)
                includeSubtitles = true
            }
        }
        .onChange(of: sdrFormat) { sdrFormat.saveAsPreferred(forHDR: false) }
        .onChange(of: hdrFormat) { hdrFormat.saveAsPreferred(forHDR: true) }
    }

    private func formatPicker(_ title: String, isHDR: Bool, selection: Binding<ScreenshotFormat>) -> some View {
        Picker(title, selection: selection) {
            ForEach(ScreenshotFormat.formats(forHDR: isHDR), id: \.self) { format in
                Text(format.displayLabel(forHDR: isHDR)).tag(format)
            }
        }
    }
}

private struct SystemSettingsView: View {
    @State private var statuses: [String: FileAssociationStatus] = [:]
    @State private var mkvReaderStatus: MediaExtensionStatus = .checking
    @State private var qlPreviewStatus: QuickLookExtensionStatus = .checking
    @State private var qlThumbnailStatus: QuickLookExtensionStatus = .checking
    @State private var associationError: String?
    @State private var isUpdatingAssociations = false
    @State private var refreshTask: Task<Void, Never>?

    private var allFormatsDefault: Bool {
        !FileAssociationFormat.videoFormats.isEmpty
            && FileAssociationFormat.videoFormats.allSatisfy { statuses[$0.id]?.isDefault == true }
    }

    private var extensionsFooter: String {
        if #available(macOS 15.0, *) {
            return "Enable extensions in System Settings → General → Login Items & Extensions (under Media Extensions and Quick Look)."
        }
        return "Enable Quick Look extensions in System Settings → Privacy & Security → Extensions → Quick Look. The MKV & WebM Media Extension requires macOS 15 or later."
    }

    var body: some View {
        Form {
            Section {
                extensionRow(
                    title: "MKV & WebM Format Reader",
                    subtitle: "For QuickTime Player, Final Cut Pro and other apps.",
                    statusView: mkvReaderStatusView
                )
                extensionRow(
                    title: "Quick Look Preview",
                    subtitle: "Play and scrub in Finder with Space.",
                    statusView: quickLookStatusView(qlPreviewStatus)
                )
                extensionRow(
                    title: "Quick Look Thumbnails",
                    subtitle: "Video thumbnails in Finder.",
                    statusView: quickLookStatusView(qlThumbnailStatus)
                )
                HStack {
                    Button("Open System Settings…") {
                        SystemIntegration.openExtensionsSettings()
                    }
                    Spacer()
                    Button("Refresh Status") {
                        scheduleRefresh(showSpinners: true)
                    }
                }
            } header: {
                Text("System Extensions")
            } footer: {
                Text(extensionsFooter)
                    .foregroundStyle(.secondary)
            }

            Section("File Associations") {
                HStack {
                    Spacer()
                    Button("Refresh") {
                        Task { await refreshAssociations() }
                    }
                    .disabled(isUpdatingAssociations)
                    Button("Set All as Default") {
                        setAllAsDefault()
                    }
                    .disabled(allFormatsDefault || isUpdatingAssociations)
                }

                ForEach(FileAssociationFormat.videoFormats) { format in
                    let status = statuses[format.id]
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(format.name)
                            Text(format.extensionsSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if status?.isDefault == true {
                            Label("Default", systemImage: "checkmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(.green)
                        } else {
                            if let appName = status?.currentAppName {
                                Text(appName)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Button("Set Default") {
                                setAsDefault(format)
                            }
                            .disabled(isUpdatingAssociations)
                        }
                    }
                }

                if let associationError {
                    Text(associationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .task {
            async let associations: Void = refreshAssociations()
            async let extensions: Void = refreshExtensions(showSpinners: true)
            _ = await (associations, extensions)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            scheduleRefresh(showSpinners: false)
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
        }
    }

    private func extensionRow<Status: View>(title: String, subtitle: String, statusView: Status) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusView
        }
    }

    @ViewBuilder
    private var mkvReaderStatusView: some View {
        switch mkvReaderStatus {
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .enabled:
            Label("Enabled", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
        case .enabledFromOtherCopy(let path):
            Label("Enabled (Another Copy)", systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .help("Active extension is loaded from \(path)")
        case .disabled:
            Label("Disabled", systemImage: "xmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        case .conflict:
            Label("Conflict", systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        case .handledByOther(let appName, let extensionName):
            Text("Handled by \(appName)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .help("Active Media Extension: \(extensionName)")
        case .notActive:
            Text("Not Active")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .requiresMacOS15:
            Text("Requires macOS 15")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .notBundled:
            Text("Not Bundled")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func quickLookStatusView(_ status: QuickLookExtensionStatus) -> some View {
        switch status {
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .enabled:
            Label("Enabled", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
        case .disabled:
            Label("Disabled", systemImage: "xmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        case .notBundled:
            Text("Not Bundled")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func scheduleRefresh(showSpinners: Bool) {
        refreshTask?.cancel()
        refreshTask = Task {
            async let associations: Void = refreshAssociations()
            async let extensions: Void = refreshExtensions(showSpinners: showSpinners)
            _ = await (associations, extensions)
        }
    }

    private func refreshAssociations() async {
        let next = await SystemIntegration.allAssociationStatuses()
        guard !Task.isCancelled else { return }
        statuses = next
    }

    private func refreshExtensions(showSpinners: Bool) async {
        if showSpinners {
            mkvReaderStatus = .checking
            qlThumbnailStatus = .checking
            qlPreviewStatus = .checking
        }
        async let mkv = SystemIntegration.probeMKVReaderStatus()
        async let thumb = SystemIntegration.probeQuickLookThumbnailStatus()
        async let preview = SystemIntegration.probeQuickLookPreviewStatus()
        let (mkvResult, thumbResult, previewResult) = await (mkv, thumb, preview)
        guard !Task.isCancelled else { return }
        mkvReaderStatus = mkvResult
        qlThumbnailStatus = thumbResult
        qlPreviewStatus = previewResult
    }

    private func setAsDefault(_ format: FileAssociationFormat) {
        associationError = nil
        isUpdatingAssociations = true
        Task {
            do {
                try await SystemIntegration.setDefault(for: format)
            } catch {
                associationError = "Could not set VidCore as default for \(format.name): \(error.localizedDescription)"
            }
            await refreshAssociations()
            isUpdatingAssociations = false
        }
    }

    private func setAllAsDefault() {
        associationError = nil
        isUpdatingAssociations = true
        Task {
            var failed: [String] = []
            for format in FileAssociationFormat.videoFormats where statuses[format.id]?.isDefault != true {
                do {
                    try await SystemIntegration.setDefault(for: format)
                } catch {
                    failed.append(format.name)
                }
            }
            if !failed.isEmpty {
                associationError = "Could not update default app for: \(failed.joined(separator: ", "))."
            }
            await refreshAssociations()
            isUpdatingAssociations = false
        }
    }
}
