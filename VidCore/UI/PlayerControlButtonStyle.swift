import SwiftUI

struct PlayerControlButtonStyle: ButtonStyle {
    /// Opacity while pressed; RoutePickerButton's overlay matches it.
    static let pressedOpacity = 0.5

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? Self.pressedOpacity : 1)
    }
}

extension ButtonStyle where Self == PlayerControlButtonStyle {
    static var playerControl: PlayerControlButtonStyle { PlayerControlButtonStyle() }
}
