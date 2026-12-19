import AppKit
import SwiftUI
import VidCoreEngine

public struct VidPlayer<Overlay: View>: View {

    // MARK: - Properties

    private let player: MediaPlayer
    private let overlay: Overlay
    private let showsBuiltInControls: Bool
    private let allowsDebugMenu: Bool
    private let allowsWindowDragging: Bool
    private let pictureInPicture: PlayerPictureInPicture?
    /// Debug panel visibility owned by the caller, such as the window's menu command.
    private let externalDebugInfo: Binding<Bool>?
    /// On-video debug overlay sections owned by the caller, such as the window's menu command.
    private let externalDebugOverlaySections: Binding<Set<DebugSection>>?
    private let onSingleClick: (() -> Void)?
    private let onDoubleClick: (() -> Void)?
    private let airPlay: AirPlayController?
    private let isLiveTextSuppressed: Bool
    private let onLiveTextFocusRestore: (() -> Void)?

    @State private var internalDebugInfo: Bool = false
    @State private var internalDebugOverlaySections: Set<DebugSection> = DebugSection.launchOverlaySections()
    @State private var titlebarHeight: CGFloat = 0
    @State private var debugPanel: NSPanel?
    @State private var debugPanelDelegate: DebugPanelDelegate?
    @State private var pendingSingleClickTask: Task<Void, Never>?

    // MARK: - Initializers

    init(
        player: MediaPlayer,
        showsBuiltInControls: Bool = true,
        allowsDebugMenu: Bool,
        allowsWindowDragging: Bool,
        pictureInPicture: PlayerPictureInPicture?,
        showsDebugInfo: Binding<Bool>? = nil,
        debugOverlaySections: Binding<Set<DebugSection>>? = nil,
        airPlay: AirPlayController? = nil,
        isLiveTextSuppressed: Bool = false,
        onLiveTextFocusRestore: (() -> Void)? = nil,
        onSingleClick: (() -> Void)? = nil,
        onDoubleClick: (() -> Void)? = nil,
        @ViewBuilder overlay: () -> Overlay
    ) {
        self.pictureInPicture = pictureInPicture
        self.externalDebugInfo = showsDebugInfo
        self.externalDebugOverlaySections = debugOverlaySections
        self.airPlay = airPlay
        self.isLiveTextSuppressed = isLiveTextSuppressed
        self.onLiveTextFocusRestore = onLiveTextFocusRestore
        self.onSingleClick = onSingleClick
        self.onDoubleClick = onDoubleClick
        self.player = player
        self.showsBuiltInControls = showsBuiltInControls
        self.allowsDebugMenu = allowsDebugMenu
        self.allowsWindowDragging = allowsWindowDragging
        self.overlay = overlay()
    }

    private var showDebugInfo: Binding<Bool> {
        externalDebugInfo ?? $internalDebugInfo
    }

    private var debugOverlaySections: Binding<Set<DebugSection>> {
        externalDebugOverlaySections ?? $internalDebugOverlaySections
    }

    private var overlaySections: [DebugSection] {
        DebugSection.allCases.filter { section in
            guard debugOverlaySections.wrappedValue.contains(section) else { return false }
            return section != .airPlay || airPlay?.isActive == true
        }
    }

    private var showsPausedLiveText: Bool {
        (player.state == .paused || player.state == .ready)
            && player.hasCurrentFrame
            && !isLiveTextSuppressed
            && pictureInPicture?.isActive != true
    }

    // MARK: - Body

    public var body: some View {
        ZStack {
            Color.black

            MetalVideoRenderer(player: player, pictureInPicture: pictureInPicture)

            if pictureInPicture?.showsPlaceholder == true {
                Label("Playing in Picture in Picture", systemImage: "pip")
                    .foregroundStyle(.white.secondary)
                    .allowsHitTesting(false)
            }

            if allowsWindowDragging {
                if #available(macOS 15.0, *) {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(WindowDragGesture())
                        .simultaneousGesture(
                            SpatialTapGesture(count: 2).onEnded { _ in
                                handleVideoDoubleClick()
                            }
                        )
                        .simultaneousGesture(
                            SpatialTapGesture(count: 1).onEnded { _ in
                                handleVideoSingleClick()
                            }
                        )
                        .allowsWindowActivationEvents(true)
                } else {
                    WindowDragSurface(
                        onSingleClick: { handleVideoSingleClick(window: $0) },
                        onDoubleClick: { handleVideoDoubleClick(window: $0) }
                    )
                }
            }

            if showsBuiltInControls {
                if player.state == .loading {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .scaleEffect(1.5)
                        .tint(.white)
                }

                if case .error(let error) = player.state {
                    VidPlayerErrorView(error: error)
                }

                if player.state == .finished {
                    Button(action: { player.play() }) {
                        Image(systemName: "arrow.counterclockwise.circle.fill")
                            .font(.system(size: 64))
                            .foregroundColor(.white.opacity(0.9))
                            .shadow(radius: 8)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !overlaySections.isEmpty, let frame = player.currentFrame {
                VidPlayerDebugOverlay(
                    frame: frame,
                    videoInfo: player.videoInfo,
                    debugStats: player.debugStats,
                    selectedAudioTrackIndex: player.selectedAudioTrackIndex,
                    selectedSubtitleTrackIndex: player.selectedSubtitleTrackIndex,
                    playbackRate: player.playbackRate,
                    currentTime: player.currentTime,
                    sections: overlaySections,
                    isVideoOverlay: true,
                    videoOverlayTopInset: max(titlebarHeight + 8, 12),
                    airPlay: airPlay?.debugMetrics
                )
                .background(
                    TitlebarHeightReader(height: $titlebarHeight)
                        .allowsHitTesting(false)
                )
            }

            if showsPausedLiveText {
                PausedVideoLiveTextOverlay(
                    player: player,
                    onRequestPlayPause: { player.play() },
                    onSelectionCleared: onLiveTextFocusRestore,
                    appendContextMenuItems: allowsDebugMenu ? { appendDebugMenuItems(to: $0) } : nil
                )
            }

            if pictureInPicture?.isActive != true {
                PlaybackSubtitleOverlay(player: player, allowsTextSelection: showsPausedLiveText)
            }

            overlay
        }
        .contextMenu {
            if allowsDebugMenu {
                Button(action: { showDebugInfo.wrappedValue.toggle() }) {
                    Label(
                        showDebugInfo.wrappedValue ? "Hide Statistics" : "Show Statistics",
                        systemImage: showDebugInfo.wrappedValue ? "info.circle.fill" : "info.circle"
                    )
                }

                Section("Debug Overlay") {
                    DebugOverlayToggles(sections: debugOverlaySections, isAirPlayActive: airPlay?.isActive == true)
                }
            }
        }
        .onChange(of: showDebugInfo.wrappedValue) { _, visible in
            let needsStats = visible || !debugOverlaySections.wrappedValue.isEmpty
            player.isDebugOverlayVisible = needsStats
            if visible {
                Task { await player.refreshDebugStats() }
                openDebugPanel(for: player)
            } else {
                closeDebugPanel()
            }
        }
        .onChange(of: debugOverlaySections.wrappedValue) { _, sections in
            let needsStats = showDebugInfo.wrappedValue || !sections.isEmpty
            player.isDebugOverlayVisible = needsStats
            if !sections.isEmpty {
                Task { await player.refreshDebugStats() }
            }
        }
        .onAppear {
            let needsStats = showDebugInfo.wrappedValue || !debugOverlaySections.wrappedValue.isEmpty
            player.isDebugOverlayVisible = needsStats
            if showDebugInfo.wrappedValue { openDebugPanel(for: player) }
            if needsStats { Task { await player.refreshDebugStats() } }
        }
        .onDisappear {
            pendingSingleClickTask?.cancel()
            pendingSingleClickTask = nil
            closeDebugPanel()
        }
    }
}

extension VidPlayer {
    private func handleVideoSingleClick(window: NSWindow? = nil) {
        guard (NSApp.currentEvent?.clickCount ?? 1) == 1,
              !TitlebarDoubleClick.isInTitlebar(window: window),
              let onSingleClick
        else { return }
        guard onDoubleClick != nil else {
            onSingleClick()
            return
        }
        pendingSingleClickTask?.cancel()
        let delay = min(NSEvent.doubleClickInterval, 0.25)
        pendingSingleClickTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            pendingSingleClickTask = nil
            onSingleClick()
        }
    }

    private func handleVideoDoubleClick(window: NSWindow? = nil) {
        pendingSingleClickTask?.cancel()
        pendingSingleClickTask = nil
        if TitlebarDoubleClick.performIfInTitlebar(window: window) { return }
        onDoubleClick?()
    }

    private func openDebugPanel(for player: MediaPlayer) {
        if let panel = debugPanel {
            panel.orderFront(nil)
            return
        }

        let showDebugInfoBinding = showDebugInfo
        let debugPanelBinding = $debugPanel
        // The panel opens from this player's context menu, so its window is key.
        let playerWindow = NSApp.keyWindow

        let panel = DebugPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 380, height: 560)),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .hudWindow, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.title = DebugPanelContent.title(for: player.sourceURL)
        panel.minSize = NSSize(width: 300, height: 240)
        // Closing must not release the window behind ARC's back.
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.contentView = NSHostingView(
            rootView: DebugPanelContent(
                player: player,
                airPlay: airPlay,
                onSourceChange: { [weak panel] url in
                    panel?.title = DebugPanelContent.title(for: url)
                }
            )
        )

        Self.place(panel, beside: playerWindow)
        panel.orderFront(nil)

        let delegate = DebugPanelDelegate()
        delegate.onClose = {
            showDebugInfoBinding.wrappedValue = false
            debugPanelBinding.wrappedValue = nil
        }
        panel.delegate = delegate
        debugPanelDelegate = delegate

        debugPanel = panel
    }

    /// Puts the panel just right of the player window, or left if that runs off
    /// screen, aligned with its top, so each player's panel sits by its video.
    private static func place(_ panel: NSPanel, beside window: NSWindow?) {
        guard let window, let screen = window.screen ?? NSScreen.main else {
            panel.center()
            return
        }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let gap: CGFloat = 12
        var x = window.frame.maxX + gap
        if x + size.width > visible.maxX {
            x = window.frame.minX - gap - size.width
        }
        if x < visible.minX {
            // No room on either side: overlap the player's top-right corner.
            x = min(window.frame.maxX - size.width - gap, visible.maxX - size.width)
        }
        let top = min(window.frame.maxY, visible.maxY)
        let y = max(visible.minY, top - size.height)
        panel.setFrameOrigin(NSPoint(x: max(visible.minX, x), y: y))
    }

    private func closeDebugPanel() {
        debugPanel?.delegate = nil
        debugPanel?.close()
        debugPanel = nil
        debugPanelDelegate = nil
    }

    private func appendDebugMenuItems(to menu: NSMenu) {
        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }
        let statsVisible = showDebugInfo.wrappedValue
        let statsBinding = showDebugInfo
        let statsItem = ClosureMenuAction.makeItem(
            title: statsVisible ? "Hide Statistics" : "Show Statistics",
            systemImage: statsVisible ? "info.circle.fill" : "info.circle"
        ) {
            statsBinding.wrappedValue.toggle()
        }
        menu.addItem(statsItem)

        menu.addItem(.sectionHeader(title: "Debug Overlay"))
        let sectionsBinding = debugOverlaySections
        let listed = DebugSection.allCases.filter { $0 != .airPlay || airPlay?.isActive == true }
        for section in listed {
            let item = ClosureMenuAction.makeItem(title: section.title) {
                if sectionsBinding.wrappedValue.contains(section) {
                    sectionsBinding.wrappedValue.remove(section)
                } else {
                    sectionsBinding.wrappedValue.insert(section)
                }
            }
            item.state = sectionsBinding.wrappedValue.contains(section) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let allTitle = sectionsBinding.wrappedValue.isEmpty ? "Show All" : "Hide All"
        menu.addItem(ClosureMenuAction.makeItem(title: allTitle) {
            sectionsBinding.wrappedValue = sectionsBinding.wrappedValue.isEmpty ? Set(listed) : []
        })
    }
}

@MainActor
private final class ClosureMenuAction: NSObject {
    private let handler: () -> Void

    private init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func invoke(_ sender: Any?) {
        handler()
    }

    static func makeItem(title: String, systemImage: String? = nil, handler: @escaping () -> Void) -> NSMenuItem {
        let action = ClosureMenuAction(handler)
        let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        if let systemImage {
            item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
        }
        return item
    }
}

/// Utility panel that can take key status for its pickers and rate control without activating the app.
private final class DebugPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class DebugPanelDelegate: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?
    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}

/// Player state captured when a section's copy button is clicked.
private struct DebugSnapshot {
    var frame: VideoFrame?
    var videoInfo: VideoInfo?
    var debugStats: PlayerDebugStats?
    var selectedAudioTrackIndex: Int
    var selectedSubtitleTrackIndex: Int
    var playbackRate: Double
    var currentTime: Double
    var sourceURL: URL?
    var airPlay: AirPlayDebugMetrics?

    @MainActor init(_ player: MediaPlayer, airPlay: AirPlayDebugMetrics? = nil) {
        sourceURL = player.sourceURL
        self.airPlay = airPlay
        frame = player.currentFrame
        videoInfo = player.videoInfo
        debugStats = player.debugStats
        selectedAudioTrackIndex = player.selectedAudioTrackIndex
        selectedSubtitleTrackIndex = player.selectedSubtitleTrackIndex
        playbackRate = player.playbackRate
        currentTime = player.currentTime
    }

    func reportText(for section: DebugSection) -> String {
        var lines = [sourceURL.map { "\(section.title) — \($0.lastPathComponent)" } ?? section.title]
        let info = videoInfo
        let stats = debugStats
        switch section {
        case .pipeline:
            if let info {
                lines.append("Container: \(info.containerName)  Codec: \(info.codecName.uppercased())  \(info.isHardwareAccelerated ? "HW" : "SW")")
            }
            if let stats {
                lines.append("Decoder: \(stats.decoderName)")
                if !stats.renderPath.isEmpty { lines.append("Render Path: \(stats.renderPath)") }
                let video = stats.videoPresentation
                if !video.enhancement.isEmpty { lines.append("VideoToolbox: \(video.enhancement)") }
                if !video.processingChain.isEmpty { lines.append("Processing: \(video.processingChain)") }
                if video.renderGPUMilliseconds > 0 {
                    let passes = video.passTimings.map { String(format: "%@ %.2f", $0.name, $0.milliseconds) }
                    lines.append(String(format: "GPU Time: %.2f ms", video.renderGPUMilliseconds)
                        + (passes.isEmpty ? "" : " (\(passes.joined(separator: ", ")))"))
                }
                if let peak = video.measuredPeakNits {
                    lines.append(String(format: "Measured Peak: %.0f nits", peak))
                }
                if stats.displayPeakNits > 0 {
                    lines.append(String(format: "Display Peak: %.0f nits", stats.displayPeakNits))
                }
                lines.append("Queues: packets \(stats.packetQueueCount)/\(stats.packetQueueMax) frames \(stats.frameQueueCount)/\(stats.frameQueueMax)  Dropped: \(stats.droppedFrames)")
            }
            if let frame {
                lines.append(String(format: "PTS: %.3fs  Clock: %.3fs  Rate: %.2fx", frame.presentationTime, currentTime, playbackRate))
            }
        case .video:
            if let info {
                lines.append(String(format: "Video: %dx%d @ %.3f fps", info.width, info.height, info.frameRate))
                lines.append("Color: transfer=\(info.transferFunctionName)(\(info.colorTransfer)) primaries=\(info.colorPrimariesName)(\(info.colorPrimaries)) matrix=\(info.colorSpaceName)(\(info.colorSpace)) range=\(info.colorRangeName)(\(info.colorRange)) \(info.bitsPerComponent)-bit")
                if let dovi = info.doviProfile, info.isDolbyVision {
                    lines.append("Dolby Vision: Profile \(dovi)")
                }
            }
            if let video = stats?.videoPresentation {
                var scan = "Scan: field order=\(video.fieldOrder) interlaced=\(video.isInterlaced) deinterlace=\(video.deinterlaceMode.rawValue)"
                if video.isSoftTelecine { scan += " soft-telecine" }
                if video.isHardTelecine { scan += " hard-telecine" }
                if let combing = video.combingAverage { scan += String(format: " combing=%.2f%%", combing * 100) }
                lines.append(scan)
            }
        case .audio:
            if let stats { lines.append("Audio backend: \(stats.audioBackend)") }
            if let info {
                for (index, track) in info.audioTracks.enumerated() {
                    lines.append("Audio \(index + 1)\(index == selectedAudioTrackIndex ? " *" : ""): \(track.displayName)")
                }
                for (index, track) in info.subtitleTracks.enumerated() {
                    lines.append("Subtitle \(index + 1)\(index == selectedSubtitleTrackIndex ? " *" : ""): \(track.detailedName)")
                }
            }
        case .airPlay:
            lines += AirPlayDebugMetrics.reportLines(airPlay)
        }
        return lines.joined(separator: "\n")
    }
}

private struct DebugPanelContent: View {
    let player: MediaPlayer
    let airPlay: AirPlayController?
    let onSourceChange: (URL?) -> Void

    /// Names the file so panels from several players can be told apart.
    static func title(for url: URL?) -> String {
        guard let url else { return "Statistics" }
        return "Statistics — \(url.lastPathComponent)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let frame = player.currentFrame {
                VidPlayerDebugOverlay(
                    frame: frame,
                    videoInfo: player.videoInfo,
                    debugStats: player.debugStats,
                    selectedAudioTrackIndex: player.selectedAudioTrackIndex,
                    selectedSubtitleTrackIndex: player.selectedSubtitleTrackIndex,
                    playbackRate: player.playbackRate,
                    currentTime: player.currentTime,
                    onCopySection: { section in
                        let snapshot = DebugSnapshot(player, airPlay: airPlay?.debugMetrics)
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(snapshot.reportText(for: section), forType: .string)
                    },
                    sections: DebugSection.allCases.filter { $0 != .airPlay || airPlay?.isActive == true },
                    airPlay: airPlay?.debugMetrics
                )
            } else {
                Text("No frame")
                    .font(.system(size: 11, design: .monospaced))
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onChange(of: player.sourceURL) { _, url in
            onSourceChange(url)
        }
    }
}

private struct WindowDragSurface: NSViewRepresentable {
    var onSingleClick: ((NSWindow?) -> Void)?
    var onDoubleClick: ((NSWindow?) -> Void)?

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.onSingleClick = onSingleClick
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.onSingleClick = onSingleClick
        view.onDoubleClick = onDoubleClick
    }

    final class DragView: NSView {
        var onSingleClick: ((NSWindow?) -> Void)?
        var onDoubleClick: ((NSWindow?) -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                onDoubleClick?(window)
                return
            }
            let startOrigin = window?.frame.origin
            window?.performDrag(with: event)
            if event.clickCount == 1, window?.frame.origin == startOrigin {
                onSingleClick?(window)
            }
        }
    }
}

/// The drag surface covers the transparent title bar, so it receives the title bar's
/// double-clicks; apply the system's title bar double-click action for them.
@MainActor
enum TitlebarDoubleClick {
    static func isInTitlebar(window: NSWindow? = nil) -> Bool {
        guard let window = window ?? NSApp.keyWindow, !window.styleMask.contains(.fullScreen),
            let location = NSApp.currentEvent.map({ $0.window === window ? $0.locationInWindow : window.mouseLocationOutsideOfEventStream })
        else { return false }
        return location.y >= window.contentLayoutRect.maxY
    }

    @discardableResult
    static func performIfInTitlebar(window: NSWindow? = nil) -> Bool {
        guard isInTitlebar(window: window),
            let window = window ?? NSApp.keyWindow
        else { return false }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
        return true
    }
}

// MARK: - Error View

private struct VidPlayerErrorView: View {
    let error: MediaPlayerError

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundColor(.yellow)
            Text(error.errorDescription ?? "An error occurred")
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .font(.callout)
        }
        .padding()
        .background(Color.black.opacity(0.7))
        .cornerRadius(12)
    }
}
