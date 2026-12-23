import SwiftUI
import VidCoreEngine

struct AirPlaySettingsView: View {
    @AppStorage(Preferences.Key.airPlayWarmFallback) private var warmFallback = true
    @State private var ladder = Preferences.airPlayLadder

    var body: some View {
        Form {
            AirPlayLadderSection(ladder: $ladder)
            Section {
                Toggle("Prepare re-encodes in advance", isOn: $warmFallback)
                    .help("Also encodes the first re-encode while streaming the original, so receivers that can't play it start sooner. Costs a few seconds of encoding otherwise.")
                    .disabled(!ladder.offersOriginal)
            } footer: {
                Text("Takes effect on the next stream.")
                    .foregroundStyle(.secondary)
            }
            RestoreDefaultsSection(detail: "Versions and preparation.") {
                Preferences.reset(Preferences.Key.airPlay)
                ladder = Preferences.airPlayLadder
            }
        }
        .onChange(of: ladder) {
            // One original, first: receivers start with the first version listed.
            let ordered = AirPlayLadderOptions.originalFirst(ladder)
            if ordered != ladder { ladder = ordered; return }
            Preferences.airPlayLadder = ladder
        }
    }
}

/// Edits offered versions, best first (original when unchanged, then re-encodes); only the standard list is
/// checked against Apple's HLS tools.
private struct AirPlayLadderSection: View {
    @Binding var ladder: AirPlayLadder

    private static let columnSpacing: CGFloat = 6
    private static let removeWidth: CGFloat = 16

    var body: some View {
        Section {
            VStack(spacing: 8) {
                HStack(spacing: Self.columnSpacing) {
                    ForEach(["Codec", "Size", "Range", "Bit Rate", "Frame Rate"], id: \.self) { title in
                        Text(title).font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                    Color.clear.frame(width: Self.removeWidth, height: 0)
                }
                ForEach($ladder.rungs) { $rung in
                    let isOriginal = rung.codec == .original
                    HStack(spacing: Self.columnSpacing) {
                        Picker("Codec", selection: $rung.codec) {
                            Text("Original").tag(AirPlayLadderRung.Codec.original)
                                .selectionDisabled(ladder.offersOriginal && !isOriginal)
                            Text(verbatim: "HEVC").tag(AirPlayLadderRung.Codec.hevc)
                            Text(verbatim: "H.264").tag(AirPlayLadderRung.Codec.h264)
                        }
                        .frame(maxWidth: .infinity)
                        .help(isOriginal ? "The video as it is, when the receiver can take it unchanged; always offered first." : "")
                        Group {
                        Picker("Size", selection: shown($rung.maximumHeight, isOriginal, nil)) {
                            ForEach(AirPlayLadderOptions.heights, id: \.self) { height in
                                Text(height.map { "\($0)p" } ?? String(localized: "Source")).tag(height)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        Picker("Range", selection: rangeBinding($rung)) {
                            Text("Source").tag(AirPlayLadderRung.Range.source)
                            Text(verbatim: "SDR").tag(AirPlayLadderRung.Range.sdr)
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(rung.codec == .h264)
                        .help(rung.codec == .h264 ? "H.264 versions are always SDR." : "")
                        Picker("Bit rate", selection: shown($rung.bitrate, isOriginal, .automatic)) {
                            ForEach(AirPlayLadderOptions.bitrates, id: \.self) { bitrate in
                                Text(AirPlayLadderOptions.bitrateLabel(bitrate)).tag(bitrate)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        Picker("Frame rate", selection: shown($rung.maximumFrameRate, isOriginal, nil)) {
                            ForEach(AirPlayLadderOptions.frameRates, id: \.self) { rate in
                                Text(rate.map { "\(Int($0)) fps" } ?? String(localized: "Source")).tag(rate)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        }
                        .disabled(isOriginal)
                        Button {
                            ladder.rungs.removeAll { $0.id == rung.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .frame(width: Self.removeWidth)
                        .buttonStyle(.borderless)
                        .disabled(ladder.rungs.count == 1)
                        .help(ladder.rungs.count == 1 ? "At least one version is needed." : "Remove this version.")
                    }
                    .labelsHidden()
                }
            }
            Button("Add Version") {
                ladder.rungs.append(AirPlayLadderRung(codec: .h264, maximumHeight: 720, range: .sdr))
            }
        } header: {
            Text("Versions")
        } footer: {
            if !ladder.isStandard {
                Text("Custom versions aren't checked against Apple's HLS specification and may not encode fast enough to play smoothly.")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func rangeBinding(_ rung: Binding<AirPlayLadderRung>) -> Binding<AirPlayLadderRung.Range> {
        Binding(
            get: {
                switch rung.wrappedValue.codec {
                case .original: .source
                case .h264: .sdr
                case .hevc: rung.wrappedValue.range
                }
            },
            set: { rung.wrappedValue.range = $0 })
    }

    private func shown<Value>(_ value: Binding<Value>, _ isOriginal: Bool, _ fixed: Value) -> Binding<Value> {
        Binding(get: { isOriginal ? fixed : value.wrappedValue }, set: { value.wrappedValue = $0 })
    }
}
