import CoreMedia
import MediaCore
import QuickLookThumbnailing
import SwiftUI
import UIKit
import VideoToolbox
import VidCoreEngine

/// iOS Settings as a NavigationStack mirroring the macOS Settings tabs.
struct PhoneSettingsView: View {
    @Bindable var session: PhoneSession
    private var player: MediaPlayer { session.player }

    enum Pane: String, CaseIterable, Identifiable {
        case general, video, processing, addOns, audio, subtitles, screenshots, airPlay, system, about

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
            case .about: "About"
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
            case .about: "info.circle"
            }
        }
    }

    var body: some View {
        Section {
            ForEach(Pane.allCases) { pane in
                NavigationLink {
                    destination(for: pane)
                        .navigationTitle(pane.title)
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Label(pane.title, systemImage: pane.systemImage)
                }
            }
        }
        if let info = player.videoInfo {
            Section("Current File") {
                LabeledContent("Demuxer", value: info.demuxer?.name ?? info.containerName)
                if let reason = info.demuxer?.fallbackReason { Text(reason) }
                LabeledContent("Video", value: "\(info.codecName) · \(info.width) × \(info.height)")
                LabeledContent("Frames per second", value: info.frameRate.formatted())
                LabeledContent("Colour", value: info.colorPrimariesName + " · " + info.transferFunctionName)
                LabeledContent("Audio", value: info.audioCodecName ?? "None")
                LabeledContent("Decoder", value: player.debugStats.decoderName)
                LabeledContent("Presentation", value: player.debugStats.renderPath)
            }
        }
    }

    @ViewBuilder
    private func destination(for pane: Pane) -> some View {
        switch pane {
        case .general: PhoneGeneralSettingsView(session: session)
        case .video: PhoneVideoSettingsView(player: player)
        case .processing: PhoneProcessingSettingsView(session: session)
        case .addOns: PhoneAddOnsSettingsView()
        case .audio: PhoneAudioSettingsView()
        case .subtitles: PhoneSubtitleSettingsView(player: player)
        case .screenshots: PhoneScreenshotSettingsView()
        case .airPlay: PhoneAirPlaySettingsView()
        case .system: PhoneSystemSettingsView()
        case .about: PhoneAboutView()
        }
    }
}

private struct PhoneGeneralSettingsView: View {
    @Bindable var session: PhoneSession
    @AppStorage("resumePlayback") private var resumePlayback = true
    @AppStorage("warnAboutUnsavedEdits") private var warnAboutUnsavedEdits = false
    @AppStorage("rememberVolume") private var rememberVolume = true
    @AppStorage("showTimelinePreviews") private var showTimelinePreviews = true
    @State private var clearingRecents = false
    @State private var clearingPlaybackPositions = false

    var body: some View {
        Form {
            Section {
                Toggle("Resume playback", isOn: $resumePlayback)
                Toggle("Remember volume", isOn: $rememberVolume)
                Toggle("Timeline previews", isOn: $showTimelinePreviews)
                Toggle("Show playback information", isOn: $session.debug)
            } header: {
                Text("Playback")
            } footer: {
                Text("Remember volume reuses the level you last set. Resume playback continues from where you stopped. Timeline previews show a frame when hovering over the timeline; turn off to avoid decoding extra frames.")
            }
            Section {
                Toggle("Ask to save edits", isOn: $warnAboutUnsavedEdits)
            } header: {
                Text("Edits")
            } footer: {
                Text("When on, VidCore asks before discarding trims or picture changes that haven’t been saved. When off, edits stay active while the file is open and close without prompting.")
            }
            Section("History") {
                Button("Clear recent files", role: .destructive) {
                    clearingRecents = true
                }
                .disabled(session.recents.isEmpty)
                .confirmationDialog(
                    "Clear recent files?",
                    isPresented: $clearingRecents,
                    titleVisibility: .visible
                ) {
                    Button("Clear Recent Files", role: .destructive) {
                        session.clearRecentFiles()
                    }
                } message: {
                    Text("Files are removed from the recent list. Saved playback positions are kept.")
                }
                Button("Clear saved playback positions", role: .destructive) {
                    clearingPlaybackPositions = true
                }
                .confirmationDialog(
                    "Clear saved playback positions?",
                    isPresented: $clearingPlaybackPositions,
                    titleVisibility: .visible
                ) {
                    Button("Clear Saved Playback Positions", role: .destructive) {
                        PhonePlaybackHistory.shared.clearResumePositions()
                    }
                } message: {
                    Text("VidCore forgets where you stopped in each file. Recent files are kept.")
                }
            }
            Section {
                Button("Restore Defaults") {
                    resumePlayback = true
                    rememberVolume = true
                    showTimelinePreviews = true
                    warnAboutUnsavedEdits = false
                    session.debug = false
                }
            } footer: {
                Text("History is kept.")
            }
        }
    }
}

private struct PhoneVideoSettingsView: View {
    let player: MediaPlayer
    @AppStorage("hardwareDecodeH264") private var decodePlaybackH264 = true
    @AppStorage("hardwareDecodeHEVC") private var decodePlaybackHEVC = true
    @AppStorage("hardwareDecodeVP9") private var decodePlaybackVP9 = true
    @AppStorage("hardwareDecodeAV1") private var decodePlaybackAV1 = true
    @AppStorage("hardwareDecodeProRes") private var decodePlaybackProRes = true
    @AppStorage("hardwareDecodeMPEG2") private var decodePlaybackMPEG2 = false
    @AppStorage("hardwareDecodeExportH264") private var decodeExportH264 = true
    @AppStorage("hardwareDecodeExportHEVC") private var decodeExportHEVC = true
    @AppStorage("hardwareDecodeExportVP9") private var decodeExportVP9 = false
    @AppStorage("hardwareDecodeExportAV1") private var decodeExportAV1 = true
    @AppStorage("hardwareDecodeExportProRes") private var decodeExportProRes = true
    @AppStorage("hardwareDecodeExportMPEG2") private var decodeExportMPEG2 = false
    @AppStorage("hardwareEncodeH264") private var hardwareEncodeH264 = true
    @AppStorage("hardwareEncodeHEVC") private var hardwareEncodeHEVC = true
    @AppStorage("hardwareEncodeProRes") private var hardwareEncodeProRes = true
    @AppStorage(NativeMatroskaDemuxing.preferenceKey) private var nativeMatroskaDemuxing = true
    @State private var deinterlace = Preferences.deinterlacing

    private static let supportsHardwareAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    @ViewBuilder
    private func decodeRow(_ name: String, playback: Binding<Bool>, export: Binding<Bool>) -> some View {
        HStack {
            Text(name)
            Spacer()
            Toggle("\(name) playback system decoding", isOn: playback)
                .labelsHidden()
                .frame(width: 64)
            Toggle("\(name) export system decoding", isOn: export)
                .labelsHidden()
                .frame(width: 64)
        }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Codec").foregroundStyle(.secondary)
                    Spacer()
                    Text("Playback").foregroundStyle(.secondary).frame(width: 64)
                    Text("Export").foregroundStyle(.secondary).frame(width: 64)
                }
                .font(.caption)
                decodeRow("H.264", playback: $decodePlaybackH264, export: $decodeExportH264)
                decodeRow("HEVC", playback: $decodePlaybackHEVC, export: $decodeExportHEVC)
                decodeRow("VP9", playback: $decodePlaybackVP9, export: $decodeExportVP9)
                if Self.supportsHardwareAV1 {
                    decodeRow("AV1", playback: $decodePlaybackAV1, export: $decodeExportAV1)
                }
                decodeRow("ProRes", playback: $decodePlaybackProRes, export: $decodeExportProRes)
                decodeRow("MPEG-2", playback: $decodePlaybackMPEG2, export: $decodeExportMPEG2)
            } header: {
                Text("System Decoding")
            } footer: {
                Text("System decoders generally use hardware acceleration, improving performance and reducing power consumption. VP9 software decoding may be faster but uses more power. The system MPEG-2 decoder is software-based and performs worse than FFmpeg, so it is disabled by default. Playback changes apply on the next file.")
            }
            Section {
                Toggle("H.264", isOn: $hardwareEncodeH264)
                Toggle("HEVC", isOn: $hardwareEncodeHEVC)
                Toggle("ProRes", isOn: $hardwareEncodeProRes)
            } header: {
                Text("Hardware Encoding")
            } footer: {
                Text("Hardware encoding is generally faster and uses less power, but may produce larger files at the same quality. Disabling hardware encoding uses the system's software encoders instead.")
            }
            Section("Deinterlacing") {
                VideoDeinterlaceControls(settings: $deinterlace)
            }
            Section {
                Toggle("Use VidCore's reader", isOn: $nativeMatroskaDemuxing)
            } header: {
                Text("Matroska")
            } footer: {
                Text("Applies to MKV and WebM files on the next open. Turn off to open every Matroska file with FFmpeg.")
            }
            Section {
                Button("Restore Defaults") {
                    decodePlaybackH264 = true
                    decodePlaybackHEVC = true
                    decodePlaybackVP9 = true
                    decodePlaybackAV1 = true
                    decodePlaybackProRes = true
                    decodePlaybackMPEG2 = false
                    decodeExportH264 = true
                    decodeExportHEVC = true
                    decodeExportVP9 = false
                    decodeExportAV1 = true
                    decodeExportProRes = true
                    decodeExportMPEG2 = false
                    hardwareEncodeH264 = true
                    hardwareEncodeHEVC = true
                    hardwareEncodeProRes = true
                    nativeMatroskaDemuxing = true
                    deinterlace = VideoDeinterlaceSettings()
                }
            }
        }
        .onChange(of: deinterlace) { _, value in
            Preferences.setDeinterlacing(value)
        }
    }
}

private struct PhoneProcessingSettingsView: View {
    let session: PhoneSession

    var body: some View {
        @Bindable var profiles = session.profiles
        Form {
            Section("Profiles") {
                NavigationLink("Processing profiles") {
                    ProfileEditor(profiles: profiles, player: session.player)
                }
            }
            VideoProcessingControls(
                settings: $profiles.fallback,
                shaderFooter: "Run in name order. Applies where no profile matches.",
                usesInlineNavigation: true
            )
            Section {
                Button("Restore Defaults") {
                    profiles.fallback = VideoProcessingSettings()
                }
            } footer: {
                Text("Profiles are kept.")
            }
        }
    }
}

private struct PhoneAudioSettingsView: View {
    @AppStorage("TrueHDNormalisesDialogue") private var normalisesTrueHDDialogue = false
    @AppStorage(TrueHDLayout.preferenceKey) private var spatialLayout = TrueHDLayout.seven.rawValue

    var body: some View {
        Form {
            Section {
                Toggle("Normalise TrueHD dialogue level", isOn: $normalisesTrueHDDialogue)
                Picker("Speaker layout", selection: $spatialLayout) {
                    Text("Automatic").tag(TrueHDLayout.automatic)
                    ForEach(TrueHDLayout.allCases, id: \.rawValue) { layout in
                        Text(layout.name).tag(layout.rawValue)
                    }
                }
            } header: {
                Text("TrueHD Atmos and DTS:X")
            } footer: {
                Text("Changes apply when local decoding starts.")
            }
            Section {
                Button("Restore Defaults") {
                    spatialLayout = TrueHDLayout.seven.rawValue
                    normalisesTrueHDDialogue = false
                }
            }
        }
    }
}

private struct PhoneSubtitleSettingsView: View {
    let player: MediaPlayer
    @State private var primary = Preferences.subtitleAppearance(secondary: false)
    @State private var secondary = Preferences.subtitleAppearance(secondary: true)
    @State private var previewSecondary = false
    @State private var ocrCache = SubtitleOCRCache.summary()
    @AppStorage(SubtitleOCRAccuracy.preferenceKey) private var ocrAccuracy = SubtitleOCRAccuracy.fast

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
                .frame(height: 140)
                .clipShape(.rect(cornerRadius: 8))
                .clipped()
                Toggle("Show secondary subtitle", isOn: $previewSecondary)
            } header: {
                Text("Preview")
            } footer: {
                Text("Plain-text subtitles (SRT, WebVTT) use all controls; ASS/SSA only scale, position and font.")
            }
            Section("Primary Subtitles") {
                SubtitleAppearanceControls(appearance: $primary)
            }
            Section("Secondary Subtitles") {
                SubtitleAppearanceControls(appearance: $secondary, defaultPosition: 1)
            }
            Section {
                Picker("Recognition accuracy", selection: $ocrAccuracy) {
                    Text("Fast").tag(SubtitleOCRAccuracy.fast)
                    Text("Accurate").tag(SubtitleOCRAccuracy.accurate)
                }
                LabeledContent("Recognised subtitle cache") {
                    HStack(spacing: 12) {
                        Text(ocrCacheDescription)
                            .foregroundStyle(.secondary)
                        Button("Clear") {
                            SubtitleOCRCache.clear()
                            ocrCache = SubtitleOCRCache.summary()
                        }
                        .disabled(ocrCache.entryCount == 0)
                    }
                }
            } header: {
                Text("Search")
            } footer: {
                Text("Bitmap subtitles (PGS, VobSub) are recognised on this device. Fast is quicker; Accurate is slower but recognises more text and languages. Results are cached on disk for each option so future searches open straight away.")
            }
            if SpeechSubtitleSettings.isSupported {
                SpeechSubtitleSettingsSection()
            }
            Section {
                Button("Restore Defaults") {
                    for key in SpeechSubtitleSettings.Key.all { UserDefaults.standard.removeObject(forKey: key) }
                    UserDefaults.standard.removeObject(forKey: SubtitleOCRAccuracy.preferenceKey)
                    ocrAccuracy = .fast
                    primary = SubtitleAppearance()
                    var second = SubtitleAppearance()
                    second.position = 1
                    secondary = second
                }
            }
        }
        .onAppear { ocrCache = SubtitleOCRCache.summary() }
        .onChange(of: primary) { _, value in
            Preferences.setSubtitleAppearance(value, secondary: false)
        }
        .onChange(of: secondary) { _, value in
            Preferences.setSubtitleAppearance(value, secondary: true)
        }
    }

    private var ocrCacheDescription: String {
        guard ocrCache.entryCount > 0 else { return "Empty" }
        let tracks = ocrCache.entryCount == 1 ? "1 track" : "\(ocrCache.entryCount) tracks"
        let size = ocrCache.totalBytes.formatted(.byteCount(style: .file))
        return "\(tracks) · \(size)"
    }
}

private struct PhoneScreenshotSettingsView: View {
    @AppStorage("includeSubtitlesInScreenshots") private var includeSubtitles = true
    @State private var sdrFormat = ScreenshotFormat.preferred(forHDR: false)
    @State private var hdrFormat = ScreenshotFormat.preferred(forHDR: true)

    var body: some View {
        Form {
            Section("Format") {
                formatPicker("SDR video", isHDR: false, selection: $sdrFormat)
                formatPicker("HDR video", isHDR: true, selection: $hdrFormat)
                Toggle("Include subtitles", isOn: $includeSubtitles)
            }
            Section {
                Button("Restore Defaults") {
                    ScreenshotFormat.resetPreferred()
                    sdrFormat = ScreenshotFormat.preferred(forHDR: false)
                    hdrFormat = ScreenshotFormat.preferred(forHDR: true)
                    includeSubtitles = true
                }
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

private struct PhoneAirPlaySettingsView: View {
    @AppStorage("airPlayWarmFallback") private var warmFallback = true
    @State private var ladder = Preferences.airPlayLadder

    var body: some View {
        Form {
            Section {
                ForEach($ladder.rungs) { $rung in
                    NavigationLink {
                        AirPlayRungEditor(rung: $rung, canChooseOriginal: !ladder.offersOriginal || rung.codec == .original)
                            .navigationTitle(rungSummary(rung))
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Text(rungSummary(rung))
                    }
                }
                .onDelete { offsets in
                    guard ladder.rungs.count - offsets.count >= 1 else { return }
                    ladder.rungs.remove(atOffsets: offsets)
                }
                Button("Add Version") {
                    ladder.rungs.append(AirPlayLadderRung(codec: .h264, maximumHeight: 720, range: .sdr))
                }
            } header: {
                Text("Versions")
            } footer: {
                Text(ladder.isStandard
                     ? "Standard AirPlay ladder. The receiver picks the best version it can play."
                     : "Custom ladder. Only the standard list is validated against Apple's HLS tools.")
            }
            Section {
                Toggle("Prepare re-encodes in advance", isOn: $warmFallback)
                    .disabled(!ladder.offersOriginal)
            } footer: {
                Text("Starts encoding the first fallback version alongside the original so receivers that can't play the original start promptly. Takes effect on the next stream.")
            }
            Section {
                Button("Restore Defaults") {
                    warmFallback = true
                    ladder = .standard
                }
            }
        }
        .onChange(of: ladder) { _, updated in
            if let index = updated.rungs.firstIndex(where: { $0.codec == .original }) {
                var rungs = updated.rungs
                let original = rungs.remove(at: index)
                rungs.removeAll { $0.codec == .original }
                rungs.insert(original, at: 0)
                if rungs != updated.rungs { ladder.rungs = rungs; return }
            }
            Preferences.airPlayLadder = updated
        }
    }

    private func rungSummary(_ rung: AirPlayLadderRung) -> String {
        switch rung.codec {
        case .original: return "Original"
        case .hevc, .h264:
            let codec = rung.codec == .hevc ? "HEVC" : "H.264"
            let size = rung.maximumHeight.map { "\($0)p" } ?? "Source"
            let range = rung.range == .sdr ? "SDR" : "Source"
            return "\(codec) · \(size) · \(range)"
        }
    }
}

private struct AirPlayRungEditor: View {
    @Binding var rung: AirPlayLadderRung
    let canChooseOriginal: Bool

    private static let heights: [Int?] = [nil, 2160, 1440, 1080, 720, 540, 480]
    private static let frameRates: [Double?] = [nil, 60, 50, 30, 25, 24]
    private static let bitrates: [AirPlayLadderRung.Bitrate] = [.automatic, .reduced]
        + [2, 4, 6, 8, 12, 16, 20, 25, 40].map { .fixed($0 * 1_000_000) }

    var body: some View {
        Form {
            Picker("Codec", selection: $rung.codec) {
                if canChooseOriginal {
                    Text("Original").tag(AirPlayLadderRung.Codec.original)
                }
                Text(verbatim: "HEVC").tag(AirPlayLadderRung.Codec.hevc)
                Text(verbatim: "H.264").tag(AirPlayLadderRung.Codec.h264)
            }
            .onChange(of: rung.codec) { _, codec in
                if codec == .h264 { rung.range = .sdr }
            }
            if rung.codec != .original {
                Picker("Size", selection: $rung.maximumHeight) {
                    ForEach(Self.heights, id: \.self) { height in
                        Text(height.map { "\($0)p" } ?? "Source").tag(height)
                    }
                }
                Picker("Range", selection: $rung.range) {
                    Text("Source").tag(AirPlayLadderRung.Range.source)
                    Text(verbatim: "SDR").tag(AirPlayLadderRung.Range.sdr)
                }
                .disabled(rung.codec == .h264)
                Picker("Bit Rate", selection: $rung.bitrate) {
                    ForEach(Self.bitrates, id: \.self) { bitrate in
                        Text(Self.label(bitrate)).tag(bitrate)
                    }
                }
                Picker("Frame Rate", selection: $rung.maximumFrameRate) {
                    ForEach(Self.frameRates, id: \.self) { rate in
                        Text(rate.map { "\(Int($0)) fps" } ?? "Source").tag(rate)
                    }
                }
            }
        }
    }

    private static func label(_ bitrate: AirPlayLadderRung.Bitrate) -> String {
        switch bitrate {
        case .automatic: "Automatic"
        case .reduced: "Reduced"
        case .fixed(let bps): "\(bps / 1_000_000) Mbps"
        }
    }
}

private struct PhoneSystemSettingsView: View {
    private enum Status: Equatable, Sendable {
        case checking
        case working
        case conflict
        case notBundled
    }

    @State private var status: Status = .checking
    @AppStorage(PreviewPreferences.videoPreviewsKey, store: PreviewPreferences.defaults)
    private var quickLookVideoPreviews = true
    @State private var probeTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            statusIcon
                .frame(height: 60)
            Text(statusTitle)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(statusMessage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if status == .conflict {
                VStack(alignment: .leading, spacing: 10) {
                    stepRow(1, "Press and hold an MKV or WebM file in Files and check Open With to see which other video apps are listed.")
                    stepRow(2, "Remove the conflicting app.")
                    stepRow(3, "Restart your device, then tap Check Again.")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(16)
                .frame(maxWidth: 360, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
                .padding(.top, 4)
            }
            Button("Check Again") {
                startProbe(showSpinner: true)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .padding(.top, 8)
            .disabled(status == .checking)
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Play videos in previews", isOn: $quickLookVideoPreviews)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
                Text("When off, previews in Files and other apps show the file’s details instead of playing it. Formats that can’t be remuxed show the details card even when this is on.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            .frame(maxWidth: 360)
            .padding(.top, 24)
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .onAppear { startProbe(showSpinner: status == .checking) }
        .onDisappear { probeTask?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            startProbe(showSpinner: false)
        }
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number).")
                .fontWeight(.semibold)
                .foregroundStyle(.primary)
                .monospacedDigit()
            Text(text)
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch status {
        case .checking:
            ProgressView()
                .controlSize(.large)
        case .working:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.green)
        case .conflict:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.orange)
        case .notBundled:
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
        }
    }

    private var statusTitle: String {
        switch status {
        case .checking: "Checking Thumbnails…"
        case .working: "Thumbnails Working"
        case .conflict, .notBundled: "Thumbnails Unavailable"
        }
    }

    private var statusMessage: String {
        switch status {
        case .checking:
            "Checking whether VidCore is generating thumbnails in Files."
        case .working:
            "Thumbnails for MKV, WebM and other formats are working in Files. Supported videos can also play in previews; formats that can’t be remuxed show the details card instead."
        case .conflict:
            "Another video app on your device is preventing VidCore from generating thumbnails in Files."
        case .notBundled:
            "File thumbnails aren’t included in this build."
        }
    }

    private func startProbe(showSpinner: Bool) {
        probeTask?.cancel()
        if showSpinner { status = .checking }
        probeTask = Task {
            let result = await Self.probeThumbnailExtension()
            guard !Task.isCancelled else { return }
            status = result
        }
    }

    @concurrent
    private static func probeThumbnailExtension() async -> Status {
        let extensionURL = Bundle.main.bundleURL.appendingPathComponent("PlugIns/VidCoreThumbnail.appex")
        guard FileManager.default.fileExists(atPath: extensionURL.path) else {
            return .notBundled
        }
        guard let sample = Bundle.main.url(forResource: "hevc-srt", withExtension: "mkv")
            ?? Bundle.main.url(forResource: "hevc-main10-hdr10", withExtension: "mkv")
        else {
            return .conflict
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidcore-ql-thumb-probe-\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        do {
            try FileManager.default.copyItem(at: sample, to: tempURL)
            let request = QLThumbnailGenerator.Request(
                fileAt: tempURL,
                size: CGSize(width: 64, height: 64),
                scale: 1,
                representationTypes: .thumbnail
            )
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            return representation.type == .thumbnail ? .working : .conflict
        } catch {
            return .conflict
        }
    }
}

private struct PhoneAboutView: View {
    private struct PresentedLicence: Identifiable {
        let title: String
        let url: URL

        var id: URL { url }
    }

    @State private var presentedLicence: PresentedLicence?

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? "Version \(short)" : "Version \(short) (\(build))"
    }

    // Looking up the layered AppIcon by name can raise a UIKit exception.
    // Read the generated PNG directly, bypassing the asset catalogue.
    private static let appIcon: UIImage? = {
        guard let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String] else { return nil }

        for name in files.reversed() {
            for suffix in ["@3x", "@2x", ""] {
                if let path = Bundle.main.path(forResource: name + suffix, ofType: "png"),
                   let image = UIImage(contentsOfFile: path) {
                    return image
                }
            }
        }
        return nil
    }()

    var body: some View {
        Form {
            Section {
                VStack(spacing: 6) {
                    if let appIcon = Self.appIcon {
                        Image(uiImage: appIcon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 72, height: 72)
                            .clipShape(.rect(cornerRadius: 16, style: .continuous))
                            .accessibilityHidden(true)
                    }
                    Text("VidCore").font(.title3.bold())
                    Text(version).font(.callout).foregroundStyle(.secondary)
                    Text("VidCore is free software distributed under the GNU Lesser General Public License v2.1 or later.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let licence = Bundle.main.url(forResource: "VidCore", withExtension: "txt") {
                        Button("GNU Lesser General Public License") {
                            presentedLicence = PresentedLicence(title: "GNU Lesser General Public License", url: licence)
                        }
                        .font(.footnote)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            Section {
                ForEach(Acknowledgement.all) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.name).bold()
                            Text(item.version)
                                .lineLimit(1)
                            Spacer()
                            Text(item.license)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                        Text(item.role)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(item.notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 12) {
                            Link("Website", destination: item.homepage)
                            if let file = item.licenseFileURL {
                                Button("Licence") {
                                    presentedLicence = PresentedLicence(title: item.name, url: file)
                                }
                            } else {
                                Link("Licence", destination: item.licenseURL)
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Acknowledgements")
            } footer: {
                Text("Add-ons downloaded in Settings → Add-ons are installed with their own licence files.")
                    .font(.caption)
            }
        }
        .sheet(item: $presentedLicence) { licence in
            PhoneLicenceTextView(title: licence.title, url: licence.url)
        }
    }
}

private struct PhoneLicenceTextView: View {
    let title: String
    let text: String

    @Environment(\.dismiss) private var dismiss

    init(title: String, url: URL) {
        self.title = title
        if let data = try? Data(contentsOf: url), let loaded = String(data: data, encoding: .utf8) {
            text = loaded
        } else {
            text = "Licence text unavailable."
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.footnote)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
