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
    var inForm = false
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
        } else if inForm {
            groupedFormBody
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

    @ViewBuilder
    private var groupedFormBody: some View {
        groupedSliderRow("Scale", value: $appearance.scale, range: 0.5...2.5, step: 0.05) {
            Text(appearance.scale.formatted(.percent.precision(.fractionLength(0))))
        }
        groupedSliderRow("Vertical Position", value: $appearance.position, range: 0...1, step: 0.05) {
            Text(appearance.position.formatted(.percent.precision(.fractionLength(0))))
        }
        if scope != .bitmap {
            Picker("Font", selection: $appearance.font) {
                Text("Default").tag(nil as String?)
                Divider()
                ForEach(Self.installedFonts, id: \.self) { font in
                    Text(font).tag(font as String?)
                }
            }
        }
        if scope == .full {
            Picker("Font Weight", selection: $appearance.fontWeight) {
                ForEach(SubtitleFontWeight.allCases, id: \.self) { weight in
                    Text(weight.label).tag(weight)
                }
            }
            ColorPicker("Text Colour", selection: textColorBinding, supportsOpacity: false)
            groupedSliderRow("Text Opacity", value: $appearance.textOpacity, range: 0.2...1, step: 0.05) {
                Text(appearance.textOpacity.formatted(.percent.precision(.fractionLength(0))))
            }
            Picker("Edge Style", selection: $appearance.edgeStyle) {
                ForEach(SubtitleEdgeStyle.allCases, id: \.self) { style in
                    Text(style.label).tag(style)
                }
            }
            ColorPicker("Background Colour", selection: backgroundColorBinding, supportsOpacity: false)
            groupedSliderRow("Background Opacity", value: $appearance.backgroundOpacity, range: 0...1, step: 0.05) {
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

    private func groupedSliderRow<ValueLabel: View>(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        @ViewBuilder valueLabel: () -> ValueLabel
    ) -> some View {
        let label = Text(title).frame(width: 110, alignment: .leading)
        return HStack {
            #if os(iOS)
            Text(title).frame(width: 100, alignment: .leading).accessibilityHidden(true)
            #endif
            Group {
                if #available(macOS 26, *) {
                    // SwiftUI adds ticks for stepped sliders on macOS 26 and later.
                    Slider(value: Binding(
                        get: { value.wrappedValue },
                        set: { newValue in
                            let steps = ((newValue - range.lowerBound) / step).rounded()
                            value.wrappedValue = min(range.upperBound, range.lowerBound + steps * step)
                        }
                    ), in: range) { label }
                } else {
                    Slider(value: value, in: range, step: step) { label }
                }
            }
            valueLabel()
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
                .accessibilityHidden(true)
        }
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

/// Settings for subtitles generated from speech, shared by the Mac and iOS apps.
enum SpeechSubtitleSettings {
    enum Key {
        static let schedule = "speechSubtitleSchedule"
        static let jobs = "speechSubtitleJobs"
        static let preferCentreChannel = "speechSubtitlePreferCentreChannel"
        static let all = [schedule, jobs, preferCentreChannel]
    }

    /// Stored schedule: "automatic", or a `SpeechSubtitleOptions.Schedule` raw value.
    static let automatic = "automatic"
    /// Parallel job counts offered; 0 means automatic.
    static let jobChoices = [0, 1, 2, 4, 6]

    /// Whether this system has the speech model (macOS 26 / iOS 26 and later).
    static var isSupported: Bool {
        if #available(macOS 26, iOS 26, *) { return true }
        return false
    }

    static func options(for url: URL) -> SpeechSubtitleOptions {
        let defaults = UserDefaults.standard
        let stored = defaults.string(forKey: Key.schedule) ?? automatic
        let schedule = SpeechSubtitleOptions.Schedule(rawValue: stored)
            ?? SpeechSubtitleOptions.automaticSchedule(for: url)
        let jobs = defaults.integer(forKey: Key.jobs)
        let preferCentre = defaults.object(forKey: Key.preferCentreChannel) as? Bool ?? true
        return SpeechSubtitleOptions(
            schedule: schedule, jobs: jobs > 0 ? jobs : SpeechSubtitleOptions.automaticJobs,
            preferCentreChannel: preferCentre)
    }

    @MainActor static func generate(with player: MediaPlayer) {
        guard let url = player.sourceURL else { return }
        player.generateSubtitles(options: options(for: url))
    }
}

/// Menu item that starts, or stops, generating subtitles from the video's speech.
struct GenerateSubtitlesButton: View {
    let player: MediaPlayer
    var onAction: () -> Void = {}

    var body: some View {
        if player.isGeneratingSubtitles {
            Button("Stop Generating Subtitles") {
                player.cancelSubtitleGeneration()
                onAction()
            }
        } else {
            Button("Generate Subtitles from Speech") {
                SpeechSubtitleSettings.generate(with: player)
                onAction()
            }
            .disabled(!player.canGenerateSubtitles)
        }
    }
}

extension SpeechSubtitleProgress {
    /// Title, detail and bar fraction for the progress notice, the same on Mac and iOS.
    var notice: (title: String, detail: String, fraction: Double?) {
        switch phase {
        case .preparingLanguage(let downloaded):
            return ("Downloading speech model", "\(language) · needed once", downloaded)
        case .transcribing, .finished:
            let share = duration > 0 ? min(1, covered / duration) : 0
            return ("Generating subtitles", "\(language) · \(Int((share * 100).rounded(.down)))% transcribed", share)
        }
    }
}

/// The Generated Subtitles settings section, shared by the Mac and iOS settings.
struct SpeechSubtitleSettingsSection: View {
    @AppStorage(SpeechSubtitleSettings.Key.schedule) private var schedule = SpeechSubtitleSettings.automatic
    @AppStorage(SpeechSubtitleSettings.Key.jobs) private var jobs = 0
    @AppStorage(SpeechSubtitleSettings.Key.preferCentreChannel) private var usesCentre = true
    @State private var cache = GeneratedSubtitleCache.summary()

    var body: some View {
        Section {
            Picker("Read audio", selection: $schedule) {
                Text("Automatically").tag(SpeechSubtitleSettings.automatic)
                Text("Whole file").tag(SpeechSubtitleOptions.Schedule.wholeFile.rawValue)
                Text("Around the playhead").tag(SpeechSubtitleOptions.Schedule.aroundPlayhead.rawValue)
            }
            Picker("Parallel jobs", selection: $jobs) {
                ForEach(SpeechSubtitleSettings.jobChoices, id: \.self) { count in
                    if count == 0 {
                        Text("Automatic (\(SpeechSubtitleOptions.automaticJobs))").tag(0)
                    } else {
                        Text("\(count)").tag(count)
                    }
                }
            }
            Toggle("Use the centre channel of surround audio", isOn: $usesCentre)
            LabeledContent("Generated subtitle cache") {
                HStack(spacing: 12) {
                    Text(cacheDescription)
                        .foregroundStyle(.secondary)
                    Button("Clear") {
                        GeneratedSubtitleCache.clear()
                        cache = GeneratedSubtitleCache.summary()
                    }
                    .disabled(cache.entryCount == 0)
                }
            }
        } header: {
            Text("Generated Subtitles")
        } footer: {
            Text("Subtitles generated from speech use the speech model built into \(Self.system). Automatically reads the whole file, starting at the playhead, but reads only around the playhead on network shares. More parallel jobs finish sooner and use more power. Dialogue is clearest in the centre channel.")
                .foregroundStyle(.secondary)
        }
        .onAppear { cache = GeneratedSubtitleCache.summary() }
    }

    #if os(macOS)
    private static let system = "macOS"
    #else
    private static let system = "iOS"
    #endif

    private var cacheDescription: String {
        guard cache.entryCount > 0 else { return "Empty" }
        let tracks = cache.entryCount == 1 ? "1 track" : "\(cache.entryCount) tracks"
        return "\(tracks) · \(cache.totalBytes.formatted(.byteCount(style: .file)))"
    }
}
