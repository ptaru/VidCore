import SwiftUI

/// Lays out leading, centre and trailing controls; centre slides aside rather than overlapping.
struct CentredControlsLayout: Layout {
    var gap: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let natural = sizes.reduce(0) { $0 + $1.width } + gap * CGFloat(max(subviews.count - 1, 0))
        return CGSize(width: proposal.width ?? natural, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let centre = subviews[1].sizeThatFits(.unspecified)
        let trailing = subviews[2].sizeThatFits(.unspecified)
        let leadingRoom = max(0, bounds.width - centre.width - trailing.width - 2 * gap)
        let leading = subviews[0].sizeThatFits(ProposedViewSize(width: leadingRoom, height: bounds.height))

        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: leadingRoom, height: bounds.height))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: ProposedViewSize(trailing))
        let lowest = bounds.minX + leading.width + gap
        let highest = bounds.maxX - trailing.width - gap - centre.width
        let x = min(max(bounds.midX - centre.width / 2, lowest), max(highest, lowest))
        subviews[1].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(centre))
    }
}
