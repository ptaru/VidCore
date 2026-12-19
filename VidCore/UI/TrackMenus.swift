import SwiftUI
import VidCoreEngine

func formatPlaybackDelay(_ seconds: Double) -> String {
    let ms = Int((seconds * 1000).rounded())
    return ms > 0 ? "+\(ms) ms" : "\(ms) ms"
}

struct TrackDelayControl: View {
    let title: String
    @Binding var delay: Double
    let step: Double
    let adjust: (Double) -> Void

    var body: some View {
        let formattedDelay = formatPlaybackDelay(delay)
        HStack {
            Stepper {
                HStack {
                    Text(title)
                    Spacer()
                    Text(formattedDelay)
                        .monospacedDigit()
                }
            } onIncrement: {
                adjust(step)
            } onDecrement: {
                adjust(-step)
            }
            .accessibilityLabel(title)
            .accessibilityValue(formattedDelay)
            Button("Reset") { delay = 0 }
                .disabled(delay == 0)
                .accessibilityLabel("Reset \(title)")
        }
    }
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
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .font(.system(size: 16))

                VStack(alignment: .leading, spacing: 2) {
                    let displayTitle =
                        track.selectionTitle ?? "Track \(index + 1)"
                    Text(displayTitle)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .help(displayTitle)

                    Text(track.formatDetails)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Spacer(minLength: 0)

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
            .padding(.horizontal, inForm ? 0 : 16)
            .padding(.vertical, inForm ? 0 : 8)
            .contentShape(Rectangle())
            .background(!inForm && isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        }
        .buttonStyle(.plain)
        .accessibilityHint(fallbackHelp)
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
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .font(.system(size: 16))

                VStack(alignment: .leading, spacing: 2) {
                    let displayTitle =
                        track.title?.isEmpty == false ? track.title! : "Track \(index + 1)"
                    Text(displayTitle)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .help(displayTitle)

                    HStack(spacing: 6) {
                        let codecUpper = track.codecName.uppercased()
                        let langPart =
                            track.language?.isEmpty == false
                            ? "\(track.language!.uppercased()) • " : ""
                        Text(
                            "\(langPart)\(codecUpper) • \(track.sampleRate / 1000) kHz • \(track.channels)ch"
                        )
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                        if track.isDefault {
                            DefaultBadge()
                        }
                    }
                }

                Spacer()
            }
            .padding(.horizontal, inForm ? 0 : 16)
            .padding(.vertical, inForm ? 0 : 8)
            .contentShape(Rectangle())
            .background(!inForm && isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        }
        .buttonStyle(.plain)
    }
}

struct AddTrackRow: View {
    let title: String
    var symbol = "plus.circle"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .foregroundColor(.accentColor)
                    .font(.system(size: 16))
                Text(title)
                    .font(.system(size: 13))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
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
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .font(.system(size: 16))

                VStack(alignment: .leading, spacing: 2) {
                    if let track = track {
                        let displayTitle =
                            track.title?.isEmpty == false
                            ? track.title! : (track.language?.uppercased() ?? "Track \(index + 1)")
                        Text(displayTitle)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? .primary : .secondary)
                            .lineLimit(1)
                            .help(displayTitle)

                        HStack(spacing: 6) {
                            let codecUpper = track.codecName.uppercased()
                            let typeInfo = track.isBitmap ? "Bitmap" : "Text"
                            Text("\(codecUpper) • \(typeInfo)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)

                            if track.isDefault {
                                DefaultBadge()
                            }
                        }
                    } else {
                        Text("Off")
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? .primary : .secondary)
                    }
                }

                Spacer()
            }
            .padding(.horizontal, inForm ? 0 : 16)
            .padding(.vertical, inForm ? 0 : 8)
            .contentShape(Rectangle())
            .background(!inForm && isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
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
