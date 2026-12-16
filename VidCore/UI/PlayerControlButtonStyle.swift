import SwiftUI

struct PlayerControlButtonStyle: ButtonStyle {
    /// Opacity while pressed; RoutePickerButton's overlay matches it.
    static let pressedOpacity = 0.5

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? Self.pressedOpacity : 1)
        #if os(iOS)
            // The iPadOS pointer morphs into a platter behind the control and follows the pointer.
            // Fingers never see it.
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
            .hoverEffect(.highlight)
        #endif
    }
}

extension ButtonStyle where Self == PlayerControlButtonStyle {
    static var playerControl: PlayerControlButtonStyle { PlayerControlButtonStyle() }
}
