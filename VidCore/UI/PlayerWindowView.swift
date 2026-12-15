import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

struct PlayerWindowView: View {
    private static let minimumSize = NSSize(width: 480, height: 320)

    let context: PlayerWindowContext
    @State private var viewModel: PlayerViewModel?
    @State private var accessedURL: URL?
    @State private var windowMinimumSize = Self.minimumSize
    @State private var suppressHistory = false

    private var currentURL: URL {
        get { context.url }
        nonmutating set { context.url = newValue }
    }

    var body: some View {
        Group {
            if let viewModel {
                PlayerView(viewModel: viewModel)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black)
            }
        }
        .ignoresSafeArea()
        .onChange(of: viewModel.map(ObjectIdentifier.init)) { context.viewModel = viewModel }
        .task(id: currentURL) {
            await loadAndPlay(target: currentURL)
        }
        .onDisappear {
            cleanupCurrent()
        }
        .onChange(of: viewModel?.isPlaying ?? false) { wasPlaying, isPlaying in
            if wasPlaying && !isPlaying {
                saveResumePosition()
            }
            if let viewModel {
                NowPlayingManager.shared.update(from: viewModel)
            }
        }
        .onChange(of: viewModel?.player.playbackDirection) { _, _ in
            if let viewModel {
                NowPlayingManager.shared.update(from: viewModel)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            if let viewModel {
                NowPlayingManager.shared.activate(viewModel)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            saveResumePosition()
        }
        .onDrop(of: [.fileURL], isTargeted: .constant(false)) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { droppedURL, _ in
                guard let droppedURL else { return }
                DispatchQueue.main.async {
                    BookmarkManager.shared.saveBookmark(for: droppedURL)
                    // Replacing an edited window would discard its edits unasked.
                    if viewModel?.warnsAboutEdits == true {
                        PlayerWindows.shared.open(droppedURL)
                    } else {
                        currentURL = droppedURL
                    }
                }
            }
            return true
        }
        .frame(minWidth: windowMinimumSize.width, minHeight: windowMinimumSize.height)
        .background {
            PlaybackWindowSizing(
                aspectRatio: viewModel.map { $0.player.videoInfo != nil ? $0.player.effectiveDisplayAspectRatio : nil } ?? nil,
                naturalSize: viewModel?.videoNaturalSize,
                sizeRequest: viewModel?.windowSizeRequest,
                minimumSize: Self.minimumSize,
                windowMinimumSize: $windowMinimumSize,
                onFillsBounds: { [viewModel] fill in
                    viewModel?.player.renderer?.setFillsBounds(fill)
                }
            )
        }
    }

    private func loadAndPlay(target: URL) async {
        cleanupCurrent()

        var resolvedTarget = target
        if let bookmarked = BookmarkManager.shared.resolveBookmark(for: target),
           bookmarked.startAccessingSecurityScopedResource() {
            resolvedTarget = bookmarked
            accessedURL = bookmarked
        } else if target.startAccessingSecurityScopedResource() {
            accessedURL = target
        }

        let launch = LaunchOptions.shared.consumePending()
        suppressHistory = launch?.isAutomated ?? false

        if !suppressHistory {
            RecentDocuments.shared.noteOpened(resolvedTarget)
        }
        let vm = PlayerViewModel(url: resolvedTarget)
        self.viewModel = vm
        if !suppressHistory, await vm.discMenu.startIfSupported(for: vm) {
            NowPlayingManager.shared.activate(vm)
            let history = PlaybackHistoryManager.shared
            if let title = history.lastDiscTitle(for: resolvedTarget),
               let time = history.savedPosition(for: resolvedTarget, playlist: title) {
                vm.discMenu.offerContinue(title: title, at: time)
            }
            return
        }
        await vm.loadVideo()
        NowPlayingManager.shared.activate(vm)
        if let seek = launch?.seekSeconds {
            await vm.player.seek(to: seek)
        } else if !suppressHistory,
            let resume = PlaybackHistoryManager.shared.savedPosition(for: resolvedTarget, playlist: vm.selectedDiscTitle?.playlistName),
            resume < vm.duration - 5
        {
            await vm.player.seek(to: resume)
        }
        if launch?.startPaused != true {
            vm.play()
        }
        if let scrubSeconds = launch?.scrubTestSeconds {
            await ScrubTest.run(vm, seconds: scrubSeconds)
        }
        if let launch, launch.airPlay, let seconds = launch.playSeconds {
            await AirPlayStatsRecorder.record(
                vm, seconds: seconds, seekTestCount: launch.seekTestCount, reencode: launch.airPlayReencode,
                output: launch.statsURL)
        } else if let seconds = launch?.playSeconds {
            await PlaybackStatsRecorder.record(
                vm, seconds: seconds, seekTestCount: launch?.seekTestCount ?? 0,
                skipTestCount: launch?.skipTestCount ?? 0, output: launch?.statsURL)
        }
        if let screenshotURL = launch?.screenshotURL {
            try? await Task.sleep(for: .milliseconds(250))
            if let screenshot = await vm.player.captureScreenshot(includeSubtitles: false) {
                let format: ScreenshotFormat
                switch screenshotURL.pathExtension.lowercased() {
                case "heic":
                    format = screenshot.isHDR ? .heicHDR : .heic
                case "jpg", "jpeg":
                    format = .jpeg
                default:
                    format = screenshot.isHDR ? .pngHDR : .png
                }
                if let data = ScreenshotService.encode(screenshot, as: format) {
                    try? data.write(to: screenshotURL)
                }
                let stats = vm.player.renderer?.statistics
                let summary = ScreenshotService.debugSummary(
                    for: screenshot,
                    videoInfo: vm.player.videoInfo,
                    renderPath: stats?.renderMode ?? "",
                    displayPeakNits: stats?.displayPeakNits ?? 0,
                    pts: vm.player.currentFrame?.presentationTime ?? vm.currentTime,
                    format: format,
                    outputURL: screenshotURL
                )
                print(summary)
                fflush(stdout)
            }
        }
        if launch?.quitAfterScreenshot == true,
            launch?.screenshotURL != nil || launch?.playSeconds != nil || launch?.scrubTestSeconds != nil
        {
            NSApp.terminate(nil)
        }
    }

    private func saveResumePosition() {
        guard !suppressHistory, let viewModel, !viewModel.isSwitchingDiscTitle else { return }
        if viewModel.discMenuActive {
            // Under the disc's menu, remember the title being watched (not a menu clip).
            guard viewModel.discMenuOverlay == nil, (viewModel.discMenu.state?.titleNumber ?? 0) > 0,
                  let title = viewModel.selectedDiscTitle?.playlistName else { return }
            PlaybackHistoryManager.shared.savePosition(
                viewModel.currentTime, duration: viewModel.duration, for: viewModel.url, playlist: title)
            PlaybackHistoryManager.shared.saveLastDiscTitle(title, for: viewModel.url)
            return
        }
        PlaybackHistoryManager.shared.savePosition(
            viewModel.currentTime,
            duration: viewModel.duration,
            for: viewModel.url, playlist: viewModel.selectedDiscTitle?.playlistName
        )
    }

    private func cleanupCurrent() {
        saveResumePosition()
        viewModel?.cleanup()
        viewModel = nil
        if let accessedURL {
            accessedURL.stopAccessingSecurityScopedResource()
            self.accessedURL = nil
        }
    }
}

private struct PlaybackWindowSizing: NSViewRepresentable {
    let aspectRatio: Double?
    let naturalSize: CGSize?
    let sizeRequest: PlayerViewModel.WindowSizeRequest?
    let minimumSize: NSSize
    @Binding var windowMinimumSize: NSSize
    let onFillsBounds: (Bool) -> Void

    func makeNSView(context: Context) -> SizingView {
        SizingView(minimumSize: minimumSize, windowMinimumSize: $windowMinimumSize, onFillsBounds: onFillsBounds)
    }

    func updateNSView(_ view: SizingView, context: Context) {
        view.onFillsBounds = onFillsBounds
        view.naturalSize = naturalSize
        view.updateAspectRatio(aspectRatio)
        view.apply(sizeRequest)
    }

    final class SizingView: NSView {
        private let minimumSize: NSSize
        private let windowMinimumSize: Binding<NSSize>
        var onFillsBounds: (Bool) -> Void
        private enum HeldAxis { case width, height }
        private var aspectRatio: Double?
        private var heldAxis: HeldAxis?
        private var needsFit = true
        var naturalSize: CGSize?
        /// The new-window size still to apply on the first fit that can use it.
        private var initialSize: NewWindowSize? = Preferences.newWindowSize
        /// A size from the Video menu, applied on the next fit.
        private var requestedSize: NSSize?
        private var lastRequestID: UUID?
        private var isAspectLocked = Preferences.lockAspectRatio

        init(minimumSize: NSSize, windowMinimumSize: Binding<NSSize>, onFillsBounds: @escaping (Bool) -> Void) {
            self.minimumSize = minimumSize
            self.windowMinimumSize = windowMinimumSize
            self.onFillsBounds = onFillsBounds
            super.init(frame: .zero)
            NotificationCenter.default.addObserver(
                self, selector: #selector(fullScreenEnded(_:)),
                name: NSWindow.didExitFullScreenNotification, object: nil
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(defaultsChanged(_:)),
                name: UserDefaults.didChangeNotification, object: nil
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(liveResizeEnded(_:)),
                name: NSWindow.didEndLiveResizeNotification, object: nil
            )
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            needsFit = true
            scheduleFit()
        }

        func updateAspectRatio(_ ratio: Double?) {
            let validRatio = ratio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            guard aspectRatio != validRatio else { return }
            if let old = aspectRatio, let new = validRatio {
                if heldAxis == nil {
                    heldAxis = new > old ? .width : .height
                }
            } else {
                heldAxis = nil
            }
            aspectRatio = validRatio
            needsFit = true
            scheduleFit()
        }

        func apply(_ request: PlayerViewModel.WindowSizeRequest?) {
            guard let request, request.id != lastRequestID else { return }
            lastRequestID = request.id
            guard let naturalSize else { return }
            requestedSize = request.scale.isFinite
                ? NSSize(width: naturalSize.width * request.scale, height: naturalSize.height * request.scale)
                : NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            needsFit = true
            scheduleFit()
        }

        private func takeTargetSize() -> NSSize? {
            if let requestedSize {
                self.requestedSize = nil
                initialSize = nil
                return requestedSize
            }
            switch initialSize {
            case .last:
                initialSize = nil
                return Preferences.rememberedWindowSize
            case .video:
                // Wait for the video's size; it arrives with the first loaded frame.
                guard let naturalSize else { return nil }
                initialSize = nil
                return naturalSize
            case .standard?, nil:
                initialSize = nil
                return nil
            }
        }

        @objc private func fullScreenEnded(_ notification: Notification) {
            guard notification.object as? NSWindow === window else { return }
            scheduleFit()
        }

        @objc private func defaultsChanged(_ notification: Notification) {
            let locked = Preferences.lockAspectRatio
            guard locked != isAspectLocked else { return }
            isAspectLocked = locked
            needsFit = true
            scheduleFit()
        }

        @objc private func liveResizeEnded(_ notification: Notification) {
            guard let window, notification.object as? NSWindow === window,
                !window.styleMask.contains(.fullScreen)
            else { return }
            Preferences.recordWindowSize(window.contentRect(forFrameRect: window.frame).size)
        }

        private func scheduleFit() {
            DispatchQueue.main.async { [weak self] in self?.fitWindow() }
        }

        private func fitWindow() {
            guard needsFit, let window, !window.styleMask.contains(.fullScreen),
                let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame
            else { return }
            needsFit = false

            // Setting resize increments also clears any aspect ratio lock.
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            guard let aspectRatio, isAspectLocked else {
                windowMinimumSize.wrappedValue = minimumSize
                window.contentMinSize = minimumSize
                // Before the video loads there is nothing to size to; keep the initial size pending.
                if aspectRatio != nil || initialSize == .last || requestedSize != nil,
                    let target = takeTargetSize()
                {
                    resize(window, toContentSize: target, in: visibleFrame)
                }
                return
            }

            let oldFrame = window.frame
            let windowContentSize = window.contentRect(forFrameRect: oldFrame).size
            let targetSize = takeTargetSize()
            if targetSize != nil { heldAxis = nil }
            let currentSize = targetSize ?? windowContentSize
            let availableSize = window.contentRect(forFrameRect: visibleFrame).size
            let minimumWidth = max(minimumSize.width, minimumSize.height * aspectRatio)
            let maximumWidth = min(availableSize.width, availableSize.height * aspectRatio)
            // Some extreme aspect ratios cannot fit on screen at the minimum window size.
            guard minimumWidth <= maximumWidth else {
                windowMinimumSize.wrappedValue = minimumSize
                return
            }

            let fittedWidth: CGFloat = switch heldAxis {
            case .width: currentSize.width
            case .height: currentSize.height * aspectRatio
            case nil: min(currentSize.width, currentSize.height * aspectRatio)
            }
            let width = min(max(fittedWidth, minimumWidth), maximumWidth)
            let size = NSSize(width: width, height: width / aspectRatio)
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            frame.origin.x = min(
                max(oldFrame.midX - frame.width / 2, visibleFrame.minX),
                visibleFrame.maxX - frame.width
            )
            frame.origin.y = min(
                max(oldFrame.midY - frame.height / 2, visibleFrame.minY),
                visibleFrame.maxY - frame.height
            )

            let fittedMinimum = NSSize(width: minimumWidth, height: minimumWidth / aspectRatio)
            // SwiftUI measures the minimum below the toolbar, while video fills the content rect.
            windowMinimumSize.wrappedValue = NSSize(
                width: fittedMinimum.width,
                height: fittedMinimum.height - (windowContentSize.height - window.contentLayoutRect.height)
            )
            window.contentMinSize = fittedMinimum
            window.contentAspectRatio = NSSize(width: aspectRatio, height: 1)
            let animate = heldAxis != nil
            let isExpanding = animate && (frame.width > oldFrame.width + 0.5 || frame.height > oldFrame.height + 0.5)
            if isExpanding { onFillsBounds(true) }
            window.setFrame(frame, display: true, animate: animate)
            onFillsBounds(false)
        }

        private func resize(_ window: NSWindow, toContentSize size: NSSize, in visibleFrame: NSRect) {
            let available = window.contentRect(forFrameRect: visibleFrame).size
            let clamped = NSSize(
                width: min(max(size.width, minimumSize.width), available.width),
                height: min(max(size.height, minimumSize.height), available.height)
            )
            let oldFrame = window.frame
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: clamped))
            frame.origin.x = min(max(oldFrame.midX - frame.width / 2, visibleFrame.minX), visibleFrame.maxX - frame.width)
            frame.origin.y = min(max(oldFrame.midY - frame.height / 2, visibleFrame.minY), visibleFrame.maxY - frame.height)
            window.setFrame(frame, display: true)
        }
    }
}
