import SwiftUI
import UIKit
import VidCoreEngine
import VisionKit

struct PhoneLiveTextOverlay: View {
    let player: MediaPlayer

    var body: some View {
        LiveTextAnalysisOverlay(player: player) { frameAnalysis in
            PhoneLiveTextRepresentable(frameAnalysis: frameAnalysis)
        }
    }
}

private struct PhoneLiveTextRepresentable: UIViewRepresentable {
    let frameAnalysis: LiveTextFrameAnalysis?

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

/// Hosts `ImageAnalysisInteraction` over a hidden image view and passes non-interactive touches through.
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

    func setAnalysis(_ frameAnalysis: LiveTextFrameAnalysis?) {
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
