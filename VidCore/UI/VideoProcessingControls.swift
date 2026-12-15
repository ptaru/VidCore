#if os(macOS)
import AppKit
#endif
import SwiftUI
import VidCoreEngine
import VideoToolbox

struct VideoProcessingControls: View {
    @Binding var settings: VideoProcessingSettings
    var shaderFooter: String? = nil
    /// Active video/display context; defaults to `.all` for Settings and Profiles.
    var context: VideoProcessingContext = .all
    /// When true, pushes subpages via `NavigationLink` inside the host `NavigationStack`.
    var usesInlineNavigation: Bool = false

    @State private var shaders: [UserShaderInfo] = []
    @State private var errors: [String: String] = [:]
    @State private var neuralModels: [NeuralModelInfo] = []
    @State private var neuralModelTree: [NeuralModelNode] = []
    @State private var showingNeuralModelPicker = false
    @Environment(\.presentSettingsSheet) private var presentSettingsSheet
    @State private var luts: [String] = []
    #if os(iOS)
    @Environment(\.importAddOn) private var importAddOn
    #endif

    // Cached once per process; VideoToolbox ML queries can be slow and support doesn't change at runtime.
    private enum VideoToolboxCapabilities {
        #if targetEnvironment(simulator)
        // The Simulator SDK has no VideoToolbox frame processors.
        static let supportsSuperResolution = false
        static let supportsDenoise = false
        static let supportsInterpolation = false
        #else
        static let supportsSuperResolution: Bool = {
            if #available(macOS 26.0, *) { return VTLowLatencySuperResolutionScalerConfiguration.isSupported }
            return false
        }()
        static let supportsDenoise: Bool = {
            if #available(macOS 26.0, *) { return VTTemporalNoiseFilterConfiguration.isSupported }
            return false
        }()
        static let supportsInterpolation: Bool = {
            if #available(macOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
            return false
        }()
        #endif
    }

    private var supportsSuperResolution: Bool { VideoToolboxCapabilities.supportsSuperResolution }
    private var supportsDenoise: Bool { VideoToolboxCapabilities.supportsDenoise }
    private var supportsInterpolation: Bool { VideoToolboxCapabilities.supportsInterpolation }

    var body: some View {
        Section {
            if context.showMetalScaling {
                Picker("Chroma Upscaling", selection: $settings.chromaUpscaler) {
                    ForEach(VideoChromaUpscaler.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if context.showUpscaling {
                    Picker("Upscaling", selection: $settings.upscaler) {
                        ForEach(VideoScaler.upscalers, id: \.self) { Text($0.label).tag($0) }
                    }
                    if settings.upscaler != .bilinear && settings.upscaler != .metalFX {
                        Toggle("Anti-ringing", isOn: $settings.antiRinging)
                    }
                }
                if context.showDownscaling {
                    Picker("Downscaling", selection: $settings.downscaler) {
                        ForEach(VideoScaler.downscalers, id: \.self) { Text($0.label).tag($0) }
                    }
                    if settings.downscaler != .bilinear {
                        Toggle("Downscale in linear light", isOn: $settings.linearLightDownscaling)
                    }
                }
            }
            if showsSuperResolution {
                Toggle("Super resolution (VideoToolbox)", isOn: $settings.superResolution)
                    .help("Doubles video up to 1280 pixels across with Apple's machine-learning upscaler before it is drawn, when it is shown at least half again as large. \(videoToolboxRequirement)")
            }
            Picker("Sharpening", selection: $settings.sharpen) {
                ForEach(VideoFilterStrength.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if settings.sharpen != .off {
                Picker("Sharpening Mode", selection: $settings.sharpenMode) {
                    ForEach(VideoSharpenMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
        } header: {
            Text(context.showMetalScaling || showsSuperResolution ? "Scaling" : "Sharpening")
        } footer: {
            if context.showUpscaling || context.showDownscaling {
                Text("Bilinear draws the picture directly with no extra GPU passes. Luma-guided chroma keeps colour edges on luma edges. Lanczos and Spline are sharpest, MetalFX is Apple's spatial upscaler.")
                    .foregroundStyle(.secondary)
            } else if context.showMetalScaling {
                Text("Luma-guided chroma keeps colour edges on luma edges.")
                    .foregroundStyle(.secondary)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: settings.upscaler)
        .animation(.easeInOut(duration: 0.2), value: settings.downscaler)
        .animation(.easeInOut(duration: 0.2), value: settings.sharpen)

        Section {
            Picker("Debanding", selection: $settings.deband) {
                ForEach(VideoFilterStrength.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if settings.deband != .off {
                Toggle("Boost debanding during fades", isOn: $settings.debandFadeBoost)
                    .help("Increases debanding strength during smooth fade-in and fade-out transitions without softening normal scenes.")
            }
            Picker("Deblocking", selection: $settings.deblock) {
                ForEach(VideoFilterStrength.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if context.showDenoise && (supportsDenoise || settings.denoise != .off) {
                Picker("Noise Reduction", selection: $settings.denoise) {
                    ForEach(VideoFilterStrength.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .help("VideoToolbox's temporal noise filter. \(videoToolboxRequirement)")
            }
        } header: {
            Text("Artefact Removal")
        }
        .animation(.easeInOut(duration: 0.2), value: settings.deband)

        if context.showHDRAndColorSection {
            Section {
                if context.showHDRControls {
                    Picker("HDR Tone Mapping", selection: $settings.toneMapping) {
                        ForEach(VideoHDRToneMapping.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .help(toneMappingHelp)
                    if context.showDynamicPeak {
                        Toggle("Dynamic HDR peak detection", isOn: $settings.dynamicPeakDetection)
                            .help("Measures each frame's brightness and maps to it instead of the stream's stated peak.")
                    }
                    Toggle("Compress out-of-gamut colours", isOn: $settings.gamutCompression)
                        .help("When tone mapping wide-gamut HDR, desaturates colours the display can't show towards their brightness instead of clipping them.")
                    if settings.toneMapping == .vidcore {
                        if context.showHDRTargetPeak {
                            Picker("Target Peak Brightness", selection: $settings.hdrTargetPeakNits) {
                                Text("Automatic (Display Headroom)").tag(0.0)
                                ForEach([100.0, 200.0, 300.0, 400.0, 600.0, 1000.0, 1600.0], id: \.self) { nits in
                                    Text("\(Int(nits)) nits").tag(nits)
                                }
                            }
                        }
                        LabeledContent("Contrast Recovery") {
                            Slider(value: $settings.hdrContrastRecovery, in: 0...1)
                                .frame(maxWidth: 160)
                            Text(settings.hdrContrastRecovery.formatted(.percent.precision(.fractionLength(0))))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 36, alignment: .trailing)
                        }
                        LabeledContent("Highlight Desaturation") {
                            Slider(value: $settings.hdrHighlightDesaturation, in: 0...1)
                                .frame(maxWidth: 160)
                            Text(settings.hdrHighlightDesaturation.formatted(.percent.precision(.fractionLength(0))))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 36, alignment: .trailing)
                        }
                    }
                }
                if context.showSDRLUT {
                    lutPicker("SDR LUT", selection: $settings.sdrLUT)
                }
                if context.showHDRLUT {
                    lutPicker("HDR LUT", selection: $settings.hdrLUT)
                }
                if context.showSDRLUT || context.showHDRLUT {
                    #if os(macOS)
                    Button("Open LUTs Folder") {
                        CalibrationLUTLibrary.prepareDirectory()
                        NSWorkspace.shared.open(CalibrationLUTLibrary.directory)
                    }
                    #else
                    Button("Import LUT…") { importAddOn?(.lut) }
                    #endif
                }
            } header: {
                Text(context.showHDRControls ? "HDR and Colour" : "Colour")
            } footer: {
                if let lutFooter {
                    Text(lutFooter)
                        .foregroundStyle(.secondary)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: settings.toneMapping)
        }

        if showsMotionSection {
            Section {
                if context.showSmoothMotion {
                    Toggle("Smooth motion", isOn: $settings.smoothMotion)
                        .help("Blends the two frames around each refresh where the frame rate doesn't divide the refresh rate, instead of holding frames unevenly.")
                }
                if showsFrameInterpolation {
                    Toggle("Frame interpolation (VideoToolbox)", isOn: $settings.frameInterpolation)
                        .help("Creates in-between frames up to the display's refresh rate with Apple's machine-learning frame interpolation. \(videoToolboxRequirement)")
                }
                if context.isAllOptions {
                    BlackBarControls(settings: $settings)
                }
                #if os(macOS)
                if context.showMatchRefreshRate {
                    Toggle("Match external display refresh rate", isOn: $settings.matchDisplayRefreshRate)
                        .help("Switches external monitors and HDMI TVs to an integer multiple of the video's frame rate during playback, restoring the original refresh rate when paused or closed.")
                }
                #endif
            } header: {
                Text(context.isAllOptions ? "Motion and Framing" : "Motion")
            }
        }

        if context.showDithering || context.showAdaptiveQuality {
            Section {
                if context.showDithering {
                    Picker("Dithering", selection: $settings.dither) {
                        ForEach(VideoDitherMode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }
                if context.showAdaptiveQuality {
                    Toggle("Lower quality when the GPU falls behind", isOn: $settings.adaptiveQuality)
                }
            } header: {
                Text("Output")
            } footer: {
                if context.isNativeDolbyVision {
                    Text(nativeDolbyVisionFooter)
                        .foregroundStyle(.secondary)
                } else if context.isAllOptions {
                    Text(allOptionsDolbyVisionFooter)
                        .foregroundStyle(.secondary)
                }
            }
        }

        if context.showNeuralModels {
            Section {
                if usesInlineNavigation {
                    NavigationLink {
                        NeuralModelPickerView(
                            selection: $settings.neuralModel,
                            models: neuralModels,
                            tree: neuralModelTree,
                            onReload: { Task { await reload() } },
                            isInline: true
                        )
                    } label: {
                        LabeledContent("Neural Model", value: neuralModelLabel)
                    }
                } else {
                    LabeledContent("Neural Model") {
                        Button {
                            if let presentSettingsSheet {
                                presentSettingsSheet {
                                    // Presented outside this view, so it keeps and reloads its own model list.
                                    DetachedNeuralModelPicker(
                                        selection: $settings.neuralModel,
                                        models: neuralModels,
                                        tree: neuralModelTree,
                                        onReload: { Task { await reload() } }
                                    )
                                }
                            } else {
                                showingNeuralModelPicker = true
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(neuralModelLabel)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .sheet(isPresented: $showingNeuralModelPicker) {
                        NeuralModelPickerView(
                            selection: $settings.neuralModel,
                            models: neuralModels,
                            tree: neuralModelTree,
                            onReload: { Task { await reload() } }
                        )
                    }
                }
            } header: {
                Text("Neural Models (CoreML / ANE)")
            } footer: {
                Text("Supports 1× filters and 2×–4× upscalers (luma or RGB), with optional sidecar .metal shaders.")
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            if shaders.isEmpty {
                Group {
                    #if os(iOS)
                    Text("No shaders installed.")
                    #else
                    Text("No shaders in the Shaders folder.")
                    #endif
                }
                .foregroundStyle(.secondary)
            }
            ForEach(shaders) { shader in
                Toggle(isOn: binding(for: shader)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shader.name)
                        Text(subtitle(for: shader))
                            .font(.caption)
                            .foregroundStyle(errors[shader.name] == nil ? Color.secondary : Color.red)
                            .lineLimit(3)
                    }
                }
            }
            HStack {
                #if os(macOS)
                Button("Open Shaders Folder") {
                    UserShaderLibrary.prepareDirectory()
                    NSWorkspace.shared.open(UserShaderLibrary.directory)
                }
                #else
                Button("Import Shader…") { importAddOn?(.shader) }
                #endif
                Button("Reload") { Task { await reload() } }
            }
        } header: {
            Text("User Shaders")
        } footer: {
            if let shaderFooter {
                Text(shaderFooter).foregroundStyle(.secondary)
            }
        }
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .modelPacksDidChange)) { _ in
            Task { await reload() }
        }
    }

    private var showsSuperResolution: Bool {
        context.showSuperResolution && (supportsSuperResolution || settings.superResolution)
    }

    private var showsFrameInterpolation: Bool {
        context.showFrameInterpolation && (supportsInterpolation || settings.frameInterpolation)
    }

    private var showsMotionSection: Bool {
        #if os(iOS)
        context.showSmoothMotion || showsFrameInterpolation || context.isAllOptions
        #else
        context.showSmoothMotion || showsFrameInterpolation || context.isAllOptions || context.showMatchRefreshRate
        #endif
    }

    private var videoToolboxRequirement: String {
        #if os(iOS)
        "Requires iOS 26 on a supported device."
        #else
        "Requires macOS 26 on a supported Mac."
        #endif
    }

    private var toneMappingHelp: String {
        #if os(iOS)
        "The system maps native PQ and HLG to the display. VidCore tone maps with BT.2390 into the display's current headroom itself."
        #else
        "macOS maps native PQ and HLG to the display. VidCore tone maps with BT.2390 into the display's current headroom itself."
        #endif
    }

    private var nativeDolbyVisionFooter: String {
        #if os(iOS)
        "The system is presenting Dolby Vision directly, so VidCore's own scaling and colour options don't apply. Switch to the base layer in Tracks to use them."
        #else
        "macOS is presenting Dolby Vision directly, so VidCore's own scaling and colour options don't apply. Switch to the base layer in Tracks to use them."
        #endif
    }

    private var allOptionsDolbyVisionFooter: String {
        #if os(iOS)
        "When the system presents Dolby Vision directly, PQ-domain filters (debanding, deblocking, sharpening, user shaders) and black-bar cropping run ahead of it; switch to the base layer in Tracks for VidCore scaling, tone mapping, or LUTs."
        #else
        "When macOS presents Dolby Vision directly, PQ-domain filters (debanding, deblocking, sharpening, user shaders) and black-bar cropping run ahead of it; switch to the base layer in Tracks for VidCore scaling, tone mapping, or LUTs."
        #endif
    }

    private var lutFooter: String? {
        switch (context.showSDRLUT, context.showHDRLUT) {
        case (true, true):
            "LUTs are .cube files: the SDR LUT applies to the video's own gamma-encoded RGB, the HDR LUT to PQ BT.2020."
        case (true, false):
            "LUTs are .cube files, applied to the video's own gamma-encoded RGB."
        case (false, true):
            "LUTs are .cube files, applied to the PQ BT.2020 signal."
        case (false, false):
            nil
        }
    }

    private func lutPicker(_ title: String, selection: Binding<String?>) -> some View {
        Picker(title, selection: selection) {
            Text("None").tag(String?.none)
            ForEach(luts, id: \.self) { Text($0).tag(Optional($0)) }
            // Keep a chosen LUT visible even if its file is gone.
            if let current = selection.wrappedValue, !luts.contains(current) {
                Text("\(current) (missing)").tag(Optional(current))
            }
        }
    }

    private func subtitle(for shader: UserShaderInfo) -> String {
        if let error = errors[shader.name] { return error }
        let stage: String = switch shader.hook {
        case .luma: "Luma plane"
        case .chroma: "Chroma planes"
        case .main: "Before scaling"
        case .scaled: "After scaling"
        }
        let hook = shader.scale == 1 || shader.hook == .scaled ? stage : String(format: "%@, %g×", stage, shader.scale)
        return shader.description.isEmpty ? hook : "\(hook) · \(shader.description)"
    }

    private func binding(for shader: UserShaderInfo) -> Binding<Bool> {
        Binding(
            get: { settings.userShaders.contains(shader.name) },
            set: { enabled in
                var names = Set(settings.userShaders)
                if enabled { names.insert(shader.name) } else { names.remove(shader.name) }
                // Enabled shaders run in the folder's name order.
                settings.userShaders = shaders.map(\.name).filter(names.contains)
            }
        )
    }

    private var neuralModelLabel: String {
        guard let current = settings.neuralModel else { return "Off" }
        if let info = neuralModels.first(where: { $0.name == current }) {
            return info.displayName
        }
        return "\(current) (missing)"
    }

    private func reload() async {
        let (models, tree, foundLUTs, foundShaders) = await Task.detached(priority: .userInitiated) {
            UserShaderLibrary.prepareDirectory()
            NeuralModelLibrary.prepareDirectory()
            CalibrationLUTLibrary.prepareDirectory()
            return (
                NeuralModelLibrary.availableModels(),
                NeuralModelLibrary.modelTree(),
                CalibrationLUTLibrary.availableLUTs(),
                UserShaderLibrary.availableShaders()
            )
        }.value
        neuralModels = models
        neuralModelTree = tree
        luts = foundLUTs
        shaders = foundShaders
        var messages: [String: String] = [:]
        for shader in foundShaders {
            if let message = await UserShaderLibrary.validate(
                UserShaderLibrary.directory.appendingPathComponent(shader.name)) {
                messages[shader.name] = message
            }
        }
        errors = messages
    }
}

struct BlackBarControls: View {
    @Binding var settings: VideoProcessingSettings
    var hasMetadata = true

    var body: some View {
        Picker("Black Bars", selection: $settings.blackBars) {
            ForEach(BlackBarMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .help("Mask paints letterbox and pillarbox bars black, hiding noise or stray picture in them. Crop removes them.")
        if settings.blackBars != .off, hasMetadata {
            Picker("Black Bars Source", selection: $settings.blackBarSource) {
                ForEach(BlackBarSource.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .help("Metadata uses the Dolby Vision Level 5 active area. Auto-Detect measures the bars in the picture. System Dolby Vision presentation can only use Level 5.")
        }
    }
}

/// Neural model picker shown via `presentSettingsSheet`: the sheet is built once, so it
/// holds and rescans its own model list.
private struct DetachedNeuralModelPicker: View {
    @Binding var selection: String?
    @State var models: [NeuralModelInfo]
    @State var tree: [NeuralModelNode]
    let onReload: () -> Void

    var body: some View {
        NeuralModelPickerView(selection: $selection, models: models, tree: tree) {
            onReload()
            Task {
                let (foundModels, foundTree) = await Task.detached(priority: .userInitiated) {
                    (NeuralModelLibrary.availableModels(), NeuralModelLibrary.modelTree())
                }.value
                models = foundModels
                tree = foundTree
            }
        }
    }
}
