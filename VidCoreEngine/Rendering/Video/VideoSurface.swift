#if os(iOS)
import UIKit
import QuartzCore

public final class VideoSurface: UIView, DisplayLinkSource {
    let presenter = MetalVideoPresenter()
    public private(set) lazy var output = VideoPresentationTarget(metal: presenter)
    private let metalView = UIView()
    private let nativeView = UIView()

    public init() {
        super.init(frame: .zero)
        backgroundColor = .black
        // A zoomed picture overflows the view; keep it off the surrounding UI.
        clipsToBounds = true
        metalView.isUserInteractionEnabled = false
        nativeView.isUserInteractionEnabled = false
        nativeView.backgroundColor = .black
        metalView.layer.addSublayer(presenter.layer)
        // A sibling above Metal, so it can also sit underneath it as the PiP standby
        // (and keep AVKit's indicator view inside `nativeView` behind `metalView`).
        nativeView.layer.addSublayer(output.nativeViewport)
        addSubview(metalView)
        addSubview(nativeView)
        output.nativeOrderLayer = nativeView.layer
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
        metalView.frame = bounds
        nativeView.frame = bounds
        presenter.layer.frame = metalView.bounds
        presenter.updateDrawableSize(bounds.size, scale: traitCollection.displayScale)
        output.layout(in: nativeView.bounds)
        CATransaction.commit()
    }
}
#endif
