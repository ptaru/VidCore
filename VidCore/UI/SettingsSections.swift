import SwiftUI
import VideoToolbox
import VidCoreEngine

enum AirPlayLadderOptions {
    static let heights: [Int?] = [nil, 2160, 1440, 1080, 720, 540, 480]
    static let frameRates: [Double?] = [nil, 60, 50, 30, 25, 24]
    static let bitrates: [AirPlayLadderRung.Bitrate] = [.automatic, .reduced]
        + [2, 4, 6, 8, 12, 16, 20, 25, 40].map { .fixed($0 * 1_000_000) }

    static func bitrateLabel(_ bitrate: AirPlayLadderRung.Bitrate) -> String {
        switch bitrate {
        case .automatic: "Automatic"
        case .reduced: "Reduced"
        case .fixed(let bps): "\(bps / 1_000_000) Mbps"
        }
    }

    static func originalFirst(_ ladder: AirPlayLadder) -> AirPlayLadder {
        guard let index = ladder.rungs.firstIndex(where: { $0.codec == .original }) else { return ladder }
        var rungs = ladder.rungs
        let original = rungs.remove(at: index)
        rungs.removeAll { $0.codec == .original }
        rungs.insert(original, at: 0)
        var ordered = ladder
        ordered.rungs = rungs
        return ordered
    }
}

// Settings sections shared by the Mac Settings window and iOS Settings.

struct CodecSettingsSections: View {
    /// Ends the decoding footer: when playback changes take effect.
    let playbackNote: String

    // Persisted keys; the Mac's `Preferences.Key` names the same strings.
    static let keys = [
        "hardwareDecodeH264", "hardwareDecodeHEVC", "hardwareDecodeVP9", "hardwareDecodeAV1",
        "hardwareDecodeProRes", "hardwareDecodeMPEG2",
        "hardwareDecodeExportH264", "hardwareDecodeExportHEVC", "hardwareDecodeExportVP9",
        "hardwareDecodeExportAV1", "hardwareDecodeExportProRes", "hardwareDecodeExportMPEG2",
        "hardwareEncodeH264", "hardwareEncodeHEVC", "hardwareEncodeProRes",
    ]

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

    private static let supportsHardwareAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    var body: some View {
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
            Text("System decoders generally use hardware acceleration. VP9 software decoding may be faster but uses more power. The system MPEG-2 decoder is software-based and performs worse than FFmpeg, so it is disabled by default. \(playbackNote)")
                .foregroundStyle(.secondary)
        }
        Section {
            Toggle("H.264", isOn: $hardwareEncodeH264)
            Toggle("HEVC", isOn: $hardwareEncodeHEVC)
            Toggle("ProRes", isOn: $hardwareEncodeProRes)
        } header: {
            Text("Hardware Encoding")
        } footer: {
            Text("Hardware encoding is generally faster and uses less power, but may produce larger files at the same quality.")
                .foregroundStyle(.secondary)
        }
    }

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
}

struct SubtitlePreviewSection: View {
    let primary: SubtitleAppearance
    let secondary: SubtitleAppearance
    var height: CGFloat = 150
    @State private var showsSecondary = false

    var body: some View {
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
                if showsSecondary {
                    SubtitleView(
                        subtitle: SubtitleFrame(
                            content: .text("Secondary subtitle preview"),
                            startTime: 0, endTime: 1
                        ),
                        appearance: secondary
                    )
                }
            }
            .frame(height: height)
            .clipShape(.rect(cornerRadius: 8))
            .clipped()
            Toggle("Show secondary subtitle", isOn: $showsSecondary)
        } header: {
            Text("Preview")
        } footer: {
            Text("Plain-text subtitles (SRT, WebVTT) use all controls; ASS/SSA only scale, position and font.")
                .foregroundStyle(.secondary)
        }
    }
}

struct SubtitleRecognitionSection: View {
    @AppStorage(SubtitleOCRAccuracy.preferenceKey) private var accuracy = SubtitleOCRAccuracy.fast
    @State private var cache = SubtitleOCRCache.summary()

    var body: some View {
        Section {
            Picker("Recognition accuracy", selection: $accuracy) {
                Text("Fast").tag(SubtitleOCRAccuracy.fast)
                Text("Accurate").tag(SubtitleOCRAccuracy.accurate)
            }
            CacheSummaryRow(
                title: "Recognised subtitle cache",
                cache: cache
            ) {
                SubtitleOCRCache.clear()
                cache = SubtitleOCRCache.summary()
            }
        } header: {
            Text("Search")
        } footer: {
            Text("Bitmap subtitles (PGS, VobSub) are recognised on this device. Accurate recognises more text and languages, but takes longer. Results are cached on disk for each option so future searches open straight away.")
                .foregroundStyle(.secondary)
        }
        .onAppear { cache = SubtitleOCRCache.summary() }
    }
}

struct CacheSummaryRow: View {
    let title: String
    let cache: SubtitleOCRCache.Summary
    let clear: () -> Void

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 12) {
                Text(description)
                    .foregroundStyle(.secondary)
                Button("Clear", action: clear)
                    .disabled(cache.entryCount == 0)
            }
        }
    }

    private var description: String {
        guard cache.entryCount > 0 else { return "Empty" }
        let tracks = cache.entryCount == 1 ? "1 track" : "\(cache.entryCount) tracks"
        let size = cache.totalBytes.formatted(.byteCount(style: .file))
        return "\(tracks) · \(size)"
    }
}

struct ScreenshotFormatPicker: View {
    let title: String
    let isHDR: Bool
    @Binding var selection: ScreenshotFormat

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(ScreenshotFormat.formats(forHDR: isHDR), id: \.self) { format in
                Text(format.displayLabel(forHDR: isHDR)).tag(format)
            }
        }
    }
}
