import SwiftUI

extension View {
    /// Draws the playback chrome's Liquid Glass behind this view. Apply it to the content itself,
    /// not a `background` layer, so interactive glass receives pointer events; `hidden` keeps the content without the glass.
    @ViewBuilder
    public func playbackControlBackground<S: Shape>(
        in shape: S,
        clear: Bool = false,
        interactive: Bool = false,
        hidden: Bool = false
    ) -> some View {
        if #available(macOS 26.0, *) {
            let glass: Glass = clear ? .clear.tint(.gray.opacity(0.32)) : .regular.tint(.black.opacity(0.25))
            glassEffect(hidden ? .identity : glass.interactive(interactive), in: shape)
        } else {
            background(.ultraThinMaterial.opacity(hidden ? 0 : 1), in: shape)
        }
    }
}
