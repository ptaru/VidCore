import AppKit
import SwiftUI
import VidCoreEngine

struct PlayerView: View {
    @AppStorage(Preferences.Key.warnAboutUnsavedEdits) private var warnAboutUnsavedEdits = false
    private enum KeySeekDirection: Hashable {
        case backward
        case forward

        var delta: Double {
            self == .backward ? -5 : 5
        }
    }

    private static let controlsDefaultWidth = PlayerControlsMetrics.defaultWidth
    private static let controlsMinWidth: CGFloat = 360
    private static let controlsResizeHandleWidth: CGFloat = 6
    private static let controlsDefaultBottomPadding: CGFloat = 24
    private static let controlsEdgeMargin: CGFloat = 12
    private static let controlsTopClearance: CGFloat = 44
    private static let snapThreshold: CGFloat = 10

    @Bindable var viewModel: PlayerViewModel
    @State private var isHovering = false
    @State private var forceShowControls = false
    @State private var didHideCursor = false
    @State private var hideTask: Task<Void, Never>?
    @State private var isTrackMenuVisible = false
    @State private var isSubtitleAppearanceOpen = false
    @State private var hostWindowNumber: Int?
    @State private var isFullScreen = false
    @State var titlebarHeight: CGFloat = 0
    @State private var isHoveringTitlebar = false
    @State private var isFullScreenTitlebarVisible = false
    @State private var titlebarRecheckToken = 0
    @State private var controlsOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize?
    @State private var isSnappedX = true
    @State private var isSnappedY = true
    @State private var overlaySize: CGSize = .zero
    @State private var controlsSize: CGSize = .zero
    @AppStorage("controlsWidth") private var controlsWidth: Double = PlayerView.controlsDefaultWidth
    @AppStorage(Preferences.Key.doubleClickToFullScreen) private var doubleClickToFullScreen = true
    @AppStorage(Preferences.Key.singleClickToPause) private var singleClickToPause = false
    @State private var isSnappedWidth = true
    @State private var isHoveringControls = false
    @State private var resizeStartWidth: CGFloat?
    @State private var heldSeekDirections: Set<KeySeekDirection> = []
    @State private var heldFrameStepDirections: Set<FrameStepDirection> = []
    @State private var comparisonBeforeBypass: VideoComparisonMode?
    // Internal for PlayerView+Watermark.swift.
    @State var watermarkDragStart: CGPoint?
    @State var watermarkDragCurrent: CGPoint?
    /// The processing whose lag notice was closed; it stays hidden until that or the file changes.
    @State private var dismissedLagProcessing: String?
    @FocusState private var isFocused: Bool

    private var shouldShowControls: Bool {
        if viewModel.isTrimming || viewModel.isWindowDragTarget || viewModel.airPlay.isPresentingRoutePicker { return true }
        if viewModel.discMenuOverlay != nil {
            return forceShowControls || isTrackMenuVisible || isHoveringControls
                || isHoveringTitlebar || isFullScreenTitlebarVisible
        }
        return (isHovering && !viewModel.isPlaying) || forceShowControls || isTrackMenuVisible
            || isHoveringControls || viewModel.isScrubbing || viewModel.isTrackpadScrubbing
            || dragStartOffset != nil
            || isHoveringTitlebar || isFullScreenTitlebarVisible || viewModel.playbackState == .finished
    }

    var body: some View {
        VidPlayer(player: viewModel.player, showsBuiltInControls: viewModel.discMenuOverlay == nil && !viewModel.isTrimming,
                  allowsDebugMenu: true, allowsWindowDragging: true,
                  pictureInPicture: viewModel.pictureInPicture,
                  showsDebugInfo: Bindable(viewModel).showsDebugInfo,
                  debugOverlaySections: Bindable(viewModel).debugOverlaySections,
                  airPlay: viewModel.airPlay,
                  onSingleClick: singleClickToPause ? { viewModel.togglePlayPause() } : nil,
                  onDoubleClick: doubleClickToFullScreen ? { toggleFullScreen() } : nil) {
            ZStack(alignment: .bottom) {
                Color.clear
                    .allowsHitTesting(false)

                // The title bar is transparent, so this backdrop fades with controls (AppKit's blur
                // can't fade). Its height follows the layout rect, so it covers the tab bar when shown.
                if shouldShowControls, !isFullScreen, titlebarHeight > 0 {
                    Rectangle()
                        .fill(.bar)
                        .frame(height: titlebarHeight)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                if let overlay = viewModel.discMenuOverlay {
                    GeometryReader { geometry in
                        let aspect = viewModel.player.effectiveDisplayAspectRatio
                        if aspect.isFinite, aspect > 0, geometry.size.width > 0, geometry.size.height > 0 {
                            let width = min(geometry.size.width, geometry.size.height * aspect)
                            let height = width / aspect
                            Image(decorative: overlay, scale: 1)
                                .resizable()
                                .frame(width: width, height: height)
                                .contentShape(Rectangle())
                                .onContinuousHover(coordinateSpace: .local) { phase in
                                    guard NSApp.isActive, width > 0, height > 0 else { return }
                                    if case .active(let point) = phase {
                                        viewModel.discMenu.hover(CGPoint(x: point.x / width, y: point.y / height))
                                    }
                                }
                                .onTapGesture(coordinateSpace: .local) { point in
                                    guard width > 0, height > 0 else { return }
                                    viewModel.discMenu.click(CGPoint(x: point.x / width, y: point.y / height))
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }

                if case .split(let position) = viewModel.player.pictureAdjustments.comparison {
                    splitCompareOverlay(position: position)
                }
                if viewModel.player.isSelectingWatermarkRegion {
                    watermarkSelectionOverlay
                }
                VStack(spacing: 8) {
                    if let progress = viewModel.player.watermarkEstimationProgress {
                        watermarkProgressNotice(progress)
                            .transition(.opacity)
                    } else if let error = viewModel.player.watermarkError {
                        watermarkErrorNotice(error)
                            .transition(.opacity)
                    }
                    if viewModel.player.pictureAdjustments.comparison == .bypass {
                        Text("Original (Bypassed)")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.regularMaterial, in: Capsule())
                            .allowsHitTesting(false)
                    }
                    if let lag = viewModel.player.processingLag, lag.processing != dismissedLagProcessing {
                        processingLagNotice(lag)
                            .transition(.opacity)
                    }
                    if let notice = viewModel.discMenu.notice {
                        discNotice(notice)
                            .transition(.opacity)
                    }
                    if let message = viewModel.airPlay.errorMessage {
                        playerNotice(
                            symbol: "exclamationmark.triangle.fill", tint: .yellow,
                            title: "AirPlay couldn’t play this video", detail: message,
                            closeHelp: "Dismiss"
                        ) { viewModel.airPlay.dismissNotices() }
                        .transition(.opacity)
                    } else if viewModel.airPlay.isPreparing && !viewModel.airPlay.isActive {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Preparing AirPlay…")
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .playbackControlBackground(in: Capsule())
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }
                }
                .padding(.top, max(titlebarHeight + 8, 16))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .animation(.default, value: viewModel.player.processingLag)
                .animation(.default, value: viewModel.airPlay.errorMessage)
                .animation(.default, value: viewModel.discMenu.notice)
                .animation(.default, value: viewModel.airPlay.isPreparing)
                .animation(.default, value: viewModel.player.watermarkError)
                .animation(.default, value: viewModel.player.watermarkEstimationProgress == nil)

                if viewModel.airPlay.isActive {
                    airPlayOverlay
                }

                if viewModel.isTrimming {
                    PlayerTrimView(viewModel: viewModel, duration: viewModel.duration)
                        .padding([.horizontal, .bottom], Self.controlsEdgeMargin)
                } else if shouldShowControls {
                    PlayerControlsView(
                        viewModel: viewModel,
                        isTrackMenuPresented: $isTrackMenuVisible,
                        isSubtitleAppearanceOpen: $isSubtitleAppearanceOpen
                    )
                    .frame(maxWidth: controlsWidth)
                    .playbackControlBackground(dragGesture: controlsDragGesture, hidden: isSubtitleAppearanceOpen)
                    .overlay(alignment: .leading) { controlsResizeHandle(edge: .leading) }
                    .overlay(alignment: .trailing) { controlsResizeHandle(edge: .trailing) }
                    .animation(.easeInOut(duration: 0.2), value: isSubtitleAppearanceOpen)
                    .onHover { hovering in
                        isHoveringControls = hovering
                        if !hovering, isHovering { showControlsTemporarily() }
                    }
                    .onDisappear { isHoveringControls = false }
                    .onGeometryChange(for: CGSize.self) { proxy in
                        proxy.size
                    } action: { newSize in
                        controlsSize = newSize
                        controlsOffset = clampedControlsOffset(controlsOffset)
                    }
                    .padding(.horizontal, Self.controlsEdgeMargin)
                    .padding(.bottom, Self.controlsDefaultBottomPadding)
                    .offset(controlsOffset)
                    .transition(.opacity)
                }
            }
            .timelinePreviewOverlay(viewModel: viewModel, hidden: isSubtitleAppearanceOpen)
            .coordinateSpace(name: "playerControlsOverlay")
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                overlaySize = newSize
                controlsOffset = clampedControlsOffset(controlsOffset)
            }
            .animation(.easeInOut(duration: 0.2), value: shouldShowControls)
        }
        .background {
            TitlebarHeightReader(height: $titlebarHeight)
        }
        .background {
            TrackpadScrubMonitor { event, isOverPlayer in
                viewModel.handleTrackpadScroll(event, isOverPlayer: isOverPlayer)
            }
        }
        .background {
            TitlebarVisibilityFader(
                isVisible: shouldShowControls,
                recheckToken: titlebarRecheckToken,
                onWindowChange: { windowNumber in
                    hostWindowNumber = windowNumber
                    if let windowNumber,
                       let window = NSApp.windows.first(where: { $0.windowNumber == windowNumber }) {
                        viewModel.updateDisplayCalibration(for: window.screen)
                        syncDisplayRefreshRate(for: window.screen)
                    } else {
                        syncDisplayRefreshRate(for: nil)
                    }
                },
                onFullScreenChange: { fullScreen in
                    isFullScreen = fullScreen
                },
                onTitlebarHoverChange: { hovering in
                    isHoveringTitlebar = hovering
                    if hovering {
                        restoreCursor()
                    }
                },
                onFullScreenTitlebarVisibilityChange: { visible in
                    isFullScreenTitlebarVisible = visible
                }
            )
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onAppear {
            isFocused = true
        }
        .sheet(isPresented: Binding(
            get: { viewModel.exportController != nil },
            set: { if !$0 { viewModel.exportController = nil } }
        )) {
            if let controller = viewModel.exportController { ExportSheet(controller: controller) }
        }
        .onChange(of: viewModel.isTrimming) { _, trimming in
            if trimming { restoreCursor() }
        }
        .onChange(of: viewModel.selectedPlaylistID) { _, _ in
            viewModel.discardEditHistory()
        }
        .onChange(of: viewModel.discMenuActive) { _, active in
            if active { viewModel.endTrim(applying: nil) }
        }
        .onChange(of: viewModel.isEdited, initial: true) { _, _ in
            syncEditedState()
        }
        .onChange(of: warnAboutUnsavedEdits) { _, _ in
            syncEditedState()
        }
        .onChange(of: hostWindowNumber) { _, _ in
            syncEditedState()
            viewModel.undoManager = hostWindow?.undoManager
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { note in
            guard let window = note.object as? NSWindow,
                  window.windowNumber == hostWindowNumber else { return }
            viewModel.updateDisplayCalibration(for: window.screen)
            syncDisplayRefreshRate(for: window.screen)
        }
        .onChange(of: viewModel.isPlaying) { _, _ in
            syncDisplayRefreshRate(for: currentHostScreen)
        }
        .onChange(of: viewModel.player.sourceURL) { _, _ in dismissedLagProcessing = nil }
        .onChange(of: viewModel.player.pictureAdjustments.processing.matchDisplayRefreshRate) { _, _ in
            syncDisplayRefreshRate(for: currentHostScreen)
        }
        .onChange(of: viewModel.player.videoInfo?.frameRate) { _, _ in
            syncDisplayRefreshRate(for: currentHostScreen)
        }
        .onDisappear {
            syncDisplayRefreshRate(for: nil)
        }
        .onKeyPress(.space) {
            if viewModel.isTrimming { return .ignored }
            if viewModel.discMenuOverlay != nil { return sendDiscKey(.activate) }
            viewModel.togglePlayPause()
            showControlsTemporarily()
            return .handled
        }
        .onKeyPress(.leftArrow, phases: [.down, .repeat, .up]) { press in
            if viewModel.discMenuOverlay != nil {
                if press.phase != .up { viewModel.discMenu.send(.left) }
                return .handled
            }
            return handleArrowKeyPress(press, direction: .backward)
        }
        .onKeyPress(.rightArrow, phases: [.down, .repeat, .up]) { press in
            if viewModel.discMenuOverlay != nil {
                if press.phase != .up { viewModel.discMenu.send(.right) }
                return .handled
            }
            return handleArrowKeyPress(press, direction: .forward)
        }
        .onKeyPress(.upArrow) { sendDiscKey(.up) }
        .onKeyPress(.downArrow) { sendDiscKey(.down) }
        .onKeyPress(.return) { sendDiscKey(.activate) }
        .onKeyPress(.escape) {
            // Escape is the remote's Return: up a DVD menu level, or close a Blu-ray pop-up.
            guard viewModel.discMenu.can(.`return`) else { return .ignored }
            viewModel.discMenu.send(.`return`)
            return .handled
        }
        .onKeyPress(characters: .decimalDigits, phases: .down) { press in
            // Digits pick numbered menu buttons (⌘-digits stay window sizes).
            guard viewModel.discMenuOverlay != nil, press.modifiers.isEmpty,
                  let digit = Int(press.characters) else { return .ignored }
            viewModel.discMenu.selectButton(number: digit == 0 ? 10 : digit)
            return .handled
        }
        .onKeyPress("m") {
            viewModel.toggleMute()
            showControlsTemporarily()
            return .handled
        }
        .onKeyPress(",", phases: [.down, .repeat, .up]) { press in
            return handleFrameStepKeyPress(press, direction: .backward)
        }
        .onKeyPress(".", phases: [.down, .repeat, .up]) { press in
            return handleFrameStepKeyPress(press, direction: .forward)
        }
        .onKeyPress("\\", phases: [.down, .repeat, .up]) { press in
            switch press.phase {
            case .down:
                if comparisonBeforeBypass == nil {
                    comparisonBeforeBypass = viewModel.player.pictureAdjustments.comparison
                    viewModel.player.pictureAdjustments.comparison = .bypass
                }
            case .repeat:
                break
            case .up:
                if let previous = comparisonBeforeBypass {
                    comparisonBeforeBypass = nil
                    viewModel.player.pictureAdjustments.comparison = previous
                }
            default:
                break
            }
            return .handled
        }
        .onContinuousHover { phase in
            switch phase {
            case .active:
                guard NSApp.isActive else { return }
                isHovering = true
                if isFullScreenTitlebarVisible {
                    titlebarRecheckToken &+= 1
                }
                showControlsTemporarily()
            case .ended:
                stopTrackingPointer()
            }
        }
        .onChange(of: viewModel.isPlaying) { _, _ in
            showControlsTemporarily()
        }
        .onChange(of: viewModel.player.isSelectingWatermarkRegion) { _, selecting in
            // The video popover can cover most of a small window: get it out of the way to draw.
            if selecting { isTrackMenuVisible = false }
        }
        .onChange(of: isTrackMenuVisible) { _, _ in
            showControlsTemporarily()
        }
        .onChange(of: viewModel.airPlay.isPresentingRoutePicker) { _, _ in
            showControlsTemporarily()
        }
        .onChange(of: viewModel.isScrubbing) { _, _ in
            showControlsTemporarily()
        }
        .onChange(of: viewModel.isTrackpadScrubbing) { _, _ in
            showControlsTemporarily()
        }
        .onChange(of: shouldShowControls) { _, visible in
            if visible {
                restoreCursor()
            } else {
                hideCursorIfNeeded()
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused {
                cancelKeySeekIfNeeded()
                cancelFrameStepIfNeeded()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            isHoveringTitlebar = false
            stopTrackingPointer()
            cancelKeySeekIfNeeded()
            cancelFrameStepIfNeeded()
            viewModel.cancelTrackpadScrub()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            isHoveringTitlebar = false
            stopTrackingPointer()
            cancelKeySeekIfNeeded()
            cancelFrameStepIfNeeded()
            viewModel.cancelTrackpadScrub()
        }
        .onDisappear {
            cancelKeySeekIfNeeded()
            cancelFrameStepIfNeeded()
            viewModel.cancelTrackpadScrub()
            hideTask?.cancel()
            restoreCursor()
        }
    }

    /// The title keeps the file's name; an edit only adds “Edited” and the close-button dot.
    private func syncEditedState() {
        guard let window = hostWindow else { return }
        window.isDocumentEdited = viewModel.warnsAboutEdits
        let name = viewModel.url.lastPathComponent
        window.title = viewModel.warnsAboutEdits ? "\(name) — Edited" : name
    }

    private var hostWindow: NSWindow? {
        hostWindowNumber.flatMap { number in NSApp.windows.first { $0.windowNumber == number } }
    }

    private var currentHostScreen: NSScreen? {
        guard let hostWindowNumber else { return nil }
        return NSApp.windows.first(where: { $0.windowNumber == hostWindowNumber })?.screen
    }

    private func syncDisplayRefreshRate(for screen: NSScreen?) {
        let enabled = viewModel.isPlaying
            && viewModel.player.pictureAdjustments.processing.matchDisplayRefreshRate
        DisplayRefreshRateMatcher.shared.update(
            for: ObjectIdentifier(viewModel), frameRate: enabled ? viewModel.player.videoInfo?.frameRate : nil,
            on: screen)
    }

    private func processingLagNotice(_ lag: ProcessingLag) -> some View {
        playerNotice(
            symbol: "exclamationmark.triangle.fill", tint: .yellow,
            title: "Video processing isn't keeping up",
            detail: "\(lag.dropPercent)% of frames dropped · \(lag.processing)",
            detailLines: 1,
            closeHelp: "Hide until the processing changes"
        ) {
            dismissedLagProcessing = lag.processing
        }
    }

    @ViewBuilder
    private func discNotice(_ notice: DiscNotice) -> some View {
        switch notice.kind {
        case .refused:
            playerNotice(
                symbol: "nosign", tint: .secondary, title: notice.title, detail: notice.detail,
                closeHelp: "Dismiss"
            ) { viewModel.discMenu.dismissNotice() }
        case .continueTitle(let id, _):
            playerNotice(
                symbol: "clock.arrow.circlepath", tint: .accentColor, title: notice.title,
                detail: notice.detail, action: ("Continue", {
                    viewModel.discMenu.dismissNotice()
                    // Plays the title on its own, from the saved position.
                    Task { await viewModel.selectDiscTitle(id) }
                }),
                closeHelp: "Stay in the disc menu"
            ) { viewModel.discMenu.dismissNotice() }
        case .failure:
            playerNotice(
                symbol: "exclamationmark.triangle.fill", tint: .yellow, title: notice.title,
                detail: notice.detail, action: ("Restart Disc", {
                    viewModel.discMenu.dismissNotice()
                    Task { await viewModel.discMenu.restart(for: viewModel) }
                }),
                closeHelp: "Dismiss"
            ) { viewModel.discMenu.dismissNotice() }
        }
    }

    private func playerNotice(
        symbol: String, tint: Color, title: String, detail: String?, detailLines: Int = 2,
        progress: Double? = nil, action: (title: String, perform: () -> Void)? = nil,
        closeHelp: String, close: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.semibold))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(detailLines)
                        .truncationMode(.middle)
                }
                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(width: 260)
                        .padding(.top, 3)
                }
            }
            if let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
            }
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help(closeHelp)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .playbackControlBackground(in: Capsule())
        .frame(maxWidth: 420)
    }

    private func splitCompareOverlay(position: Double) -> some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let x = width * min(max(position, 0), 1)
            // Keep the divider, labels and handle below the title bar.
            let top = titlebarHeight
            let height = max(geometry.size.height - top, 1)
            let labelY = top + 12 + 8

            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(.white.opacity(0.85))
                    .frame(width: 1.5, height: height)
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .position(x: x, y: top + height / 2)
                    .allowsHitTesting(false)

                // Each label sits beside the divider on its own side, hidden when that side is too narrow.
                compareLabel("Original")
                    .frame(width: max(x - 8, 0), alignment: .trailing)
                    .opacity(x > 90 ? 1 : 0)
                    .position(x: max(x - 8, 0) / 2, y: labelY)
                    .allowsHitTesting(false)
                compareLabel("Processed")
                    .frame(width: max(width - x - 8, 0), alignment: .leading)
                    .opacity(width - x > 100 ? 1 : 0)
                    .position(x: x + 8 + max(width - x - 8, 0) / 2, y: labelY)
                    .allowsHitTesting(false)

                Image(systemName: "arrow.left.and.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.4), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 4)
                    .contentShape(Rectangle().inset(by: -12))
                    .position(x: x, y: top + height / 2)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("splitCompareSpace"))
                            .onChanged { value in
                                let next = min(max(value.location.x / width, 0.02), 0.98)
                                viewModel.player.pictureAdjustments.comparison = .split(next)
                            }
                    )
            }
            .coordinateSpace(name: "splitCompareSpace")
        }
    }

    private func compareLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
    }

    private func sendDiscKey(_ action: HDMVMenuAction) -> KeyPress.Result {
        guard viewModel.discMenuOverlay != nil else { return .ignored }
        viewModel.discMenu.send(action)
        return .handled
    }

    private func handleArrowKeyPress(
        _ press: KeyPress, direction: KeySeekDirection
    ) -> KeyPress.Result {
        switch press.phase {
        case .down, .repeat:
            guard press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
                return .ignored
            }
            heldSeekDirections.insert(direction)
            viewModel.stepKeySeek(by: direction.delta)
            showControlsTemporarily()
            return .handled
        case .up:
            guard heldSeekDirections.remove(direction) != nil else { return .ignored }
            if heldSeekDirections.isEmpty {
                viewModel.endKeySeek()
            }
            return .handled
        default:
            return .ignored
        }
    }

    private func cancelKeySeekIfNeeded() {
        guard !heldSeekDirections.isEmpty else { return }
        heldSeekDirections.removeAll()
        viewModel.endKeySeek()
    }

    private func handleFrameStepKeyPress(
        _ press: KeyPress, direction: FrameStepDirection
    ) -> KeyPress.Result {
        switch press.phase {
        case .down, .repeat:
            guard press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
                return .ignored
            }
            heldFrameStepDirections.insert(direction)
            viewModel.stepKeyFrame(direction)
            showControlsTemporarily()
            return .handled
        case .up:
            guard heldFrameStepDirections.remove(direction) != nil else { return .ignored }
            if heldFrameStepDirections.isEmpty {
                viewModel.endKeyFrameStep()
            }
            return .handled
        default:
            return .ignored
        }
    }

    private func cancelFrameStepIfNeeded() {
        guard !heldFrameStepDirections.isEmpty else { return }
        heldFrameStepDirections.removeAll()
        viewModel.endKeyFrameStep()
    }

    private var controlsDragGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("playerControlsOverlay"))
            .onChanged { value in
                if dragStartOffset == nil {
                    guard hypot(value.translation.width, value.translation.height) >= 3 else {
                        return
                    }
                    dragStartOffset = controlsOffset
                }
                guard let start = dragStartOffset else { return }

                let raw = CGSize(
                    width: start.width + value.translation.width,
                    height: start.height + value.translation.height
                )
                let clamped = clampedControlsOffset(raw)

                let nowSnappedX = abs(clamped.width) <= Self.snapThreshold
                let nowSnappedY = abs(clamped.height) <= Self.snapThreshold
                let snapped = CGSize(
                    width: nowSnappedX ? 0 : clamped.width,
                    height: nowSnappedY ? 0 : clamped.height
                )

                if (nowSnappedX && !isSnappedX) || (nowSnappedY && !isSnappedY) {
                    NSHapticFeedbackManager.defaultPerformer.perform(
                        .alignment, performanceTime: .now
                    )
                }
                isSnappedX = nowSnappedX
                isSnappedY = nowSnappedY
                controlsOffset = snapped
            }
            .onEnded { _ in
                if dragStartOffset != nil {
                    dragStartOffset = nil
                    showControlsTemporarily()
                }
            }
    }

    /// Invisible edge strip; dragging resizes the bar symmetrically around its centre.
    private func controlsResizeHandle(edge: HorizontalEdge) -> some View {
        Color.clear
            .frame(width: Self.controlsResizeHandleWidth)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .modifier(HorizontalResizePointer(edge: edge))
            .highPriorityGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("playerControlsOverlay"))
                    .onChanged { value in
                        if resizeStartWidth == nil {
                            resizeStartWidth = min(controlsWidth, controlsSize.width)
                            isSnappedWidth = abs(resizeStartWidth! - Self.controlsDefaultWidth) <= Self.snapThreshold
                        }
                        let start = resizeStartWidth!
                        let outward = edge == .leading ? -value.translation.width : value.translation.width
                        let maxWidth = max(
                            Self.controlsMinWidth,
                            overlaySize.width - 2 * Self.controlsEdgeMargin
                        )
                        let width = min(max(start + 2 * outward, Self.controlsMinWidth), maxWidth)
                        let nowSnapped = abs(width - Self.controlsDefaultWidth) <= Self.snapThreshold
                            && Self.controlsDefaultWidth <= maxWidth
                        if nowSnapped && !isSnappedWidth {
                            NSHapticFeedbackManager.defaultPerformer.perform(
                                .alignment, performanceTime: .now
                            )
                        }
                        isSnappedWidth = nowSnapped
                        controlsWidth = nowSnapped ? Self.controlsDefaultWidth : width
                        showControlsTemporarily()
                    }
                    .onEnded { _ in
                        resizeStartWidth = nil
                        showControlsTemporarily()
                    }
            )
            .onTapGesture(count: 2) {
                controlsWidth = Self.controlsDefaultWidth
            }
    }

    private func clampedControlsOffset(_ offset: CGSize) -> CGSize {
        guard overlaySize.width > 0, overlaySize.height > 0,
            controlsSize.width > 0, controlsSize.height > 0
        else { return offset }

        let maxAbsX = max(0, (overlaySize.width - controlsSize.width) / 2 - Self.controlsEdgeMargin)
        let maxY = Self.controlsDefaultBottomPadding - Self.controlsEdgeMargin
        let minY = -max(
            0,
            overlaySize.height - Self.controlsDefaultBottomPadding - controlsSize.height
                - Self.controlsTopClearance
        )
        return CGSize(
            width: min(max(offset.width, -maxAbsX), maxAbsX),
            height: min(max(offset.height, minY), maxY)
        )
    }

    private var isPointerInWindowTitlebar: Bool {
        guard NSApp.isActive, let hostWindowNumber,
            let window = NSApp.window(withWindowNumber: hostWindowNumber),
            !window.styleMask.contains(.fullScreen),
            NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
                == window.windowNumber,
            let titlebar = window.standardWindowButton(.closeButton)?.superview?.superview
        else { return false }
        let location = titlebar.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return titlebar.bounds.contains(location)
    }

    private func toggleFullScreen() {
        guard let hostWindowNumber,
            let window = NSApp.window(withWindowNumber: hostWindowNumber)
        else {
            NSApp.keyWindow?.toggleFullScreen(nil)
            return
        }
        window.toggleFullScreen(nil)
    }

    private func stopTrackingPointer() {
        let wasVisible = shouldShowControls
        isHovering = false
        isHoveringControls = false
        restoreCursor()
        hideTask?.cancel()
        if isHoveringTitlebar || isPointerInWindowTitlebar {
            isHoveringTitlebar = true
            forceShowControls = false
            return
        }
        guard isFullScreen, wasVisible else {
            forceShowControls = false
            return
        }
        forceShowControls = true
        hideTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled {
                withAnimation(.easeInOut(duration: 0.2)) {
                    forceShowControls = false
                }
            }
        }
    }

    private var airPlayOverlay: some View {
        VStack(spacing: 12) {
            Image(systemName: "airplayvideo")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("Streaming via AirPlay")
                .font(.headline)
            Button("Disconnect") {
                viewModel.airPlay.disconnect()
            }
            .buttonStyle(.bordered)
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func hideCursorIfNeeded() {
        guard isHovering, viewModel.isPlaying, NSApp.isActive,
            let keyWindow = NSApp.keyWindow,
            NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
                == keyWindow.windowNumber
        else { return }

        NSCursor.setHiddenUntilMouseMoves(true)
        didHideCursor = true
    }

    private func restoreCursor() {
        guard didHideCursor else { return }
        NSCursor.setHiddenUntilMouseMoves(false)
        didHideCursor = false
    }

    private func showControlsTemporarily() {
        restoreCursor()
        hideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            forceShowControls = true
        }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                if isFullScreenTitlebarVisible {
                    titlebarRecheckToken &+= 1
                }
                withAnimation(.easeInOut(duration: 0.2)) {
                    forceShowControls = false
                }
            }
        }
    }
}
