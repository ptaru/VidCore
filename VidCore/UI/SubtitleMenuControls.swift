#if os(macOS)
import AppKit
#endif
import SwiftUI
import VidCoreEngine

struct SubtitleTrackChoices: View {
    let player: MediaPlayer
    var secondary = false
    var onSelect: ((Int) async -> Void)?

    var body: some View {
        let selected = secondary ? player.selectedSecondarySubtitleTrackIndex : player.selectedSubtitleTrackIndex
        let other = secondary ? player.selectedSubtitleTrackIndex : player.selectedSecondarySubtitleTrackIndex
        Button {
            select(-1)
        } label: {
            choice("Off", isSelected: selected == -1)
        }
        ForEach(Array(player.subtitleTracks.enumerated()), id: \.element.id) { index, track in
            Button {
                select(index)
            } label: {
                choice(track.displayName, isSelected: selected == index)
            }
            .disabled(index == other)
        }
    }

    private func choice(_ title: String, isSelected: Bool) -> some View {
        Label {
            Text(title)
        } icon: {
            if isSelected { Image(systemName: "checkmark") }
        }
    }

    private func select(_ index: Int) {
        Task {
            if let onSelect {
                await onSelect(index)
            } else {
                await player.selectSubtitleTrack(at: index, secondary: secondary)
            }
        }
    }
}

enum SubtitleCustomizationScope {
    case full
    case styledText
    case bitmap
}

extension SubtitleTrackInfo {
    var customizationScope: SubtitleCustomizationScope {
        if isBitmap { return .bitmap }
        if codecName == "ass" || codecName == "ssa" { return .styledText }
        return .full
    }
}

struct SubtitleAppearanceControls: View {
    @Binding var appearance: SubtitleAppearance
    var defaultPosition: Double = 0
    var inMenu = false
    var scope: SubtitleCustomizationScope = .full

    private let scales = [0.75, 1, 1.25, 1.5, 2]
    private let positions = ["Bottom", "Lower", "Centre", "Upper", "Top"]
    private let backgroundOpacities: [(label: String, value: Double)] = [
        ("None", 0),
        ("Subtle (30%)", 0.3),
        ("Medium (60%)", 0.6),
        ("Solid (100%)", 1.0),
    ]
    private let menuFonts = ["Arial", "Georgia", "Helvetica Neue", "Menlo", "Verdana"]
    #if os(macOS)
    private static let installedFonts: [String] = NSFontManager.shared.availableFontFamilies.sorted()
    #else
    private static let installedFonts: [String] = UIFont.familyNames.sorted()
    #endif

    private var textColorBinding: Binding<Color> {
        Binding(
            get: { appearance.textColor.swiftUIColor },
            set: { appearance.textColor = SubtitleColor(swiftUIColor: $0) }
        )
    }

    private var backgroundColorBinding: Binding<Color> {
        Binding(
            get: { appearance.backgroundColor.swiftUIColor },
            set: { appearance.backgroundColor = SubtitleColor(swiftUIColor: $0) }
        )
    }

    var body: some View {
        if inMenu {
            menuBody
        } else {
            formBody
        }
    }

    @ViewBuilder
    private var menuBody: some View {
        Menu("Scale") {
            Picker("Scale", selection: $appearance.scale) {
                ForEach(scales, id: \.self) { scale in
                    Text(scale.formatted(.percent)).tag(scale)
                }
            }
            .labelsHidden()
        }
        Menu("Vertical Position") {
            Picker("Vertical Position", selection: $appearance.position) {
                ForEach(positions.indices, id: \.self) { index in
                    Text(positions[index]).tag(Double(index) / 4)
                }
            }
            .labelsHidden()
        }
        if scope != .bitmap {
            Menu("Font") {
                Picker("Font", selection: $appearance.font) {
                    Text("Default").tag(nil as String?)
                    ForEach(menuFonts, id: \.self) { font in
                        Text(font).tag(font as String?)
                    }
                }
                .labelsHidden()
            }
        }
        if scope == .full {
            Menu("Font Weight") {
                Picker("Font Weight", selection: $appearance.fontWeight) {
                    ForEach(SubtitleFontWeight.allCases, id: \.self) { weight in
                        Text(weight.label).tag(weight)
                    }
                }
                .labelsHidden()
            }
            Menu("Text Colour") {
                Picker("Text Colour", selection: $appearance.textColor) {
                    ForEach(SubtitleColor.textPresets, id: \.color) { preset in
                        Text(preset.name).tag(preset.color)
                    }
                }
                .labelsHidden()
            }
            Menu("Edge Style") {
                Picker("Edge Style", selection: $appearance.edgeStyle) {
                    ForEach(SubtitleEdgeStyle.allCases, id: \.self) { style in
                        Text(style.label).tag(style)
                    }
                }
                .labelsHidden()
            }
            Menu("Background") {
                Picker("Background", selection: $appearance.backgroundOpacity) {
                    ForEach(backgroundOpacities, id: \.value) { option in
                        Text(option.label).tag(option.value)
                    }
                }
                .labelsHidden()
            }
        }
        Divider()
        resetButton
    }

    @ViewBuilder
    private var formBody: some View {
        sliderRow("Scale", value: $appearance.scale, range: 0.5...2.5, step: 0.05) {
            Text(appearance.scale.formatted(.percent.precision(.fractionLength(0))))
        }
        sliderRow("Vertical Position", value: $appearance.position, range: 0...1, step: 0.05) {
            Text(appearance.position.formatted(.percent.precision(.fractionLength(0))))
        }
        if scope != .bitmap {
            pickerRow("Font") {
                Picker("Font", selection: $appearance.font) {
                    Text("Default").tag(nil as String?)
                    Divider()
                    ForEach(Self.installedFonts, id: \.self) { font in
                        Text(font).tag(font as String?)
                    }
                }
            }
        }
        if scope == .full {
            pickerRow("Font Weight") {
                Picker("Font Weight", selection: $appearance.fontWeight) {
                    ForEach(SubtitleFontWeight.allCases, id: \.self) { weight in
                        Text(weight.label).tag(weight)
                    }
                }
            }
            HStack {
                Text("Text Colour")
                Spacer(minLength: 8)
                ColorPicker("Text Colour", selection: textColorBinding, supportsOpacity: false)
                    .labelsHidden()
            }
            sliderRow("Text Opacity", value: $appearance.textOpacity, range: 0.2...1, step: 0.05) {
                Text(appearance.textOpacity.formatted(.percent.precision(.fractionLength(0))))
            }
            pickerRow("Edge Style") {
                Picker("Edge Style", selection: $appearance.edgeStyle) {
                    ForEach(SubtitleEdgeStyle.allCases, id: \.self) { style in
                        Text(style.label).tag(style)
                    }
                }
            }
            HStack {
                Text("Background Colour")
                Spacer(minLength: 8)
                ColorPicker("Background Colour", selection: backgroundColorBinding, supportsOpacity: false)
                    .labelsHidden()
            }
            sliderRow("Background Opacity", value: $appearance.backgroundOpacity, range: 0...1, step: 0.05) {
                Text(appearance.backgroundOpacity < 0.001
                     ? "None"
                     : appearance.backgroundOpacity.formatted(.percent.precision(.fractionLength(0))))
            }
        } else if scope == .bitmap {
            Text("Bitmap subtitles only support scale and position.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if scope == .styledText {
            Text("ASS/SSA subtitles use embedded styling; only scale, position, and font can be overridden.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        resetButton
    }

    private var resetButton: some View {
        Button("Reset Appearance") {
            appearance = SubtitleAppearance(position: defaultPosition)
        }
        .disabled(appearance == SubtitleAppearance(position: defaultPosition))
    }

    private func pickerRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title)
                .accessibilityHidden(true)
            Spacer(minLength: 8)
            content()
                .pickerStyle(.menu)
                .labelsHidden()
        }
    }

    private func sliderRow<ValueLabel: View>(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        @ViewBuilder valueLabel: () -> ValueLabel
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer(minLength: 8)
                valueLabel()
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
                .labelsHidden()
        }
    }
}

struct ExternalSubtitleCommands: View {
    let viewModel: PlayerViewModel
    var secondary = false

    var body: some View {
        let secondary = secondary
        Group {
            Button("Add Subtitle Files…") {
                Task { await viewModel.openExternalSubtitleFiles(secondary: secondary) }
            }
            Button("Find Subtitles in Video Folder…") {
                Task { await viewModel.openExternalSubtitleFolder(secondary: secondary) }
            }
        }
        .disabled(!viewModel.player.canSwitchTracks || viewModel.player.isLoadingExternalSubtitles)
    }
}
