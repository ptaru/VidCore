import MediaCore
import QuickLookThumbnailing
import SwiftUI
import UIKit
import VidCoreEngine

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

private struct PhoneRestoreDefaultsSection: View {
    var footer: String? = nil
    let action: () -> Void

    var body: some View {
        Section {
            Button("Restore Defaults", action: action)
        } footer: {
            if let footer { Text(footer) }
        }
    }
}

private struct PhoneGeneralSettingsView: View {
    @Bindable var session: PhoneSession
    @AppStorage(ResumePlayback.key) private var resumePlayback = ResumePlayback.standard
    @AppStorage("warnAboutUnsavedEdits") private var warnAboutUnsavedEdits = false
    @AppStorage(Preferences.appVolumeKey) private var appVolume = false
    @AppStorage("rememberVolume") private var rememberVolume = true
    @AppStorage("showTimelinePreviews") private var showTimelinePreviews = true
    @AppStorage(PhoneUpNextNotice.key) private var showUpNext = true
    @State private var clearingRecents = false
    @State private var clearingPlaybackPositions = false

    var body: some View {
        Form {
            Section {
                Picker("Resume playback", selection: $resumePlayback) {
                    ForEach(ResumePlayback.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Show “Up Next” before the end", isOn: $showUpNext)
                Toggle("Timeline previews", isOn: $showTimelinePreviews)
                Toggle("Show playback information", isOn: $session.debug)
            } header: {
                Text("Playback")
            } footer: {
                Text("Timeline previews decode extra frames while hovering; turn off to avoid the extra decoding.")
            }
            TransportSettingsSection()
            Section {
                Toggle("Use app-specific volume", isOn: $appVolume)
                if appVolume {
                    Toggle("Remember volume", isOn: $rememberVolume)
                }
            } header: {
                Text("Volume")
            } footer: {
                Text("By default, volume controls adjust system media volume.")
            }
            Section {
                Toggle("Ask to save edits", isOn: $warnAboutUnsavedEdits)
            } header: {
                Text("Edits")
            } footer: {
                Text("Prompts before discarding unsaved trims or picture changes.")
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
                    Button("Clear", role: .destructive) {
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
                    Button("Clear", role: .destructive) {
                        PhonePlaybackHistory.shared.clearResumePositions()
                    }
                } message: {
                    Text("VidCore forgets where you stopped in each file. Recent files are kept.")
                }
            }
            PhoneRestoreDefaultsSection(footer: "History is kept.") {
                resumePlayback = .standard
                TransportSettings.reset()
                appVolume = false
                rememberVolume = true
                showTimelinePreviews = true
                showUpNext = true
                warnAboutUnsavedEdits = false
                session.debug = false
            }
        }
    }
}

private struct PhoneVideoSettingsView: View {
    let player: MediaPlayer
    @AppStorage(NativeMatroskaDemuxing.preferenceKey) private var nativeMatroskaDemuxing = true
    @AppStorage(NativeISOBMFFDemuxing.preferenceKey) private var nativeISOBMFFDemuxing = true
    @State private var deinterlace = Preferences.deinterlacing

    var body: some View {
        Form {
            CodecSettingsSections(playbackNote: "Playback changes apply on the next file.")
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
                Toggle("Use VidCore's reader", isOn: $nativeISOBMFFDemuxing)
            } header: {
                Text("MP4 and QuickTime")
            } footer: {
                Text("Applies to MP4 and QuickTime files on the next open. Files it can't read fall back to FFmpeg.")
            }
            PhoneRestoreDefaultsSection {
                for key in CodecSettingsSections.keys { UserDefaults.standard.removeObject(forKey: key) }
                nativeMatroskaDemuxing = true
                nativeISOBMFFDemuxing = true
                deinterlace = VideoDeinterlaceSettings()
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
            PhoneRestoreDefaultsSection(footer: "Profiles are kept.") {
                profiles.fallback = VideoProcessingSettings()
            }
        }
    }
}

private struct PhoneAudioSettingsView: View {
    @AppStorage(LyricsSettingsSection.key) private var lyricsEnabled = false
    @AppStorage("TrueHDNormalisesDialogue") private var normalisesTrueHDDialogue = false
    @AppStorage(TrueHDLayout.preferenceKey) private var spatialLayout = TrueHDLayout.seven.rawValue

    var body: some View {
        Form {
            LyricsSettingsSection(enabled: $lyricsEnabled)
            NowPlayingButtonsSection()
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
            PhoneRestoreDefaultsSection {
                spatialLayout = TrueHDLayout.seven.rawValue
                lyricsEnabled = false
                normalisesTrueHDDialogue = false
            }
        }
    }
}

private struct PhoneSubtitleSettingsView: View {
    let player: MediaPlayer
    @State private var primary = Preferences.subtitleAppearance(secondary: false)
    @State private var secondary = Preferences.subtitleAppearance(secondary: true)

    var body: some View {
        Form {
            SubtitlePreviewSection(primary: primary, secondary: secondary, height: 140)
            Section("Primary Subtitles") {
                SubtitleAppearanceControls(appearance: $primary)
            }
            Section("Secondary Subtitles") {
                SubtitleAppearanceControls(appearance: $secondary, defaultPosition: 1)
            }
            SubtitleRecognitionSection()
            if SpeechSubtitleSettings.isSupported {
                SpeechSubtitleSettingsSection()
            }
            PhoneRestoreDefaultsSection {
                for key in SpeechSubtitleSettings.Key.all { UserDefaults.standard.removeObject(forKey: key) }
                UserDefaults.standard.removeObject(forKey: SubtitleOCRAccuracy.preferenceKey)
                primary = SubtitleAppearance()
                var second = SubtitleAppearance()
                second.position = 1
                secondary = second
            }
        }
        .onChange(of: primary) { _, value in
            Preferences.setSubtitleAppearance(value, secondary: false)
        }
        .onChange(of: secondary) { _, value in
            Preferences.setSubtitleAppearance(value, secondary: true)
        }
    }
}

private struct PhoneScreenshotSettingsView: View {
    @AppStorage("includeSubtitlesInScreenshots") private var includeSubtitles = true
    @State private var sdrFormat = ScreenshotFormat.preferred(forHDR: false)
    @State private var hdrFormat = ScreenshotFormat.preferred(forHDR: true)

    var body: some View {
        Form {
            Section("Format") {
                ScreenshotFormatPicker(title: "SDR video", isHDR: false, selection: $sdrFormat)
                ScreenshotFormatPicker(title: "HDR video", isHDR: true, selection: $hdrFormat)
                Toggle("Include subtitles", isOn: $includeSubtitles)
            }
            PhoneRestoreDefaultsSection {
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
            PhoneRestoreDefaultsSection {
                warmFallback = true
                ladder = .standard
            }
        }
        .onChange(of: ladder) { _, updated in
            let ordered = AirPlayLadderOptions.originalFirst(updated)
            if ordered != updated { ladder = ordered; return }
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
                    ForEach(AirPlayLadderOptions.heights, id: \.self) { height in
                        Text(height.map { "\($0)p" } ?? "Source").tag(height)
                    }
                }
                Picker("Range", selection: $rung.range) {
                    Text("Source").tag(AirPlayLadderRung.Range.source)
                    Text(verbatim: "SDR").tag(AirPlayLadderRung.Range.sdr)
                }
                .disabled(rung.codec == .h264)
                Picker("Bit Rate", selection: $rung.bitrate) {
                    ForEach(AirPlayLadderOptions.bitrates, id: \.self) { bitrate in
                        Text(AirPlayLadderOptions.bitrateLabel(bitrate)).tag(bitrate)
                    }
                }
                Picker("Frame Rate", selection: $rung.maximumFrameRate) {
                    ForEach(AirPlayLadderOptions.frameRates, id: \.self) { rate in
                        Text(rate.map { "\(Int($0)) fps" } ?? "Source").tag(rate)
                    }
                }
            }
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
        ScrollView {
            content
        }
        .onAppear { startProbe(showSpinner: status == .checking) }
        .onDisappear { probeTask?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            startProbe(showSpinner: false)
        }
    }

    private var content: some View {
        VStack(spacing: 16) {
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
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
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
            "Tests VidCore’s thumbnail extension in Files."
        case .working:
            "Thumbnails for MKV, WebM and other formats work in Files."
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

    // Looking up the layered AppIcon by name can raise a UIKit exception; read its PNG directly.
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
                        Button("View Licence") {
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
