import SwiftUI
import VidCoreEngine

func formatPlaybackDelay(_ seconds: Double) -> String {
    let ms = Int((seconds * 1000).rounded())
    return ms > 0 ? "+\(ms) ms" : "\(ms) ms"
}

struct MenuSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)
    }
}

struct PlayerMenuSelectionRow<Subtitle: View, Accessory: View>: View {
    let title: String
    let isSelected: Bool
    var inForm = false
    @ViewBuilder let subtitle: () -> Subtitle
    @ViewBuilder let accessory: () -> Accessory

    init(
        title: String,
        isSelected: Bool,
        inForm: Bool = false,
        @ViewBuilder subtitle: @escaping () -> Subtitle,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.title = title
        self.isSelected = isSelected
        self.inForm = inForm
        self.subtitle = subtitle
        self.accessory = accessory
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundColor(isSelected ? .accentColor : .secondary)
                .font(.system(size: 16))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                subtitle()
            }

            Spacer(minLength: 0)
            accessory()
        }
        .padding(.horizontal, inForm ? 0 : 16)
        .padding(.vertical, inForm ? 0 : 8)
        .contentShape(Rectangle())
        .background(!inForm && isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
    }
}

extension PlayerMenuSelectionRow where Accessory == EmptyView {
    init(
        title: String,
        isSelected: Bool,
        inForm: Bool = false,
        @ViewBuilder subtitle: @escaping () -> Subtitle
    ) {
        self.init(
            title: title,
            isSelected: isSelected,
            inForm: inForm,
            subtitle: subtitle,
            accessory: { EmptyView() }
        )
    }
}

struct VideoTrackRow: View {
    let track: VideoTrackInfo
    let index: Int
    let isSelected: Bool
    let fallback: DolbyVisionFallbackReason?
    var inForm = false
    let action: () -> Void

    private var fallbackHelp: String {
        guard let fallback else { return "" }
        if track.usesBaseLayer, let name = track.baseLayerName {
            return "\(fallback.explanation) Playing the \(name) base layer while Dolby Vision remains selected."
        }
        if track.doviProfile == 5 {
            return "\(fallback.explanation) Metal is applying Profile 5 reshaping."
        }
        return fallback.explanation
    }

    var body: some View {
        Button(action: action) {
            let displayTitle = track.selectionTitle ?? "Track \(index + 1)"
            PlayerMenuSelectionRow(title: displayTitle, isSelected: isSelected, inForm: inForm) {
                Text(track.formatDetails)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            } accessory: {
                if fallback != nil {
                    Text("Fallback active")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                        .fixedSize()
                        .help(fallbackHelp)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(fallbackHelp)
    }
}

enum TrackDetails {
    /// "English" for "en" or "eng"; nil when unknown.
    static func language(_ code: String?) -> String? {
        guard let code, !code.isEmpty, code.lowercased() != "und" else { return nil }
        return Locale.current.localizedString(forLanguageCode: code) ?? code.uppercased()
    }

    /// "SRT", "PGS" and so on, rather than FFmpeg's codec name.
    static func subtitleFormat(_ codec: String, bitmap: Bool) -> String {
        switch codec.lowercased() {
        case "subrip", "srt": "SRT"
        case "ass", "ssa": "ASS"
        case "webvtt": "WebVTT"
        case "mov_text": "Timed Text"
        case "hdmv_pgs_subtitle", "pgssub": "PGS"
        case "dvd_subtitle", "dvdsub": "VobSub"
        case "dvb_subtitle", "dvbsub": "DVB"
        case "eia_608": "CEA-608"
        case "": bitmap ? "Bitmap" : "Text"
        default: codec.uppercased()
        }
    }
}

struct AudioTrackRow: View {
    let track: AudioTrackInfo
    let index: Int
    let isSelected: Bool
    var inForm = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let displayTitle = track.title?.isEmpty == false ? track.title! : "Track \(index + 1)"
            PlayerMenuSelectionRow(title: displayTitle, isSelected: isSelected, inForm: inForm) {
                HStack(spacing: 6) {
                    let parts = [TrackDetails.language(track.language), NowPlaying.codecName(track.codecName),
                                 track.sampleRate > 0 ? NowPlaying.sampleRate(track.sampleRate) : nil,
                                 track.channels > 0 ? NowPlaying.channels(track.channels) : nil]
                    Text(parts.compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                    if track.isDefault {
                        DefaultBadge()
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }
}

struct SubtitleRow: View {
    let track: SubtitleTrackInfo?
    let index: Int
    let isSelected: Bool
    var inForm = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let language = track.flatMap { TrackDetails.language($0.language) }
            let displayTitle: String = {
                guard let track else { return "Off" }
                return track.title?.isEmpty == false ? track.title! : (language ?? "Track \(index + 1)")
            }()
            PlayerMenuSelectionRow(title: displayTitle, isSelected: isSelected, inForm: inForm) {
                if let track {
                    HStack(spacing: 6) {
                        // The language when the title isn't already it, then the format.
                        let parts = [track.title?.isEmpty == false ? language : nil,
                                     TrackDetails.subtitleFormat(track.codecName, bitmap: track.isBitmap)]
                        Text(parts.compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)

                        if track.isDefault {
                            DefaultBadge()
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }
}

struct DefaultBadge: View {
    var body: some View {
        Text("Default")
            .font(.system(size: 9, weight: .medium))
            .foregroundColor(.orange)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.orange.opacity(0.15))
            .cornerRadius(3)
    }
}
