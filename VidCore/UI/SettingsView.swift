// Picture and subtitle choices are defaults for new windows; changes from a player window apply only to that window.

import SwiftUI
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
            tab(.audio) { AudioSettingsView(openAddOns: { pane = .addOns }) }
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

/// Settings tab `.sheet` is never shown, so tab content presents through this action over the Settings window.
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
    @AppStorage(Preferences.Key.resumePlayback) private var resumePlayback = ResumePlayback.standard
    @AppStorage(Preferences.Key.rememberVolume) private var rememberVolume = true
    @AppStorage(Preferences.Key.doubleClickToFullScreen) private var doubleClickToFullScreen = true
    @AppStorage(Preferences.Key.singleClickToPause) private var singleClickToPause = false
    @AppStorage(Preferences.Key.pinchAction) private var pinchAction = PinchAction.resizeWindow
    @AppStorage(Preferences.Key.showTimelinePreviews) private var showTimelinePreviews = true
    @AppStorage(Preferences.Key.newWindowSize) private var newWindowSize = NewWindowSize.standard
    @AppStorage(Preferences.Key.lockAspectRatio) private var lockAspectRatio = true
    @AppStorage(Preferences.Key.warnAboutUnsavedEdits) private var warnAboutUnsavedEdits = false
    @AppStorage(Preferences.Key.playlistEndAction) private var playlistEndAction = PlaylistEndAction.playNextInFolder
    @AppStorage(Preferences.Key.showUpNext) private var showUpNext = true
    @AppStorage(Preferences.Key.openFilesAsPlaylist) private var openFilesAsPlaylist = true

    var body: some View {
        Form {
            Section("Playback") {
                Picker("Resume playback", selection: $resumePlayback) {
                    ForEach(ResumePlayback.allCases) { Text($0.title).tag($0) }
                }
                .help("Start files from where you left off.")
                Toggle("Remember volume", isOn: $rememberVolume)
                Toggle("Double-click to toggle full screen", isOn: $doubleClickToFullScreen)
                Toggle("Click to play or pause", isOn: $singleClickToPause)
                Picker("Pinch to zoom", selection: $pinchAction) {
                    ForEach(PinchAction.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .help("Action for a two-finger trackpad pinch.")
                Toggle("Timeline previews", isOn: $showTimelinePreviews)
                    .help("Turn off to avoid decoding extra frames while hovering.")
            }
            TransportSettingsSection()
            Section("Playlists") {
                Picker("When a file ends", selection: $playlistEndAction) {
                    ForEach(PlaylistEndAction.allCases) { Text($0.title).tag($0) }
                }
                .help("For a file opened on its own, or the last item of a playlist. Playing the next file in a folder may ask once for access to that folder.")
                Toggle("Show “Up Next” before the end", isOn: $showUpNext)
                Picker("Open several files as", selection: $openFilesAsPlaylist) {
                    Text("One playlist").tag(true)
                    Text("Separate windows").tag(false)
                }
            }
            Section("Windows") {
                Picker("New windows open at", selection: $newWindowSize) {
                    ForEach(NewWindowSize.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Lock aspect ratio", isOn: $lockAspectRatio)
                Toggle("Ask to save edits", isOn: $warnAboutUnsavedEdits)
                    .help("Applies to trims and picture changes. When off, edits are kept until the window closes, without the Edited mark or save prompts.")
            }
            SoftwareUpdateSection()
            Section("History") {
                LabeledContent("Recent files") {
                    Button("Clear") { RecentDocuments.shared.clear() }
                        .disabled(RecentDocuments.shared.urls.isEmpty)
                }
                LabeledContent("Saved playback positions") {
                    Button("Clear") { PlaybackHistoryManager.shared.clearResumePositions() }
                }
            }
            RestoreDefaultsSection(detail: "Playback and window options.", kept: "History is kept.") {
                Preferences.reset(Preferences.Key.general)
            }
        }
    }
}

private struct VideoSettingsView: View {
    @AppStorage(Preferences.Key.deinterlaceMode) private var mode = VideoDeinterlaceMode.automatic
    @AppStorage(Preferences.Key.deinterlaceRate) private var rate = VideoDeinterlaceRate.field
    @AppStorage(Preferences.Key.deinterlaceInterpolation) private var interpolation = VideoDeinterlaceInterpolation.sharp
    @AppStorage(Preferences.Key.deinterlaceDominance) private var dominance = VideoFieldDominance.automatic
    @AppStorage(Preferences.Key.nativeMatroskaDemuxing) private var nativeMatroskaDemuxing = true
    @AppStorage(Preferences.Key.nativeISOBMFFDemuxing) private var nativeISOBMFFDemuxing = true

    var body: some View {
        Form {
            CodecSettingsSections(playbackNote: "Playback changes apply to newly opened windows.")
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
            }
            Section {
                Toggle("Use VidCore's reader", isOn: $nativeISOBMFFDemuxing)
                    .help("Applies to MP4 and QuickTime files in newly opened windows. Files it can't read, and AirPlay, use FFmpeg as before.")
            } header: {
                Text("MP4 and QuickTime")
            }
            RestoreDefaultsSection(detail: "System decoding and encoding, deinterlacing and the native demuxers.") {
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
            RestoreDefaultsSection(detail: "Scaling, filters, HDR, shaders and the neural model.", kept: "Profiles and display calibration are kept.") {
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
    let openAddOns: () -> Void
    @AppStorage(LyricsSettingsSection.key) private var lyricsEnabled = false
    @AppStorage("TrueHDNormalisesDialogue") private var normalisesTrueHDDialogue = false
    @AppStorage(TrueHDLayout.preferenceKey) private var spatialLayout = TrueHDLayout.seven.rawValue
    @AppStorage(BitstreamAudioOutput.preferenceKey) private var bitstreamToReceiver = false
    private let outputDevices = AudioOutputDevices.shared

    var body: some View {
        Form {
            LyricsSettingsSection(enabled: $lyricsEnabled, openAddOns: openAddOns)
            NowPlayingButtonsSection()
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
                lyricsEnabled = false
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

    var body: some View {
        Form {
            SubtitlePreviewSection(primary: primary, secondary: secondary)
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
            SubtitleRecognitionSection()
            SpeechSubtitleSettingsSection()
            RestoreDefaultsSection(detail: "Subtitle appearance, recognition accuracy and generation.") {
                Preferences.reset(SpeechSubtitleSettings.Key.all + [Preferences.Key.subtitleOCRAccuracy])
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
                ScreenshotFormatPicker(title: "SDR video", isHDR: false, selection: $sdrFormat)
                ScreenshotFormatPicker(title: "HDR video", isHDR: true, selection: $hdrFormat)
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
}
