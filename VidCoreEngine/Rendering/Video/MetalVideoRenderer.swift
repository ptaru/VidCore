import AppKit
import SwiftUI

@MainActor
public protocol MetalVideoPictureInPicture: AnyObject {
    func attach(to view: MetalVideoRenderer.Container)
    func detach(from view: MetalVideoRenderer.Container)
}

public struct MetalVideoRenderer: NSViewRepresentable {
    let player: MediaPlayer
    private let pictureInPicture: (any MetalVideoPictureInPicture)?

    public init(player: MediaPlayer) {
        self.init(player: player, pictureInPicture: nil)
    }

    public init(player: MediaPlayer, pictureInPicture: (any MetalVideoPictureInPicture)?) {
        self.player = player
        self.pictureInPicture = pictureInPicture
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> Container {
        let view = Container()
        updateNSView(view, context: context)
        return view
    }

    public func updateNSView(_ view: Container, context: Context) {
        context.coordinator.attach(player, to: view.video)
        if context.coordinator.pictureInPicture !== pictureInPicture {
            context.coordinator.pictureInPicture?.detach(from: view)
            context.coordinator.pictureInPicture = pictureInPicture
            pictureInPicture?.attach(to: view)
        }
    }

    public static func dismantleNSView(_ view: Container, coordinator: Coordinator) {
        coordinator.pictureInPicture?.detach(from: view)
        view.video.output.setClock(nil)
    }

    /// The SwiftUI-owned view stays inline while the Metal view moves to PiP.
    public final class Container: NSView {
        public let video = MetalVideoView()

        override init(frame: NSRect) {
            super.init(frame: frame)
            video.autoresizingMask = [.width, .height]
            restoreVideo()
        }

        required init?(coder: NSCoder) { nil }

        public func restoreVideo() {
            video.removeFromSuperview()
            video.frame = bounds
            addSubview(video)
        }
    }

    @MainActor
    public final class Coordinator {
        private weak var player: MediaPlayer?
        weak var pictureInPicture: (any MetalVideoPictureInPicture)?

        func attach(_ player: MediaPlayer, to view: MetalVideoView) {
            guard self.player !== player else { return }
            self.player = player
            player.setDisplayLinkSource(view)
            let presenter = view.output
            Task { await player.setRenderer(presenter) }
        }
    }
}

/// Layer-hosting view for ``MetalVideoPresenter``. Keeps the drawable sized to the
/// view in pixels and runs the presenter's display link while in a window.
public final class MetalVideoView: NSView {
    let presenter = MetalVideoPresenter()
    private(set) lazy var output = VideoPresentationTarget(metal: presenter)
    /// Set on the main actor; read only by `deinit`, when nothing else holds the view.
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    /// Set on the main actor; read only by `deinit`, when nothing else holds the view.
    private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.addSublayer(output.nativeViewport)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.addSublayer(output.nativeViewport)
    }

    override public func makeBackingLayer() -> CALayer {
        presenter.layer
    }

    override public var isOpaque: Bool { true }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
        }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        guard let window else {
            presenter.setWindowVisible(false)
            presenter.setScreen(nil)
            presenter.stopDisplayLink()
            return
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.presenter.setScreen(self.window?.screen)
                self.updateDrawableSize()
            }
        }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.presenter.setWindowVisible(self.window?.occlusionState.contains(.visible) ?? false)
            }
        }
        presenter.setWindowVisible(window.occlusionState.contains(.visible))
        presenter.setScreen(window.screen)
        updateDrawableSize()
        presenter.startDisplayLink()
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        presenter.updateDrawableSize(bounds.size, scale: scale)
        output.layout(in: bounds)
    }
}
