#if os(iOS)
import UIKit
import QuartzCore

public final class VideoSurface: UIView, DisplayLinkSource {
    let presenter = MetalVideoPresenter()
    public private(set) lazy var output = VideoPresentationTarget(metal: presenter)

    public init() {
        super.init(frame: .zero)
        backgroundColor = .black
        // A zoomed picture overflows the view; keep it off the surrounding UI.
        clipsToBounds = true
        layer.addSublayer(presenter.layer)
        // A sibling above Metal, so it can also sit underneath it as the PiP standby.
        layer.addSublayer(output.nativeViewport)
    }

    required init?(coder: NSCoder) { nil }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        presenter.setScreen(window?.windowScene?.screen)
        presenter.setWindowVisible(window != nil)
        if window != nil { presenter.startDisplayLink() } else { presenter.stopDisplayLink() }
        setNeedsLayout()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        presenter.layer.frame = bounds
        presenter.updateDrawableSize(bounds.size, scale: traitCollection.displayScale)
        output.layout(in: bounds)
        CATransaction.commit()
    }
}
#endif
