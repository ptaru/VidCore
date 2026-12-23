import MediaCore
import SwiftUI
import VidCoreEngine

enum StemPreferences {
    enum Key {
        /// Relative name of the chosen model in the Models folder.
        static let model = "stemSeparationModel"
        static let enabled = "stemSeparationEnabled"
    }

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: Key.enabled) }

    static var modelName: String? { UserDefaults.standard.string(forKey: Key.model) }

    /// The chosen model, or the only usable one when none is chosen.
    static func resolve(in models: [StemModelInfo]) -> StemModelInfo? {
        let usable = models.filter(\.isUsable)
        if let name = modelName, let chosen = models.first(where: { $0.name == name }) { return chosen }
        return usable.count == 1 ? usable[0] : nil
    }

    @concurrent static func scan() async -> [StemModelInfo] {
        StemModelLibrary.prepareDirectory()
        return StemModelLibrary.availableModels()
    }

    @MainActor static func apply(to player: MediaPlayer) async {
        let model = isEnabled ? resolve(in: await scan()) : nil
        player.setStemModel(model)
    }

    static func title(forStem stem: String) -> String {
        stem.prefix(1).uppercased() + stem.dropFirst()
    }
}

/// Both stem controls display perceptual volume. The mixer stores linear gain.
@MainActor
func stemLevel(_ player: MediaPlayer, _ stem: String) -> Binding<Float> {
    Binding(
        get: { StemCurve.slider(fromGain: player.stemLevels.gain(stem)) },
        set: { value in
            var levels = player.stemLevels
            levels.gains[stem] = StemCurve.gain(fromSlider: value)
            player.setStemLevels(levels)
        })
}

struct KaraokeFormSection: View {
    let player: MediaPlayer
    @AppStorage(StemPreferences.Key.enabled) private var enabled = false

    private var vocals: String? {
        player.stemModel?.manifest?.stemNames.first { ["vocals", "vocal"].contains($0.lowercased()) }
    }

    var body: some View {
        Section {
            if enabled, player.stemModel != nil {
                if let reason = player.stemUnavailableReason {
                    Text(reason).foregroundStyle(.secondary)
                } else if let vocals {
                    KaraokeRow(player: player, stem: vocals)
                }
            }
            StemSeparationSettings()
        } header: {
            Text("Karaoke")
        } footer: {
            // In the footer, so the status coming and going doesn't move the rows.
            VStack(alignment: .leading, spacing: 6) {
                if enabled, player.stemUnavailableReason == nil { status }
                Text("On-device vocal separation.")
                    .foregroundStyle(.secondary)
            }
        }
        .task { await StemPreferences.apply(to: player) }
    }

    @ViewBuilder
    private var status: some View {
        if let error = player.stemError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        } else if let progress = player.stemProgress {
            switch progress.phase {
            case .loading, .separating:
                EmptyView()  // The row's bar shows this.
            case .running:
                let speed = progress.realtimeFactor.map { String(format: " · %.0f× real time", $0) } ?? ""
                Text("\(progress.modelTitle) on \(progress.computeUnits)\(speed)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct KaraokeRow: View {
    let player: MediaPlayer
    let stem: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Stage: Equatable { case off, starting, on }

    private var stage: Stage {
        guard player.stemLevels.gain(stem) < 1 else { return .off }
        return player.stemError == nil && player.stemProgress?.phase != .running ? .starting : .on
    }

    private var level: Binding<Float> { stemLevel(player, stem) }

    var body: some View {
        HStack(spacing: 12) {
            // Once on, the glyph turns karaoke off in place of the switch.
            Button { player.restoreStem(stem) } label: {
                KaraokeGlyph().foregroundStyle(.tint).frame(width: 24)
            }
            .buttonStyle(.borderless)
            .disabled(stage != .on)
            .help(stage == .on ? "Turn off karaoke" : "")
            .accessibilityLabel("Turn off karaoke")
            .accessibilityHidden(stage != .on)
            Text("Vocals").fixedSize()
            ZStack {
                switch stage {
                case .off:
                    Color.clear
                case .starting:
                    KaraokeLoadingProgress(phase: player.stemProgress?.phase, reduceMotion: reduceMotion) { shown in
                        KaraokeProgressBar(fraction: shown, caption: nil)
                    }
                    .transition(.opacity)
                case .on:
                    Slider(value: Binding(
                        get: { level.wrappedValue },
                        // Keep the separator warm until release if the drag reaches the top.
                        set: { level.wrappedValue = min($0, Float(1).nextDown) }
                    ), in: 0...1) { editing in
                        if !editing, level.wrappedValue == Float(1).nextDown { player.restoreStem(stem) }
                    }
                    .accessibilityLabel("Vocals")
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            if stage != .on {
                Toggle("Karaoke", isOn: Binding(
                    get: { stage != .off },
                    set: { $0 ? start() : player.restoreStem(stem) }
                ))
                .labelsHidden()
                .transition(.opacity)
            }
        }
        // The glyph would otherwise start the separator at the title.
        .fullWidthRowSeparator()
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: stage)
    }

    private func start() {
        var levels = player.stemLevels
        levels.gains[stem] = StemCurve.gain(fromSlider: StemCurve.startingLevel)
        player.setStemLevels(levels, fadingIn: player.isPlaying ? stem : nil)
    }
}

struct StemSeparationSettings: View {
    var openAddOns: (() -> Void)?
    @AppStorage(StemPreferences.Key.enabled) private var enabled = false
    @AppStorage(StemPreferences.Key.model) private var modelName = ""
    @State private var models: [StemModelInfo] = []

    private var usable: [StemModelInfo] { models.filter(\.isUsable) }
    private var chosen: StemModelInfo? { StemPreferences.resolve(in: models) }

    @State private var store = ModelPackStore.shared
    /// Set by Download, so the model starts playing once installed.
    @State private var enableWhenInstalled = false
    /// Loading the chosen model in the background after a change, so first use skips the compile.
    @State private var preparing: Task<Void, Never>?
    @State private var isPreparing = false

    private var pack: ModelPack? {
        store.manifest.first { $0.isStemSeparation && $0.isCompatible }
    }

    var body: some View {
        Group {
            if usable.isEmpty {
                LabeledContent("Stem separation") { downloadControl }
                if let pack, case .failed(let message) = store.state(of: pack) {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            } else {
                // "Off" or a model; with nothing chosen the only usable model plays, so show that one.
                Picker("Stem separation", selection: Binding(
                    get: { enabled ? (modelName.isEmpty ? (chosen?.name ?? "") : modelName) : "" },
                    set: { name in
                        enabled = !name.isEmpty
                        if !name.isEmpty { modelName = name }
                    })
                ) {
                    Text("Off").tag("")
                    ForEach(usable) { info in
                        Text(info.displayName).tag(info.name)
                    }
                }
                if enabled {
                    if isPreparing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Preparing \(chosen?.displayName ?? "model")…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .task {
            await reload()
            if store.manifest.isEmpty { await store.refreshManifest() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .modelPacksDidChange)) { _ in
            Task { await reload() }
        }
        .onChange(of: modelName) { prepareChosen() }
        .onChange(of: enabled) { prepareChosen() }
    }

    /// Compiles the chosen model; a later change replaces it, and cached models load in under a second.
    private func prepareChosen() {
        preparing?.cancel()
        guard enabled, let info = chosen, info.isUsable else {
            isPreparing = false
            return
        }
        isPreparing = true
        preparing = Task {
            await Self.prepare(info)
            guard !Task.isCancelled else { return }
            isPreparing = false
        }
    }

    @concurrent private static func prepare(_ info: StemModelInfo) async {
        do {
            try await StemModelLibrary.prepare(info)
        } catch {
            // Playback reports the failure when it loads the model.
        }
    }

    @ViewBuilder
    private var downloadControl: some View {
        if let pack {
            switch store.state(of: pack) {
            case .downloading(let fraction):
                ProgressView(value: fraction).frame(width: 90)
            case .installing:
                ProgressView().controlSize(.small)
            case .preparing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Preparing…").foregroundStyle(.secondary)
                }
            case .idle, .failed:
                Button("Download (\(ByteCountFormatter.string(fromByteCount: pack.size, countStyle: .file)))") {
                    enableWhenInstalled = true
                    store.install(pack)
                }
            }
        } else if store.isLoadingManifest {
            ProgressView().controlSize(.small)
        } else if let openAddOns {
            Button("Add-ons…", action: openAddOns)
        } else {
            Text("No model available").foregroundStyle(.secondary)
        }
    }

    private func reload() async {
        models = await StemPreferences.scan()
        if enableWhenInstalled, !usable.isEmpty {
            enableWhenInstalled = false
            enabled = true
        }
    }
}

struct KaraokeControl: View {
    let player: MediaPlayer
    let lyricsVisible: Bool
    @AppStorage(StemPreferences.Key.enabled) private var enabled = false
    @AppStorage(NowPlaying.Key.karaokeButton) private var visibility = KaraokeButtonVisibility.always
    /// Set when the button was pressed before a model was enabled, so karaoke starts once it loads.
    @State private var startsWhenReady = false
    @State private var offersDownload = false

    private var vocals: String? {
        player.stemModel?.manifest?.stemNames.first { ["vocals", "vocal"].contains($0.lowercased()) }
    }

    var body: some View {
        ZStack {
            if visibility.shows(lyricsVisible: lyricsVisible) {
                if enabled, player.stemUnavailableReason == nil, let vocals {
                    VocalSlider(player: player, stem: vocals, startsAtOnce: $startsWhenReady)
                } else if !enabled || player.stemModel == nil {
                    Button { Task { await setUp() } } label: {
                        KaraokeGlyph()
                            .frame(width: NowPlaying.buttonDiameter, height: NowPlaying.buttonDiameter)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .nowPlayingGlass(in: Circle())
                    .help("Karaoke")
                    .accessibilityLabel("Turn on karaoke")
                    // Fetch the download list early, so the prompt opens with its Download button.
                    .task { await Self.loadManifest() }
                }
            }
        }
        .sheet(isPresented: $offersDownload) {
            KaraokeDownloadPrompt {
                Task { await enable() }
            } declined: {
                visibility = .never
            }
        }
    }

    private func setUp() async {
        if StemPreferences.resolve(in: await StemPreferences.scan())?.isUsable == true {
            await enable()
        } else {
            await Self.loadManifest()
            offersDownload = true
        }
    }

    /// Loads the model list once, or waits for a load already under way.
    private static func loadManifest() async {
        let store = ModelPackStore.shared
        while store.isLoadingManifest, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if store.manifest.isEmpty, !Task.isCancelled { await store.refreshManifest() }
    }

    /// Turns stems on and hands the model to the player now; the settings observer only reloads on setting changes.
    private func enable() async {
        startsWhenReady = true
        enabled = true
        await StemPreferences.apply(to: player)
    }
}

struct KaraokeGlyph: View {
    #if os(macOS)
    var size: CGFloat = 15
    #else
    var size: CGFloat = 18
    #endif

    var body: some View {
        Image(systemName: "music.mic")
            .font(.system(size: size, weight: .medium))
            .overlay(alignment: .topLeading) {
                Image(systemName: "sparkle").font(.system(size: size * 0.36)).offset(x: -1)
            }
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "sparkle").font(.system(size: size * 0.45)).offset(x: 2, y: -2)
            }
    }
}

struct KaraokeProgressBar: View {
    let fraction: Double
    let caption: String?

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(.tint).frame(width: proxy.size.width * min(max(fraction, 0), 1))
                }
            }
            .frame(height: 6)
            if let caption {
                Text(caption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption ?? "Progress")
        .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}

/// Downloads and compiles the separation model before reporting installed so karaoke starts quickly once this closes.
struct KaraokeDownloadPrompt: View {
    enum Purpose {
        case karaoke
        /// Exporting stems: no lyrics step, and the caller replaces the prompt once finished.
        case export
    }

    var purpose = Purpose.karaoke
    let finished: () -> Void
    let declined: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var store = ModelPackStore.shared
    @State private var requested = false
    /// The model is ready; the last step offers online lyrics before karaoke starts.
    @State private var offersLyrics = false
    @AppStorage(LyricsSettingsSection.key) private var fetchesLyrics = false
    /// Download fills the first half; installing/compiling (no progress) creep to the end over the expected compile.
    @State private var progress: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let expectedPreparation: TimeInterval = 30

    private var pack: ModelPack? {
        store.manifest.first { $0.isStemSeparation && $0.isCompatible }
    }

    private var state: ModelPackStore.PackState { pack.map(store.state(of:)) ?? .idle }

    /// Installed and prepared; the full bar stays until the prompt moves on, avoiding a one-frame flash
    /// before `onChange`.
    private var completed: Bool {
        guard requested, state == .idle, let pack else { return false }
        return store.isInstalled(pack)
    }

    var body: some View {
        Group {
            if offersLyrics { lyricsStep } else { downloadStep }
        }
        .padding(24)
        #if os(macOS)
        .frame(width: 360)
        #else
        .presentationDetents([.medium])
        #endif
        .interactiveDismissDisabled(requested)
        .task { if store.manifest.isEmpty { await store.refreshManifest() } }
        .onChange(of: state) { old, new in
            advanceProgress(from: old, to: new)
            finishIfInstalled()
        }
    }

    private var lyricsStep: some View {
        VStack(spacing: 14) {
            Image(systemName: "quote.bubble")
                .font(.system(size: 36, weight: .medium))
                .foregroundStyle(.tint)
                .padding(.bottom, 4)
            Text("Sing Along with Lyrics").font(.title2.bold()).multilineTextAlignment(.center)
            Text("VidCore can look up synchronised lyrics online when a song has none of its own. It sends only the song’s title, artist, album and duration to LRCLIB.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Not Now") { finish() }
                    .buttonStyle(.bordered)
                Button("Fetch Lyrics") {
                    fetchesLyrics = true
                    finish()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .tint(Color.accentColor)
            .padding(.top, 8)
        }
        .transition(.opacity)
    }

    private var downloadStep: some View {
        VStack(spacing: 14) {
            KaraokeGlyph(size: 36)
                .foregroundStyle(.tint)
                .padding(.bottom, 4)
            Text(purpose == .export ? "Separation Model Needed" : "Karaoke").font(.title2.bold())
            Text(purpose == .export
                ? "VidCore separates vocals from the music on this device, using a model that’s downloaded once. Karaoke uses the same model."
                : "Turn down the vocals in any song and sing along. VidCore separates them on this device as the song plays, using a model that’s downloaded once.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            status.frame(minHeight: 36)
            buttons
        }
        .transition(.opacity)
    }

    @ViewBuilder
    private var status: some View {
        if requested {
            switch state {
            case .downloading:
                KaraokeProgressBar(fraction: progress, caption: "Downloading…")
            case .installing, .preparing:
                // The same bar as the download, so it carries on from halfway.
                KaraokeProgressBar(fraction: progress, caption: "Preparing model…")
            case .failed(let message):
                Text(message).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center)
            case .idle:
                if completed { KaraokeProgressBar(fraction: 1, caption: "Preparing model…") }
            }
        } else if pack == nil {
            if store.isLoadingManifest {
                ProgressView().controlSize(.small)
            } else {
                Text("The model couldn’t be found. Check your internet connection and try again.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        let busy: Bool = switch state {
        case .downloading, .installing, .preparing: requested
        default: completed
        }
        HStack {
            if busy {
                // Installing and compiling can't be cancelled, so the button leaves after the download.
                if case .downloading = state {
                    Button("Cancel") {
                        if let pack { store.cancel(pack) }
                        requested = false
                    }
                    .buttonStyle(.bordered)
                } else {
                    // Keeps the sheet's height while the button is gone.
                    Button("Cancel") {}.buttonStyle(.bordered).hidden().accessibilityHidden(true)
                }
            } else {
                Button("Not Now") {
                    dismiss()
                    declined()
                }
                .buttonStyle(.bordered)
                if let pack {
                    let size = ByteCountFormatter.string(fromByteCount: pack.size, countStyle: .file)
                    Button(state == .idle ? "Download (\(size))" : "Try Again") {
                        requested = true
                        store.install(pack)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else if !store.isLoadingManifest {
                    Button("Try Again") { Task { await store.refreshManifest() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .controlSize(.large)
        .tint(Color.accentColor)
    }

    private func advanceProgress(from old: ModelPackStore.PackState, to new: ModelPackStore.PackState) {
        switch new {
        case .downloading(let fraction):
            withAnimation(reduceMotion ? nil : .linear(duration: 0.2)) { progress = fraction / 2 }
        case .installing, .preparing:
            if case .downloading = old {
                progress = 0.5
                withAnimation(reduceMotion ? nil : .timingCurve(0.2, 0.6, 0.4, 1, duration: Self.expectedPreparation)) {
                    progress = 0.97
                }
            }
        case .idle:
            if requested, let pack, store.isInstalled(pack) { progress = 1 }
            else { progress = 0 }
        case .failed:
            progress = 0
        }
    }

    private func finishIfInstalled() {
        guard requested, !offersLyrics, state == .idle, let pack, store.isInstalled(pack) else { return }
        if fetchesLyrics || purpose == .export {
            finish()
        } else {
            withAnimation(.smooth(duration: 0.3)) { offersLyrics = true }
        }
    }

    private func finish() {
        if purpose == .karaoke { dismiss() }
        finished()
    }
}

/// Approximate progress shared by button ring and panel bar: before separator reports (3%), loading (~30 s
/// first compile, 3–95%), first chunk (95–100%).
private struct KaraokeLoadingProgress<Content: View>: View {
    let phase: StemSeparationProgress.Phase?
    let reduceMotion: Bool
    @ViewBuilder let content: (Double) -> Content
    @State private var shown: Double = 0

    private static var expectedLoad: TimeInterval { 30 }

    private var target: Double {
        switch phase {
        case nil: 0.03
        case .loading: 0.95
        case .separating: 0.99
        case .running: 1
        }
    }

    private func move() {
        guard !reduceMotion else { shown = target; return }
        // Loading creeps towards 95% over the expected compile; every other step is a short glide.
        let animation: Animation = phase == .loading
            ? .timingCurve(0.2, 0.6, 0.4, 1, duration: Self.expectedLoad * (0.95 - shown) / 0.92)
            : .easeInOut(duration: 0.35)
        withAnimation(animation) { shown = target }
    }

    var body: some View {
        content(shown)
            .onAppear(perform: move)
            .onChange(of: phase) { move() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Preparing karaoke")
            .accessibilityValue(shown.formatted(.percent.precision(.fractionLength(0))))
    }
}

struct KaraokeLoadingRing: View {
    let phase: StemSeparationProgress.Phase?
    let reduceMotion: Bool

    var body: some View {
        KaraokeLoadingProgress(phase: phase, reduceMotion: reduceMotion) { shown in
            ZStack {
                Circle().stroke(.white.opacity(0.25), lineWidth: 2.5)
                Circle().trim(from: 0, to: shown)
                    .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 22, height: 22)
        }
    }
}
