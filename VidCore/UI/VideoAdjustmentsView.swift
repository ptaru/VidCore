import SwiftUI
import VidCoreEngine

struct VideoAdjustmentsView: View {
    @Bindable var player: MediaPlayer
    var viewModel: PlayerViewModel? = nil
    var page: Page? = nil
    @State private var ownPage = Page.adjustments
    @State private var profiles = Preferences.processingProfiles

    enum Page: String, CaseIterable {
        case adjustments = "Adjustments"
        case processing = "Processing"
    }

    var body: some View {
        if let page {
            content(page)
        } else {
            VStack(spacing: 0) {
                Picker("View", selection: $ownPage) {
                    ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.top, 10)

                content(ownPage)
            }
        }
    }

    @ViewBuilder
    private func content(_ page: Page) -> some View {
        switch page {
        case .adjustments: adjustments
        case .processing: processing
        }
    }

    private var adjustments: some View {
        Form {
            VideoAdjustmentsControls(
                picture: $player.pictureAdjustments,
                geometry: $player.geometryOverrides,
                effectiveGeometry: player.effectiveDisplayGeometry,
                hasBlackBarMetadata: player.hasBlackBarMetadata
            )
        }
        .formStyle(.grouped)
    }

    private var processing: some View {
        NavigationStack {
            Form {
                if let viewModel, !profiles.isEmpty {
                    Section("Profile") {
                        Picker("Profile", selection: Binding(
                            get: { viewModel.activeProfileID },
                            set: { newID in
                                let selected = newID.flatMap { id in profiles.first { $0.id == id } }
                                viewModel.selectProcessingProfile(selected)
                            }
                        )) {
                            Text("Default").tag(UUID?.none)
                            ForEach(profiles) { profile in
                                Text(profile.name).tag(Optional(profile.id))
                            }
                        }

                        if player.pictureAdjustments.processing != viewModel.effectiveBaseProcessing {
                            HStack {
                                Text("Modified from profile")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Reset") {
                                    let selected = viewModel.activeProfileID.flatMap { id in
                                        profiles.first { $0.id == id }
                                    }
                                    viewModel.selectProcessingProfile(selected)
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Section {
                    Toggle("Split-Screen A/B Compare", isOn: Binding(
                        get: { player.pictureAdjustments.comparison.isSplit },
                        set: { player.pictureAdjustments.comparison = $0 ? .split(0.5) : .off }
                    ))
                    #if os(iOS)
                    if case .split(let position) = player.pictureAdjustments.comparison {
                        LabeledContent("Divider Position") {
                            Slider(value: Binding(get: { position },
                                                  set: { player.pictureAdjustments.comparison = .split($0) }),
                                   in: 0.02...0.98)
                        }
                    }
                    #endif
                } header: {
                    Text("Compare")
                } footer: {
                    #if os(macOS)
                    Text("Drag the divider in the player window to compare the original fast path (left) against active processing (right). Hold \\ in the player window to temporarily bypass processing.")
                        .foregroundStyle(.secondary)
                    #else
                    Text("Drag the divider on the picture to compare the original fast path (left) against active processing (right). Hold the Bypass control on the picture, or hold \\ with a hardware keyboard, to temporarily show the original.")
                        .foregroundStyle(.secondary)
                    #endif
                }

                Section {
                    if let progress = player.watermarkEstimationProgress {
                        HStack {
                            ProgressView(value: progress)
                            Button("Cancel") { player.cancelWatermarkEstimation() }
                        }
                    } else {
                        Button(player.pictureAdjustments.watermarkMatte == nil
                               ? "Select Watermark Region…"
                               : "Reselect Watermark Region…") {
                            player.isSelectingWatermarkRegion = true
                        }
                        .disabled(player.sourceURL == nil)
                    }
                    if let matte = player.pictureAdjustments.watermarkMatte {
                        LabeledContent("Strength") {
                            HStack {
                                Slider(
                                    value: Binding(
                                        get: { Double(matte.strength) },
                                        set: { player.pictureAdjustments.watermarkMatte?.strength = Float($0) }
                                    ),
                                    in: Double(WatermarkMatte.strengthRange.lowerBound)...Double(WatermarkMatte.strengthRange.upperBound)
                                )
                                Text("\(Int((matte.strength * 100).rounded()))%")
                                    .monospacedDigit()
                                    .frame(width: 40, alignment: .trailing)
                            }
                        }
                        .help("Raise if the watermark is still faintly visible; lower if its letters look darker than the background.")
                        Button("Remove Watermark Matte", role: .destructive) {
                            player.clearWatermark()
                        }
                    }
                    if let error = player.watermarkError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Watermark Removal")
                } footer: {
                    #if os(macOS)
                    Text("Drag a box around a static translucent logo in the player window. VidCore samples frames in the background to estimate and invert its alpha matte without blurring. Adjust Strength if traces of the logo remain or its outline turns dark.")
                        .foregroundStyle(.secondary)
                    #else
                    Text("Drag a box around a static translucent logo on the picture. VidCore samples frames in the background to estimate and invert its alpha matte without blurring. Adjust Strength if traces of the logo remain or its outline turns dark.")
                        .foregroundStyle(.secondary)
                    #endif
                }

                VideoProcessingControls(
                    settings: $player.pictureAdjustments.processing,
                    context: processingContext,
                    usesInlineNavigation: true
                )

                Section {
                    Button("Reset Processing to Defaults") {
                        player.pictureAdjustments.processing = Preferences.processing
                    }
                    .disabled(player.pictureAdjustments.processing == Preferences.processing)
                }
            }
            .formStyle(.grouped)
            .onAppear {
                profiles = Preferences.processingProfiles
            }
        }
    }

    private var processingContext: VideoProcessingContext {
        // Read observable track/info state so switching DV <-> Base Layer updates the panel live.
        _ = player.selectedVideoTrackIndex
        _ = player.isSwitchingVideoTrack
        guard let info = player.videoInfo else { return .all }
        let isNativeDV = (player.renderer as? VideoPresentationTarget)?.isPresentingNativeDolbyVision ?? false
        let isHDR = info.isHDR || info.isDolbyVision
        let isPQ = info.colorTransfer == 16 || info.doviProfile == 5
        let isDoViP5 = info.doviProfile == 5
        #if os(macOS)
        let displayID = NSScreen.main?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let isExternal = displayID.map { CGDisplayIsBuiltin($0) == 0 } ?? true
        #else
        // Display mode matching is a Mac feature.
        let isExternal = false
        #endif
        return VideoProcessingContext(
            isAllOptions: false,
            isNativeDolbyVision: isNativeDV,
            isHDR: isHDR,
            isPQ: isPQ,
            isDoViProfile5: isDoViP5,
            sourceWidth: info.width,
            isExternalDisplay: isExternal
        )
    }
}

/// Geometry, framing, deinterlacing and picture controls shared by Video Adjustments and the Export sheet.
struct VideoAdjustmentsControls: View {
    @Binding var picture: VideoPictureAdjustments
    @Binding var geometry: VideoGeometryOverrides
    var effectiveGeometry: VideoDisplayGeometry
    var showBlackBars = true
    var hasBlackBarMetadata = true

    var body: some View {
        Section("Display") {
            Picker("Aspect Ratio", selection: $geometry.aspectRatio) {
                ForEach(AspectRatioOverride.allCases, id: \.self) { ratio in
                    Text(ratio.label).tag(ratio)
                }
            }
            LabeledContent("Rotation") {
                HStack(spacing: 8) {
                    Button {
                        geometry.rotationQuarterTurns -= 1
                    } label: {
                        Image(systemName: "rotate.left")
                    }
                    .help("Rotate 90° Anticlockwise")
                    .accessibilityLabel("Rotate 90° Anticlockwise")

                    Button {
                        geometry.rotationQuarterTurns += 1
                    } label: {
                        Image(systemName: "rotate.right")
                    }
                    .help("Rotate 90° Clockwise")
                    .accessibilityLabel("Rotate 90° Clockwise")
                }
                // In an iOS form row, plain buttons merge into one action; bordered style keeps them separate.
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Toggle("Flip Horizontally", isOn: $geometry.flipHorizontal)
            Toggle("Flip Vertically", isOn: $geometry.flipVertical)
            Button("Reset Video Geometry") {
                geometry = VideoGeometryOverrides()
            }
            .disabled(geometry.isIdentity)
        }

        Section("Framing") {
            Picker("Crop to Aspect Ratio", selection: $geometry.crop) {
                ForEach(AspectRatioOverride.allCases, id: \.self) { ratio in
                    Text(ratio == .default ? "None" : ratio.label).tag(ratio)
                }
            }
            if showBlackBars {
                BlackBarControls(
                    settings: $picture.processing, hasMetadata: hasBlackBarMetadata)
            }
            slider("Zoom", value: $geometry.zoom, range: VideoGeometryOverrides.zoomRange)
            slider("Horizontal Pan", value: $geometry.panX, range: VideoGeometryOverrides.panRange)
                .disabled(!effectiveGeometry.canPanHorizontally)
            slider("Vertical Pan", value: $geometry.panY, range: VideoGeometryOverrides.panRange)
                .disabled(!effectiveGeometry.canPanVertically)

            Button("Reset Framing") {
                var framing = geometry
                framing.crop = .default
                framing.zoom = 1
                framing.panX = 0
                framing.panY = 0
                geometry = framing
                if showBlackBars {
                    picture.processing.blackBars = .off
                }
            }
            .disabled(geometry.crop == .default && geometry.zoom == 1
                      && geometry.panX == 0 && geometry.panY == 0
                      && (!showBlackBars || picture.processing.blackBars == .off))
        }

        Section("Picture") {
            VideoDeinterlaceControls(settings: $picture.deinterlace)
            slider("Brightness", value: $picture.brightness,
                   range: VideoPictureAdjustments.brightnessRange)
            slider("Contrast", value: $picture.contrast,
                   range: VideoPictureAdjustments.contrastRange)
            slider("Saturation", value: $picture.saturation,
                   range: VideoPictureAdjustments.saturationRange)
            slider("Gamma", value: $picture.gamma,
                   range: VideoPictureAdjustments.gammaRange)
            Button("Reset Picture") {
                var reset = VideoPictureAdjustments()
                reset.processing = picture.processing
                picture = reset
            }
            .disabled(picture.hasNeutralControls
                      && picture.deinterlace == VideoDeinterlaceSettings())
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        let percentage = value.wrappedValue.formatted(.percent.precision(.fractionLength(0)))
        let label = Text(title).frame(width: 100, alignment: .leading)
        let step = 0.01
        return HStack {
            #if os(iOS)
            // iOS doesn't show a slider's own label.
            Text(title).frame(width: 90, alignment: .leading).accessibilityHidden(true)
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
            .accessibilityValue(percentage)

            Text(percentage)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }
}

/// Deinterlacing pickers shared by the Video Adjustments popover and Settings.
struct VideoDeinterlaceControls: View {
    @Binding var settings: VideoDeinterlaceSettings

    var body: some View {
        Picker("Deinterlace", selection: $settings.mode) {
            ForEach(VideoDeinterlaceMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        Group {
            Picker("Motion", selection: $settings.rate) {
                ForEach(VideoDeinterlaceRate.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Picker("Interpolation", selection: $settings.interpolation) {
                ForEach(VideoDeinterlaceInterpolation.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .help("Clean Motion avoids ghosts of neighbouring pictures in content that changes completely between fields, at some loss of detail.")
            Picker("Field Order", selection: $settings.dominance) {
                ForEach(VideoFieldDominance.allCases, id: \.self) { Text($0.label).tag($0) }
            }
        }
        .disabled(settings.mode == .off)
    }
}
