import OSLog
import SwiftUI
import UIKit
import VidCoreEngine
import VisionKit

/// Analyses the currently paused video frame with VisionKit and attaches a native
/// `ImageAnalysisInteraction` for Live Text, data detectors, subject lifting, and Visual Look Up.
struct PhoneLiveTextOverlay: View {
    private static let analyzer = ImageAnalyzer()
    private static let logger = Logger(subsystem: "com.vidcore.app", category: "LiveText")

    struct PausedFrameAnalysis {
        let analysis: ImageAnalysis
        let image: CGImage
    }

    let player: MediaPlayer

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
            PhoneLiveTextRepresentable(frameAnalysis: frameAnalysis)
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
                }
        }
    }
}

private struct PhoneLiveTextRepresentable: UIViewRepresentable {
    let frameAnalysis: PhoneLiveTextOverlay.PausedFrameAnalysis?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PhoneLiveTextContainerView {
        let view = PhoneLiveTextContainerView()
        context.coordinator.contentView = view.backingImageView
        view.interaction.delegate = context.coordinator
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: PhoneLiveTextContainerView, context: Context) {
        context.coordinator.contentView = view.backingImageView
        view.setAnalysis(frameAnalysis)
    }

    static func dismantleUIView(_ view: PhoneLiveTextContainerView, coordinator: Coordinator) {
        view.setAnalysis(nil)
        view.interaction.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, ImageAnalysisInteractionDelegate {
        weak var contentView: UIView?

        func contentsRect(for interaction: ImageAnalysisInteraction) -> CGRect {
            CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        func contentView(for interaction: ImageAnalysisInteraction) -> UIView? {
            contentView
        }

        func presentingViewController(for interaction: ImageAnalysisInteraction) -> UIViewController? {
            var responder: UIResponder? = interaction.view
            while let current = responder {
                if let viewController = current as? UIViewController {
                    return viewController
                }
                responder = current.next
            }
            return nil
        }
    }
}

/// Hosts `ImageAnalysisInteraction` over a hidden `UIImageView` and passes through touches
/// on non-interactive regions so taps, scrubs, and pinches continue to reach the player.
final class PhoneLiveTextContainerView: UIView {
    let backingImageView = UIImageView()
    let interaction = ImageAnalysisInteraction()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        backingImageView.contentMode = .scaleToFill
        backingImageView.alpha = 0
        backingImageView.isUserInteractionEnabled = false
        backingImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backingImageView.frame = bounds
        addSubview(backingImageView)

        interaction.preferredInteractionTypes = [.textSelection, .dataDetectors, .imageSubject, .visualLookUp]
        interaction.isSupplementaryInterfaceHidden = true
        addInteraction(interaction)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setAnalysis(_ frameAnalysis: PhoneLiveTextOverlay.PausedFrameAnalysis?) {
        guard interaction.analysis !== frameAnalysis?.analysis else { return }
        if let frameAnalysis {
            backingImageView.image = UIImage(cgImage: frameAnalysis.image)
            interaction.analysis = frameAnalysis.analysis
            interaction.setContentsRectNeedsUpdate()
            setNeedsLayout()
        } else {
            interaction.analysis = nil
            backingImageView.image = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backingImageView.frame = bounds
        interaction.setContentsRectNeedsUpdate()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0, interaction.analysis != nil, bounds.contains(point) else {
            return nil
        }
        guard hasNearbyInteractiveItem(at: point) || interaction.hasActiveTextSelection else {
            return nil
        }
        return super.hitTest(point, with: event)
    }

    private func hasNearbyInteractiveItem(at point: CGPoint) -> Bool {
        if interaction.hasInteractiveItem(at: point) { return true }
        let margin: CGFloat = 8
        let offsets: [(CGFloat, CGFloat)] = [
            (-margin, 0), (margin, 0), (0, -margin), (0, margin)
        ]
        return offsets.contains { dx, dy in
            let candidate = CGPoint(x: point.x + dx, y: point.y + dy)
            return bounds.contains(candidate) && interaction.hasInteractiveItem(at: candidate)
        }
    }
}
