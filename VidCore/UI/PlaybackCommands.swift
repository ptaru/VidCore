import SwiftUI
import VidCoreEngine

/// QuickTime-style menu layout; songs omit picture-only items and use lyrics in place of subtitles.
struct PlaybackCommands: Commands {
    private static let playbackRates = PlaybackSpeed.all

    private var viewModel: PlayerViewModel? { PlayerWindows.shared.activeViewModel }
    @AppStorage(BitstreamAudioOutput.preferenceKey) private var bitstreamToReceiver = false
    @SkipSeconds(.back, for: .video) private var videoSkipBack
    @SkipSeconds(.forward, for: .video) private var videoSkipForward
    @SkipSeconds(.back, for: .music) private var musicSkipBack
    @SkipSeconds(.forward, for: .music) private var musicSkipForward
    private var isMusic: Bool { viewModel?.isAudioOnly == true }
    private var skipBack: Int { isMusic ? musicSkipBack : videoSkipBack }
    private var skipForward: Int { isMusic ? musicSkipForward : videoSkipForward }
    private let outputDevices = AudioOutputDevices.shared

    private var defaultDeviceTitle: String {
        guard outputDevices.selectedUID == nil,
            let active = outputDevices.devices.first(where: { $0.id == outputDevices.activeUID })
        else { return "System Default" }
        return "System Default (\(active.name))"
    }

    var body: some Commands {
        fileCommands
        editCommands
        viewCommands
        windowCommands
        playbackMenu
    }

    // MARK: - File

    private var fileCommands: some Commands {
        CommandGroup(after: .importExport) {
            if isMusic {
                Button("Open Lyrics File…") { viewModel?.lyrics.picking = true }
                    .disabled(!canTogglePlayback)

                Divider()

                if let viewModel {
                    Menu("Export As") {
                        StemExportButtons(model: viewModel)
                    }
                    .disabled(!canTogglePlayback)
                }
            } else {
                Button("Add Audio File…") {
                    Task { await viewModel?.openExternalAudioFiles() }
                }
                .disabled(!canTogglePlayback)

                if let viewModel {
                    ExternalSubtitleCommands(viewModel: viewModel)
                }

                Divider()

                Button("Save…") { viewModel?.save(window: NSApp.mainWindow) }
                    .keyboardShortcut("s")
                    .disabled(viewModel?.canSave != true || viewModel?.isTrimming == true)

                Menu("Export As") {
                    Button("Video…") { viewModel?.beginExport() }
                        .keyboardShortcut("e")
                        .disabled(!(viewModel?.canExport ?? false))

                    Divider()

                    Button("Screenshot…") {
                        Task { await viewModel?.saveScreenshot() }
                    }
                    .keyboardShortcut("s", modifiers: [.shift, .command])
                    .disabled(!hasFrame)

                    Button("Copy Screenshot") {
                        Task { await viewModel?.copyScreenshot() }
                    }
                    .keyboardShortcut("c", modifiers: [.option, .command])
                    .disabled(!hasFrame)

                    if let viewModel {
                        Divider()
                        Toggle("Include Subtitles in Screenshots", isOn: Binding(
                            get: { viewModel.includeSubtitlesInScreenshots },
                            set: { viewModel.includeSubtitlesInScreenshots = $0 }
                        ))
                    }
                }
            }
        }
    }

    // MARK: - Edit

    private var editCommands: some Commands {
        CommandGroup(after: .textEditing) {
            if !isMusic {
                Divider()

                Button("Find in Subtitles…") {
                    viewModel?.openSubtitleSearch()
                }
                .keyboardShortcut("f")
                .disabled(!canTogglePlayback)

                Button("Find Next") {
                    viewModel?.findNextSubtitleMatch()
                }
                .keyboardShortcut("g")
                .disabled(viewModel?.subtitleSearch.matches.isEmpty != false)

                Button("Find Previous") {
                    viewModel?.findPreviousSubtitleMatch()
                }
                .keyboardShortcut("g", modifiers: [.shift, .command])
                .disabled(viewModel?.subtitleSearch.matches.isEmpty != false)

                Divider()

                Button("Rotate Left") {
                    viewModel?.rotateCounterclockwise()
                }
                .disabled(!canTogglePlayback)

                Button("Rotate Right") {
                    viewModel?.rotateClockwise()
                }
                .disabled(!canTogglePlayback)

                Button("Flip Horizontal") {
                    viewModel?.toggleFlipHorizontal()
                }
                .disabled(!canTogglePlayback)

                Button("Flip Vertical") {
                    viewModel?.toggleFlipVertical()
                }
                .disabled(!canTogglePlayback)

                Button("Reset Video Geometry") {
                    viewModel?.resetVideoGeometry()
                }
                .disabled(!canTogglePlayback || viewModel?.geometryOverrides.isIdentity != false)

                Divider()

                Button("Trim…", systemImage: "timeline.selection") { viewModel?.beginTrim() }
                    .keyboardShortcut("t")
                    .disabled(viewModel?.canBeginTrim != true)

                Button("Remove Trim") { viewModel?.revertTrim() }
                    .disabled(viewModel?.editRange == nil || viewModel?.isTrimming == true)
            }
        }
    }

    // MARK: - View

    private var viewCommands: some Commands {
        CommandGroup(after: .toolbar) {
            if !isMusic {
                Button(viewModel?.pictureInPicture.isActive == true ? "Exit Picture in Picture" : "Enter Picture in Picture") {
                    viewModel?.pictureInPicture.toggle()
                }
                .disabled(viewModel?.pictureInPicture.canToggle != true)

                Divider()

                Menu("Aspect Ratio") {
                    if let viewModel {
                        Picker("Aspect Ratio", selection: Binding(
                            get: { viewModel.geometryOverrides.aspectRatio },
                            set: { ratio in
                                var next = viewModel.geometryOverrides
                                next.aspectRatio = ratio
                                viewModel.geometryOverrides = next
                            }
                        )) {
                            ForEach(AspectRatioOverride.allCases, id: \.self) { ratio in
                                Text(ratio.label).tag(ratio)
                            }
                        }
                        .pickerStyle(.inline)
                    }
                }
                .disabled(!canTogglePlayback)

                Button("Video Adjustments…") {
                    viewModel?.showVideoAdjustments()
                }
                .disabled(!hasFrame)
            }

            Button(PlayerWindows.shared.activeContext?.activeSidebar == .tracks ? "Hide Tracks" : "Show Tracks") {
                PlayerWindows.shared.activeContext?.toggleSidebar(.tracks)
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(!canTogglePlayback)

            Divider()

            Menu("Playback Speed") {
                playbackSpeedItems
            }
            .disabled(!canTogglePlayback)

            if let viewModel, viewModel.player.videoTracks.count > 1 {
                Menu("Video") {
                    Picker("Video Track", selection: Binding(
                        get: { viewModel.player.selectedVideoTrackIndex },
                        set: { index in Task { await viewModel.player.selectVideoTrack(at: index) } }
                    )) {
                        ForEach(Array(viewModel.player.videoTracks.enumerated()), id: \.element.id) { index, track in
                            Text("\(index + 1). \(track.displayName)").tag(index)
                        }
                    }
                    .pickerStyle(.inline)
                    .disabled(!canTogglePlayback || viewModel.player.isSwitchingVideoTrack)
                }
            }

            Menu("Audio") {
                audioItems
            }

            if isMusic, let viewModel {
                Menu("Lyrics") {
                    LyricsMenuItems(viewModel: viewModel)
                }
                .disabled(!canTogglePlayback)
            } else {
                Menu("Subtitles") {
                    subtitleItems
                }
            }

            Divider()

            // Audiobooks have chapters; most songs don't.
            if !isMusic || hasChapters {
                Button("Next Chapter") {
                    Task {
                        if let viewModel, let chapter = viewModel.nextChapter {
                            await viewModel.seek(to: chapter)
                        }
                    }
                }
                .keyboardShortcut(.rightArrow, modifiers: [.option, .command])
                .disabled(!hasChapters)

                Button("Previous Chapter") {
                    Task {
                        if let viewModel, let chapter = viewModel.previousChapter {
                            await viewModel.seek(to: chapter)
                        }
                    }
                }
                .keyboardShortcut(.leftArrow, modifiers: [.option, .command])
                .disabled(!hasChapters)

                Menu("Chapters") {
                    // Reading the playhead while building commands invalidates open menus.
                    if let viewModel {
                        ForEach(Array(viewModel.chapters.enumerated()), id: \.element.id) { index, chapter in
                            Button(chapter.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Chapter \(index + 1)") {
                                Task { await viewModel.seek(to: chapter) }
                            }
                        }
                    }
                }
                .disabled(!hasChapters)

                Divider()
            }

            // Repeat One is the old Loop; ⌥⌘L now cycles Off, All and One.
            PlaylistMenuItems(viewModel: viewModel)

            Divider()

            Menu("Debug") {
                Toggle("Statistics", isOn: Binding(
                    get: { viewModel?.showsDebugInfo == true },
                    set: { viewModel?.showsDebugInfo = $0 }
                ))
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(viewModel == nil)

                Menu("Debug Overlay") {
                    DebugOverlayToggles(sections: Binding(
                        get: { viewModel?.debugOverlaySections ?? [] },
                        set: { viewModel?.debugOverlaySections = $0 }
                    ), isAirPlayActive: viewModel?.airPlay.isActive == true)
                }
                .disabled(viewModel == nil)

                Divider()

                Button(viewModel?.airPlay.isLocalPreviewOpen == true ? "Close AirPlay Preview Window" : "Open AirPlay Preview Window") {
                    viewModel?.airPlay.toggleLocalPreview()
                }
                .disabled(!canTogglePlayback)
            }
        }
    }

    @ViewBuilder private var playbackSpeedItems: some View {
        if let viewModel {
            let rate = viewModel.playbackRate
            let slower = Self.playbackRates.last { $0 < rate }
            let faster = Self.playbackRates.first { $0 > rate }

            Button("Slower") {
                if let slower { viewModel.playbackRate = slower }
            }
            .disabled(slower == nil)

            Button("Faster") {
                if let faster { viewModel.playbackRate = faster }
            }
            .disabled(faster == nil)

            Divider()

            Picker("Speed", selection: Binding(
                get: { viewModel.playbackRate },
                set: { viewModel.playbackRate = $0 }
            )) {
                ForEach(Self.playbackRates, id: \.self) { rate in
                    Text("\(rate, format: .number)×").tag(rate)
                }
            }
            .pickerStyle(.inline)
        }
    }

    @ViewBuilder private var audioItems: some View {
        if let viewModel, !viewModel.audioTracks.isEmpty {
            ForEach(Array(viewModel.audioTracks.enumerated()), id: \.element.id) { index, track in
                Toggle("\(index + 1). \(track.displayName)", isOn: Binding(
                    get: { viewModel.selectedAudioTrackIndex == index },
                    set: { _ in Task { await viewModel.selectAudioTrack(at: index) } }
                ))
            }
        } else {
            Button("No Audio Tracks") {}
                .disabled(true)
        }

        Divider()

        Button(viewModel?.volume == 0 ? "Unmute" : "Mute") {
            viewModel?.toggleMute()
        }
        .disabled(viewModel?.audioTracks.isEmpty != false)

        // Without video there is nothing to synchronise audio with.
        if !isMusic {
            Menu("Audio Delay") {
                if let viewModel {
                    Button("Delay: \(formatPlaybackDelay(viewModel.audioDelay))") {}
                        .disabled(true)
                    Divider()
                    Button("Delay Audio +50 ms") {
                        viewModel.adjustAudioDelay(by: 0.05)
                    }
                    .keyboardShortcut("=", modifiers: [.option, .command])

                    Button("Advance Audio -50 ms") {
                        viewModel.adjustAudioDelay(by: -0.05)
                    }
                    .keyboardShortcut("-", modifiers: [.option, .command])

                    Button("Reset Audio Delay") {
                        viewModel.audioDelay = 0
                    }
                    .keyboardShortcut("0", modifiers: [.option, .command])
                    .disabled(viewModel.audioDelay == 0)
                }
            }
            .disabled(!canTogglePlayback)

            Menu("External Audio Sync") {
                if let viewModel, let offset = viewModel.externalAudioOffset {
                    Button("Offset: \(formatPlaybackDelay(offset))") {}
                        .disabled(true)
                    Divider()
                    Button("Delay External Audio +100 ms") {
                        viewModel.adjustExternalAudioOffset(by: 0.1)
                    }
                    Button("Advance External Audio -100 ms") {
                        viewModel.adjustExternalAudioOffset(by: -0.1)
                    }
                    Button("Delay External Audio +1 s") {
                        viewModel.adjustExternalAudioOffset(by: 1)
                    }
                    Button("Advance External Audio -1 s") {
                        viewModel.adjustExternalAudioOffset(by: -1)
                    }
                    Button("Reset External Audio Offset") {
                        viewModel.externalAudioOffsetBinding.wrappedValue = 0
                    }
                    .disabled(offset == 0)
                }
            }
            .disabled(viewModel?.externalAudioOffset == nil)
        }

        Divider()

        Menu("Output Device") {
            Toggle(defaultDeviceTitle, isOn: Binding(
                get: { outputDevices.selectedUID == nil },
                set: { _ in outputDevices.select(nil) }
            ))
            Divider()
            ForEach(outputDevices.devices) { device in
                Toggle(device.name, isOn: Binding(
                    get: { outputDevices.selectedUID == device.id },
                    set: { _ in outputDevices.select(device.id) }
                ))
            }
            if outputDevices.isSelectionMissing {
                Divider()
                Button("Chosen device unavailable; using the system default") {}
                    .disabled(true)
            }
        }

        // Takes the HDMI device exclusively for AC-3, E-AC-3 and TrueHD; applies from the next file.
        Toggle("Bitstream to Receiver", isOn: $bitstreamToReceiver)
    }

    @ViewBuilder private var subtitleItems: some View {
        Button("Search Subtitles…") {
            viewModel?.openSubtitleSearch()
        }
        .disabled(!canTogglePlayback)

        if let viewModel {
            GenerateSubtitlesButton(player: viewModel.player)
        }

        Divider()

        if let viewModel, !viewModel.player.subtitleTracks.isEmpty {
            Menu("Primary Track") {
                SubtitleTrackChoices(player: viewModel.player) { index in
                    await viewModel.selectSubtitleTrack(at: index)
                }
            }
            Menu("Secondary Track") {
                SubtitleTrackChoices(player: viewModel.player, secondary: true)
            }
            .disabled(!canTogglePlayback)
        } else {
            Button("No Subtitle Tracks") {}
                .disabled(true)
        }

        Divider()

        if let viewModel {
            @Bindable var player = viewModel.player
            let primaryScope = player.subtitleTracks.indices.contains(player.selectedSubtitleTrackIndex)
                ? player.subtitleTracks[player.selectedSubtitleTrackIndex].customizationScope
                : .full
            let secondaryScope = player.subtitleTracks.indices.contains(player.selectedSecondarySubtitleTrackIndex)
                ? player.subtitleTracks[player.selectedSecondarySubtitleTrackIndex].customizationScope
                : .full
            Menu("Appearance") {
                SubtitleAppearanceControls(
                    appearance: $player.subtitleAppearance, inMenu: true, scope: primaryScope
                )
            }
            Menu("Secondary Appearance") {
                SubtitleAppearanceControls(
                    appearance: $player.secondarySubtitleAppearance, defaultPosition: 1, inMenu: true,
                    scope: secondaryScope
                )
            }
        }

        Menu("Primary Subtitle Delay") {
            if let viewModel {
                Button("Delay: \(formatPlaybackDelay(viewModel.subtitleDelay))") {}
                    .disabled(true)
                Divider()
                Button("Delay Subtitles +100 ms") {
                    viewModel.adjustSubtitleDelay(by: 0.1)
                }
                .keyboardShortcut("=", modifiers: [.option, .shift])

                Button("Advance Subtitles -100 ms") {
                    viewModel.adjustSubtitleDelay(by: -0.1)
                }
                .keyboardShortcut("-", modifiers: [.option, .shift])

                Button("Reset Subtitle Delay") {
                    viewModel.subtitleDelay = 0
                }
                .keyboardShortcut("0", modifiers: [.option, .shift])
                .disabled(viewModel.subtitleDelay == 0)
            }
        }
        .disabled(!canTogglePlayback)
    }

    // MARK: - Window

    private var windowCommands: some Commands {
        CommandGroup(after: .windowSize) {
            if !isMusic {
                Divider()

                Button("Half Size") { viewModel?.sizeWindowToVideo(scale: 0.5) }
                    .keyboardShortcut("0")
                    .disabled(!hasFrame)
                Button("Actual Size") { viewModel?.sizeWindowToVideo(scale: 1) }
                    .keyboardShortcut("1")
                    .disabled(!hasFrame)
                Button("Double Size") { viewModel?.sizeWindowToVideo(scale: 2) }
                    .keyboardShortcut("2")
                    .disabled(!hasFrame)
                Button("Fit to Screen") { viewModel?.sizeWindowToVideo(scale: .infinity) }
                    .keyboardShortcut("3")
                    .disabled(!hasFrame)
            }
        }
    }

    // MARK: - Playback

    private var playbackMenu: some Commands {
        CommandMenu("Playback") {
            Button(playbackTitle) {
                viewModel?.togglePlayPause()
            }
            .disabled(!canTogglePlayback)

            Divider()

            Button("Skip Back \(skipBack) Seconds") {
                viewModel?.skip(by: -Double(skipBack))
            }
            .disabled(!canSeek)

            Button("Skip Forward \(skipForward) Seconds") {
                viewModel?.skip(by: Double(skipForward))
            }
            .disabled(!canSeek)

            if !isMusic {
                Divider()

                Button("Step Back One Frame") {
                    Task { await viewModel?.stepFrame(.backward) }
                }
                .disabled(viewModel?.canStepFrame != true)

                Button("Step Forward One Frame") {
                    Task { await viewModel?.stepFrame(.forward) }
                }
                .disabled(viewModel?.canStepFrame != true)

                Divider()

                Menu("Playback Direction") {
                    if let viewModel {
                        let player = viewModel.player
                        Picker("Direction", selection: Binding(
                            get: { player.playbackDirection },
                            set: { direction in Task { await player.setPlaybackDirection(direction) } }
                        )) {
                            Text("Forward").tag(PlaybackDirection.forward)
                            Text("Backward (Video Only)").tag(PlaybackDirection.backward)
                        }
                        .pickerStyle(.inline)
                    }
                }
                .disabled(viewModel?.player.canReversePlayback != true || viewModel?.discMenuActive == true)
            }

            discItems
        }
    }

    @ViewBuilder private var discItems: some View {
        if let viewModel, viewModel.discMenuActive || viewModel.supportsDiscMenu || !viewModel.discTitles.isEmpty {
            Divider()
        }

        if let viewModel, viewModel.discMenuActive || viewModel.supportsDiscMenu {
            let menu = viewModel.discMenu
            if menu.isRunning {
                let state = menu.state
                let isDVD = state?.isDVD ?? false
                // Main entries keep shortcuts even when refused now, so keys always do something visible (a notice).
                Button("Resume Playback") { menu.send(.resume) }
                    .keyboardShortcut("r", modifiers: [.option, .command])
                    .disabled(!isDVD)
                Button(isDVD ? "Go Back" : "Hide Pop-up Menu") { menu.send(.`return`) }
                    .keyboardShortcut("[", modifiers: .command)
                Button(isDVD ? "Title Menu" : "Top Menu") { menu.send(.topMenu) }
                    .keyboardShortcut("m", modifiers: [.option, .command])
                Button(isDVD ? "Root Menu" : "Pop-up Menu") { menu.send(isDVD ? .rootMenu : .popup) }
                    .keyboardShortcut("p", modifiers: [.option, .command])
                if isDVD {
                    Menu("Other Disc Menus") {
                        Button("Chapter Menu") { menu.send(.chapterMenu) }
                            .disabled(!menu.can(.chapterMenu))
                        Button("Audio Menu") { menu.send(.audioMenu) }
                            .disabled(!menu.can(.audioMenu))
                        Button("Subtitle Menu") { menu.send(.subtitleMenu) }
                            .disabled(!menu.can(.subtitleMenu))
                        Button("Angle Menu") { menu.send(.angleMenu) }
                            .disabled(!menu.can(.angleMenu))
                    }
                }
                Button("Restart Disc") { Task { await menu.restart(for: viewModel) } }
            } else {
                Button("Open Disc Menu") { menu.start(for: viewModel) }
                    .keyboardShortcut("m", modifiers: [.option, .command])
            }
        }

        if let viewModel, !viewModel.discTitles.isEmpty {
            Menu(viewModel.discMenu.isRunning ? "Play Title Without Menu" : "Disc Titles") {
                Picker("Title", selection: Binding(
                    get: { viewModel.selectedDiscTitle?.titleName },
                    set: { id in
                        if let id { Task { await viewModel.selectDiscTitle(id) } }
                    }
                )) {
                    ForEach(viewModel.discTitles.filter { $0.angle == 1 }) { title in
                        let duration = Duration.seconds(title.duration).formatted(.time(pattern: .hourMinuteSecond))
                        Text("\(title.id)  (\(duration))").tag(Optional(title.id))
                    }
                }
                .pickerStyle(.inline)
            }
            .disabled(viewModel.isSwitchingDiscTitle || !viewModel.player.canSwitchTracks)
        }

        if let viewModel, let title = viewModel.selectedDiscTitle {
            let angles = viewModel.discTitles.filter { $0.titleName == title.titleName }
            if angles.count > 1 {
                Menu("Disc Angle") {
                    Picker("Angle", selection: Binding(
                        get: { viewModel.selectedTitleID },
                        set: { id in
                            if let id { Task { await viewModel.selectDiscAngle(id) } }
                        }
                    )) {
                        ForEach(angles) { angle in
                            Text("Angle \(angle.angle)").tag(Optional(angle.id))
                        }
                    }
                    .pickerStyle(.inline)
                }
                .disabled(viewModel.isSwitchingDiscTitle || !viewModel.player.canSwitchTracks)
            }
        }
    }

    // MARK: - State

    private var playbackTitle: LocalizedStringKey {
        switch viewModel?.playbackState {
        case .playing: "Pause"
        case .finished: "Replay"
        default: "Play"
        }
    }

    private var hasFrame: Bool {
        canTogglePlayback && viewModel?.player.hasCurrentFrame == true
    }

    private var hasChapters: Bool {
        canSeek && viewModel?.chapters.isEmpty == false
    }

    private var canTogglePlayback: Bool {
        switch viewModel?.playbackState {
        case .ready, .playing, .paused, .finished: true
        default: false
        }
    }

    private var canSeek: Bool {
        guard let viewModel else { return false }
        let duration = viewModel.duration
        return canTogglePlayback && duration.isFinite && duration > 0
    }
}
