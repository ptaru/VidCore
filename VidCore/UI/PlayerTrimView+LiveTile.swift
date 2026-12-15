@preconcurrency import Metal
import QuartzCore
import SwiftUI
import os
import VidCoreEngine

#if os(macOS)
import AppKit
typealias TrimLiveTilePlatformView = NSView
#else
import UIKit
typealias TrimLiveTilePlatformView = UIView
#endif

/// Draws the playback frame into the active tile without decoding or reading back pixels.
struct TrimLiveTile {
    let player: MediaPlayer
    let isPlaying: Bool
    let isSeeking: Bool
}

#if os(macOS)
extension TrimLiveTile: NSViewRepresentable {
    func makeNSView(context: Context) -> TrimLiveTileView { TrimLiveTileView() }

    func updateNSView(_ view: TrimLiveTileView, context: Context) {
        view.update(player: player, isPlaying: isPlaying, isSeeking: isSeeking)
    }

    static func dismantleNSView(_ view: TrimLiveTileView, coordinator: ()) {
        view.stop()
    }
}
#else
extension TrimLiveTile: UIViewRepresentable {
    func makeUIView(context: Context) -> TrimLiveTileView { TrimLiveTileView() }

    func updateUIView(_ view: TrimLiveTileView, context: Context) {
        view.update(player: player, isPlaying: isPlaying, isSeeking: isSeeking)
    }

    static func dismantleUIView(_ view: TrimLiveTileView, coordinator: ()) {
        view.stop()
    }
}
#endif

final class TrimLiveTileView: TrimLiveTilePlatformView, CAMetalDisplayLinkDelegate {
    private struct RenderKey: Equatable {
        let buffer: ObjectIdentifier
        let timestamp: Double
        let size: CGSize
        let geometry: VideoDisplayGeometry
        let hints: VideoColorHints
        let picture: VideoPictureAdjustments
        let peakNits: Int
        let colorSpace: CFString?
    }

    private let engine = RenderingEngine()
    private let surface = CAMetalLayer()
    private var refreshLink: CAMetalDisplayLink?
    private weak var player: MediaPlayer?
    private var isPlaying = false
    private var isSeeking = false
    private let renderInFlight = OSAllocatedUnfairLock(initialState: false)
    private var idleRefreshes = 0
    private var lastRender: RenderKey?

    init() {
        super.init(frame: .zero)
        surface.device = engine?.device
        surface.pixelFormat = .bgra8Unorm
        surface.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        #if os(macOS)
        wantsLayer = true
        #else
        isUserInteractionEnabled = false
        surface.isOpaque = true
        layer.addSublayer(surface)
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    #if os(macOS)
    override func makeBackingLayer() -> CALayer { surface }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowDidChange()
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private var backingScale: CGFloat? { window?.backingScaleFactor }

    private var edrHeadroom: CGFloat { window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1 }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        windowDidChange()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The surface is a sublayer here, so it follows the view's bounds by hand.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.frame = bounds
        CATransaction.commit()
        updateDrawableSize()
    }

    private var backingScale: CGFloat? { window?.screen.scale }

    private var edrHeadroom: CGFloat { window?.screen.currentEDRHeadroom ?? 1 }
    #endif

    private func windowDidChange() {
        stop()
        guard window != nil, engine != nil else { return }
        if let player, let info = player.videoInfo {
            configureSurface(for: info, picture: player.pictureAdjustments)
        }
        updateDrawableSize()
        let link = CAMetalDisplayLink(metalLayer: surface)
        link.delegate = self
        link.preferredFrameLatency = 1
        link.add(to: .main, forMode: .common)
        refreshLink = link
    }

    func stop() {
        refreshLink?.invalidate()
        refreshLink = nil
    }

    func update(player: MediaPlayer, isPlaying: Bool, isSeeking: Bool) {
        self.player = player
        self.isPlaying = isPlaying
        self.isSeeking = isSeeking
        if let info = player.videoInfo {
            configureSurface(for: info, picture: player.pictureAdjustments)
        }
        // Give the main surface a refresh to publish a paused seek or scrub's final frame.
        idleRefreshes = 2
        refreshLink?.isPaused = false
    }

    @discardableResult
    private func configureSurface(for info: VideoInfo, picture: VideoPictureAdjustments) -> Bool {
        let isHDR = info.isHDR || info.isDolbyVision
        let isHLG = info.colorTransfer == 18 && info.doviProfile != 5
        let pixelFormat: MTLPixelFormat
        let colorSpace: CGColorSpace?
        let edrMetadata: CAEDRMetadata?
        if isHDR {
            if picture.processing.toneMapping == .vidcore {
                pixelFormat = .rgba16Float
                colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                edrMetadata = nil
            } else {
                pixelFormat = .bgr10a2Unorm
                if isHLG {
                    colorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
                    edrMetadata = .hlg
                } else {
                    let minNits = max(info.masteringDisplayMinLuminance ?? 0.0001, 0.0001)
                    let maxNits = max(
                        info.masteringDisplayMaxLuminance ?? info.contentPeakNits,
                        100.0
                    )
                    colorSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
                    edrMetadata = .hdr10(
                        minLuminance: minNits, maxLuminance: maxNits, opticalOutputScale: 10000
                    )
                }
            }
        } else {
            pixelFormat = .bgra8Unorm
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            edrMetadata = nil
        }

        let formatChanged = surface.pixelFormat != pixelFormat
        if formatChanged { surface.pixelFormat = pixelFormat }
        if surface.wantsExtendedDynamicRangeContent != isHDR {
            surface.wantsExtendedDynamicRangeContent = isHDR
        }
        if surface.colorspace != colorSpace { surface.colorspace = colorSpace }
        if surface.edrMetadata != edrMetadata { surface.edrMetadata = edrMetadata }
        return formatChanged
    }

    private func updateDrawableSize() {
        guard let scale = backingScale, bounds.width > 0, bounds.height > 0 else { return }
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if surface.drawableSize != size {
            surface.contentsScale = scale
            surface.drawableSize = size
            idleRefreshes = 2
            refreshLink?.isPaused = false
        }
    }

    nonisolated func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        // The display link is installed on the main run loop, where the update is used.
        nonisolated(unsafe) let update = update
        MainActor.assumeIsolated {
            drawFrame(into: update.drawable)
        }
    }

    private func drawFrame(into drawable: CAMetalDrawable) {
        guard !renderInFlight.withLock({ $0 }) else { return }
        if !isPlaying && !isSeeking {
            idleRefreshes -= 1
            if idleRefreshes <= 0 { refreshLink?.isPaused = true }
        }

        guard let engine, let player, let info = player.videoInfo else { return }
        let picture = player.pictureAdjustments
        if configureSurface(for: info, picture: picture) || drawable.texture.pixelFormat != surface.pixelFormat {
            idleRefreshes = max(idleRefreshes, 2)
            refreshLink?.isPaused = false
            return
        }
        // Mirror the picture on screen; `currentFrame` misses scrub previews, so only use as fallback.
        guard let frame = player.renderer?.thumbnailFrame ?? player.currentFrame
        else { return }
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let geometry = player.effectiveDisplayGeometry
        let hints = VideoColorHints(info)
        let headroom = surface.wantsExtendedDynamicRangeContent
            ? Float(edrHeadroom) : 1
        let displayPeakNits = max(1, headroom) * ToneMapping.sdrPeakNits
        let key = RenderKey(
            buffer: ObjectIdentifier(frame.pixelBuffer), timestamp: frame.presentationTime,
            size: size, geometry: geometry, hints: hints, picture: picture,
            peakNits: Int(displayPeakNits.rounded()), colorSpace: surface.colorspace?.name
        )
        guard key != lastRender else { return }

        let target = RenderTarget(
            texture: drawable.texture, displayPeakNits: displayPeakNits,
            colorSpace: surface.colorspace, fillsViewport: true
        )
        guard let command = engine.render(
            frame, to: target, geometry: geometry, hints: hints, picture: picture
        ) else { return }

        renderInFlight.withLock { $0 = true }
        lastRender = key
        command.addCompletedHandler { [renderInFlight] _ in
            renderInFlight.withLock { $0 = false }
        }
        command.present(drawable)
        command.commit()
    }
}
