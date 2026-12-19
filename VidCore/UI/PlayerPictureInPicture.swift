import AppKit
import Observation
import OSLog
import SwiftUI
import VidCoreEngine

@Observable
@MainActor
final class PlayerPictureInPicture: NSObject, MetalPiPWindowDelegate, MetalVideoPictureInPicture {
    private static weak var owner: PlayerPictureInPicture?
    private static let logger = Logger(subsystem: "com.player", category: "PictureInPicture")

    private weak var viewModel: PlayerViewModel?
    private weak var inlineView: MetalVideoRenderer.Container?
    private var window: MetalPiPWindow?
    private var isClosing = false
    @ObservationIgnored private var lastAspect: Double?
    @ObservationIgnored private var lastPlaying: Bool?

    var isActive: Bool { window != nil }
    var showsPlaceholder: Bool { isActive && !isClosing }

    var canToggle: Bool {
        if isClosing { return false }
        if isActive { return true }
        guard Self.owner == nil, let player = viewModel?.player, player.videoInfo != nil else { return false }
        switch player.state {
        case .ready, .playing, .paused, .finished:
            return MetalPiPWindow.isAvailable
        case .seeking, .scrubbing:
            return !player.isSwitchingVideoTrack && MetalPiPWindow.isAvailable
        default:
            return false
        }
    }

    init(viewModel: PlayerViewModel) {
        self.viewModel = viewModel
    }

    func attach(to view: MetalVideoRenderer.Container) {
        inlineView = view
    }

    func detach(from view: MetalVideoRenderer.Container) {
        guard inlineView === view else { return }
        close()
    }

    func toggle() {
        guard canToggle else { return }
        if let window {
            isClosing = true
            updateReturnTarget()
            window.dismiss()
        } else {
            start()
        }
    }

    func close() {
        inlineView = nil
        guard let window else { return }
        isClosing = true
        window.setReturn(nil, rect: .zero)
        window.dismiss()
    }

    private func start() {
        guard Self.owner == nil, let viewModel, let inlineView, let sourceWindow = inlineView.window,
            !inlineView.bounds.isEmpty else { return }

        let player = viewModel.player
        let video = inlineView.video
        let content = NSView(frame: pictureRect(in: inlineView.bounds))
        content.autoresizingMask = [.width, .height]
        guard let window = MetalPiPWindow(contentView: content) else { return }
        // PIPViewController derives the entry animation from the content's current window/frame;
        // attach it inline before handing it to the presenter.
        inlineView.addSubview(content)
        let subtitles = NSHostingView(rootView: PlaybackSubtitleOverlay(player: player))
        subtitles.frame = content.bounds
        subtitles.autoresizingMask = [.width, .height]
        video.removeFromSuperview()
        video.frame = content.bounds
        content.addSubview(video)
        content.addSubview(subtitles)

        Self.owner = self
        self.window = window
        window.delegate = self
        updateReturnTarget()
        observePlayback(for: window)
        window.present(title: sourceWindow.title)
        Self.logger.debug("Presented Metal view in Picture in Picture")
    }

    private func observePlayback(for window: MetalPiPWindow) {
        guard self.window === window, !isClosing, let viewModel else { return }
        let (playing, aspect) = withObservationTracking {
            (viewModel.isPlaying, viewModel.player.effectiveDisplayAspectRatio)
        } onChange: { [weak self, weak window] in
            Task { @MainActor [weak self, weak window] in
                guard let window else { return }
                self?.observePlayback(for: window)
            }
        }
        if playing != lastPlaying {
            window.setPlaying(playing)
            lastPlaying = playing
        }
        if aspect.isFinite, aspect > 0, aspect != lastAspect {
            window.setAspectRatio(NSSize(width: aspect, height: 1))
            lastAspect = aspect
        }
    }

    private func updateReturnTarget() {
        guard let inlineView, let target = inlineView.window else {
            window?.setReturn(nil, rect: .zero)
            return
        }
        let picture = pictureRect(in: inlineView.bounds)
        window?.setReturn(target, rect: inlineView.convert(picture, to: nil))
    }

    private func pictureRect(in bounds: CGRect) -> CGRect {
        let aspect = viewModel?.player.effectiveDisplayAspectRatio ?? 0
        guard aspect.isFinite, aspect > 0 else { return bounds }
        let width = min(bounds.width, bounds.height * aspect)
        let height = width / aspect
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                      width: width, height: height)
    }

    func metalPiPWindowWillClose(_ window: MetalPiPWindow) {
        guard self.window === window else { return }
        isClosing = true
        inlineView?.window?.deminiaturize(nil)
        updateReturnTarget()
    }

    func metalPiPWindowDidClose(_ window: MetalPiPWindow) {
        guard self.window === window else { return }
        inlineView?.restoreVideo()
        if let target = inlineView?.window {
            target.deminiaturize(nil)
            target.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        self.window = nil
        Self.owner = nil
        isClosing = false
        lastAspect = nil
        lastPlaying = nil
        Self.logger.debug("Closed Metal Picture in Picture")
    }

    func metalPiPWindow(_ window: MetalPiPWindow, setPlaying playing: Bool) {
        guard self.window === window else { return }
        if playing {
            viewModel?.play(manually: true)
        } else {
            viewModel?.pause(manually: true)
        }
    }

    func metalPiPWindow(_ window: MetalPiPWindow, skipBy interval: TimeInterval) {
        guard self.window === window, interval.isFinite else { return }
        Task { [weak viewModel] in await viewModel?.seek(by: interval) }
    }
}
