import AppKit
import OSLog
import SwiftUI
import VidCoreEngine
import VisionKit

/// Analyses the currently paused video frame with VisionKit and overlays native
/// Live Text selection, data detectors, and context menus over the video rect.
struct PausedVideoLiveTextOverlay: View {
    private static let analyzer = ImageAnalyzer()
    private static let logger = Logger(subsystem: "com.vidcore.app", category: "LiveText")

    let player: MediaPlayer
    var onRequestPlayPause: (() -> Void)?
    var onSelectionCleared: (() -> Void)?
    var appendContextMenuItems: ((NSMenu) -> Void)?

    static func isSuppressed(for viewModel: PlayerViewModel) -> Bool {
        if viewModel.isScrubbing || viewModel.isTrackpadScrubbing || viewModel.isKeySeeking
            || viewModel.isKeyFrameStepping || viewModel.isTrimming
            || viewModel.discMenuOverlay != nil || viewModel.player.isSelectingWatermarkRegion {
            return true
        }
        if case .split = viewModel.player.pictureAdjustments.comparison {
            return true
        }
        return false
    }

    struct PausedFrameAnalysis {
        let analysis: ImageAnalysis
        let image: CGImage
    }

    @State private var frameAnalysis: PausedFrameAnalysis?

    private struct AnalysisKey: Equatable {
        let sourceURL: URL?
        let currentTime: Double
        let geometry: VideoGeometryOverrides
        let aspectRatio: Double
        let videoTrackID: Int?
        let cropBlackBars: Bool
        let subtitleTrackIndex: Int
        let secondarySubtitleTrackIndex: Int
        let subtitleDelay: Double
        let secondarySubtitleDelay: Double
        let subtitleAppearance: SubtitleAppearance
        let secondarySubtitleAppearance: SubtitleAppearance
    }

    private var analysisKey: AnalysisKey {
        AnalysisKey(
            sourceURL: player.sourceURL,
            currentTime: player.currentTime,
            geometry: player.geometryOverrides,
            aspectRatio: player.effectiveDisplayAspectRatio,
            videoTrackID: player.selectedVideoTrackID,
            cropBlackBars: player.pictureAdjustments.processing.cropBlackBars,
            subtitleTrackIndex: player.selectedSubtitleTrackIndex,
            secondarySubtitleTrackIndex: player.selectedSecondarySubtitleTrackIndex,
            subtitleDelay: player.subtitleDelay,
            secondarySubtitleDelay: player.secondarySubtitleDelay,
            subtitleAppearance: player.subtitleAppearance,
            secondarySubtitleAppearance: player.secondarySubtitleAppearance
        )
    }

    var body: some View {
        let aspect = player.effectiveDisplayAspectRatio
        if ImageAnalyzer.isSupported, aspect.isFinite, aspect > 0 {
            LiveTextOverlayRepresentable(
                frameAnalysis: frameAnalysis,
                onRequestPlayPause: onRequestPlayPause,
                onSelectionCleared: onSelectionCleared,
                appendContextMenuItems: appendContextMenuItems
            )
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: analysisKey) {
                frameAnalysis = nil
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                guard let screenshot = await player.captureScreenshot(
                    includeSubtitles: true,
                    includeTextSubtitles: false
                ) else {
                    Self.logger.debug("Live Text capture returned nil at \(player.currentTime, format: .fixed(precision: 3))s")
                    return
                }
                guard !Task.isCancelled else { return }

                let cgImage = screenshot.sdrImage ?? screenshot.image
                let config = ImageAnalyzer.Configuration([.text, .machineReadableCode, .visualLookUp])
                do {
                    let result = try await Self.analyzer.analyze(cgImage, orientation: .up, configuration: config)
                    guard !Task.isCancelled else { return }
                    let hasResults = result.hasResults(for: [.text, .machineReadableCode, .visualLookUp])
                    Self.logger.debug("Live Text analyzed \(cgImage.width)x\(cgImage.height) at \(player.currentTime, format: .fixed(precision: 3))s: hasResults=\(hasResults)")
                    frameAnalysis = PausedFrameAnalysis(analysis: result, image: cgImage)
                } catch {
                    if !(error is CancellationError) {
                        Self.logger.debug("Live Text analysis failed: \(error.localizedDescription)")
                    }
                }
            }
            .onDisappear {
                frameAnalysis = nil
                onSelectionCleared?()
            }
        }
    }
}

private struct LiveTextOverlayRepresentable: NSViewRepresentable {
    let frameAnalysis: PausedVideoLiveTextOverlay.PausedFrameAnalysis?
    let onRequestPlayPause: (() -> Void)?
    let onSelectionCleared: (() -> Void)?
    let appendContextMenuItems: ((NSMenu) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onRequestPlayPause: onRequestPlayPause,
            onSelectionCleared: onSelectionCleared,
            appendContextMenuItems: appendContextMenuItems
        )
    }

    func makeNSView(context: Context) -> LiveTextContainerView {
        let view = LiveTextContainerView()
        view.overlayView.delegate = context.coordinator
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: LiveTextContainerView, context: Context) {
        context.coordinator.onRequestPlayPause = onRequestPlayPause
        context.coordinator.onSelectionCleared = onSelectionCleared
        context.coordinator.appendContextMenuItems = appendContextMenuItems
        view.setAnalysis(frameAnalysis)
    }

    static func dismantleNSView(_ view: LiveTextContainerView, coordinator: Coordinator) {
        view.setAnalysis(nil)
        view.overlayView.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, ImageAnalysisOverlayViewDelegate {
        var onRequestPlayPause: (() -> Void)?
        var onSelectionCleared: (() -> Void)?
        var appendContextMenuItems: ((NSMenu) -> Void)?
        private var hadActiveSelection = false

        init(
            onRequestPlayPause: (() -> Void)?,
            onSelectionCleared: (() -> Void)?,
            appendContextMenuItems: ((NSMenu) -> Void)?
        ) {
            self.onRequestPlayPause = onRequestPlayPause
            self.onSelectionCleared = onSelectionCleared
            self.appendContextMenuItems = appendContextMenuItems
        }

        func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
            CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        func overlayView(
            _ overlayView: ImageAnalysisOverlayView,
            shouldBeginAt point: CGPoint,
            forAnalysisType analysisType: ImageAnalysisOverlayView.InteractionTypes
        ) -> Bool {
            // Keep left-click/drag for text selection and window dragging; allow subject lifting on context-menu clicks only.
            if analysisType.contains(.imageSubject),
               !LiveTextContainerView.isContextMenuEvent(NSApp.currentEvent) {
                return false
            }
            return true
        }

        func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Space (keyCode 49): resume playback rather than letting the overlay swallow it.
            if event.keyCode == 49 && modifiers.isEmpty {
                onRequestPlayPause?()
                return false
            }
            // Escape (keyCode 53): clear active selection and restore focus to the player.
            if event.keyCode == 53 && modifiers.isEmpty {
                if overlayView.hasActiveTextSelection {
                    overlayView.resetSelection()
                    onSelectionCleared?()
                    return true
                }
                return false
            }
            if !modifiers.contains(.command) && !overlayView.hasActiveTextSelection {
                return false
            }
            return true
        }

        func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
            let hasSelection = overlayView.hasActiveTextSelection
            if hadActiveSelection && !hasSelection {
                onSelectionCleared?()
            }
            hadActiveSelection = hasSelection
        }

        func overlayView(
            _ overlayView: ImageAnalysisOverlayView,
            updatedMenuFor menu: NSMenu,
            for event: NSEvent,
            at point: CGPoint
        ) -> NSMenu {
            appendContextMenuItems?(menu)
            return menu
        }
    }
}

/// Hosts `ImageAnalysisOverlayView` and passes through pointer events on non-text regions
/// so window dragging, single/double click, and player context menus continue to work.
final class LiveTextContainerView: NSView {
    let overlayView = ImageAnalysisOverlayView()
    private let trackingImageView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isShowingIBeam = false

    static func isContextMenuEvent(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        if event.type == .rightMouseDown { return true }
        return event.type == .leftMouseDown && event.modifierFlags.contains(.control)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        trackingImageView.imageScaling = .scaleAxesIndependently
        trackingImageView.alphaValue = 0
        trackingImageView.isEditable = false
        trackingImageView.autoresizingMask = [.width, .height]
        trackingImageView.frame = bounds
        addSubview(trackingImageView)

        overlayView.trackingImageView = trackingImageView
        overlayView.preferredInteractionTypes = [.textSelection, .dataDetectors, .imageSubject, .visualLookUp]
        overlayView.isSupplementaryInterfaceHidden = true
        overlayView.autoresizingMask = [.width, .height]
        overlayView.frame = bounds
        addSubview(overlayView)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setAnalysis(_ frameAnalysis: PausedVideoLiveTextOverlay.PausedFrameAnalysis?) {
        // Avoid reassigning identical analysis objects, which would reset an active selection.
        guard overlayView.analysis !== frameAnalysis?.analysis else { return }
        if let frameAnalysis {
            trackingImageView.image = NSImage(
                cgImage: frameAnalysis.image,
                size: NSSize(width: frameAnalysis.image.width, height: frameAnalysis.image.height)
            )
            overlayView.analysis = frameAnalysis.analysis
            overlayView.beginSubjectAnalysisIfNecessary()
            overlayView.setContentsRectNeedsUpdate()
            overlayView.needsLayout = true
            if let window {
                overlayView.layoutSubtreeIfNeeded()
                updateCursor(atWindowPoint: window.mouseLocationOutsideOfEventStream)
            }
        } else {
            overlayView.analysis = nil
            trackingImageView.image = nil
            resetCursorIfNeeded()
        }
    }

    override func layout() {
        super.layout()
        trackingImageView.frame = bounds
        overlayView.frame = bounds
        overlayView.setContentsRectNeedsUpdate()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            resetCursorIfNeeded()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateCursor(atWindowPoint: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateCursor(atWindowPoint: event.locationInWindow)
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        resetCursorIfNeeded()
    }

    private func updateCursor(atWindowPoint windowPoint: NSPoint) {
        guard overlayView.analysis != nil,
              let window,
              window.isKeyWindow,
              let hit = window.contentView?.hitTest(windowPoint),
              hit.isDescendant(of: self)
        else {
            resetCursorIfNeeded()
            return
        }
        let localPoint = overlayView.convert(windowPoint, from: nil)
        guard overlayView.bounds.contains(localPoint) else {
            resetCursorIfNeeded()
            return
        }
        let itemPoint = overlayView.isFlipped
            ? localPoint
            : CGPoint(x: localPoint.x, y: overlayView.bounds.height - localPoint.y)
        if overlayView.hasText(at: itemPoint) {
            NSCursor.iBeam.set()
            isShowingIBeam = true
        } else {
            resetCursorIfNeeded()
        }
    }

    private func resetCursorIfNeeded() {
        guard isShowingIBeam else { return }
        isShowingIBeam = false
        NSCursor.arrow.set()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0, overlayView.analysis != nil else { return nil }
        let localPoint = overlayView.convert(point, from: superview)
        guard overlayView.bounds.contains(localPoint) else { return nil }
        let selfPoint = convert(point, from: superview)
        if Self.isContextMenuEvent(NSApp.currentEvent) {
            return overlayView.hitTest(selfPoint)
        }
        // `ImageAnalysisOverlayView.isFlipped` is false (bottom-left AppKit coordinates),
        // but `hasText(at:)` / `hasDataDetector(at:)` expect top-left coordinates.
        let itemPoint = overlayView.isFlipped
            ? localPoint
            : CGPoint(x: localPoint.x, y: overlayView.bounds.height - localPoint.y)
        guard hasNearbyTextOrDataDetector(at: itemPoint) || overlayView.hasActiveTextSelection else {
            return nil
        }
        return overlayView.hitTest(selfPoint)
    }

    private func hasNearbyTextOrDataDetector(at point: CGPoint) -> Bool {
        if overlayView.hasText(at: point) || overlayView.hasDataDetector(at: point) { return true }
        let margin: CGFloat = 6
        let offsets: [(CGFloat, CGFloat)] = [
            (-margin, 0), (margin, 0), (0, -margin), (0, margin)
        ]
        let bounds = overlayView.bounds
        return offsets.contains { dx, dy in
            let candidate = CGPoint(x: point.x + dx, y: point.y + dy)
            return bounds.contains(candidate)
                && (overlayView.hasText(at: candidate) || overlayView.hasDataDetector(at: candidate))
        }
    }
}
