import SwiftUI
import VidCoreEngine

enum PlaybackTool: Hashable {
    case disc, airPlay, pictureInPicture

    var accessibilityLabel: String {
        switch self {
        case .disc: "Disc"
        case .airPlay: "AirPlay"
        case .pictureInPicture: "Picture in Picture"
        }
    }

    func symbol() -> String {
        switch self {
        case .disc: "opticaldisc"
        case .airPlay: "airplay.video"
        case .pictureInPicture: "pip.enter"
        }
    }
}

struct PlaybackToolGlyph: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: PlayerControlsMetrics.toolGlyphSize, weight: .medium))
            .frame(width: PlayerControlsMetrics.toolButtonSize, height: PlayerControlsMetrics.toolButtonSize)
            .contentShape(Rectangle())
    }
}

struct PlayerToolButton: View {
    let help: String
    let symbol: String
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            PlaybackToolGlyph(symbol: symbol)
                .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.foreground))
        }
        .buttonStyle(.playerControl)
        .help(help)
        .accessibilityLabel(help)
    }
}

#if os(macOS)
struct AirPlayRouteButton: View {
    let controller: AirPlayController
    var symbol = PlaybackTool.airPlay.symbol()
    var size = PlayerControlsMetrics.toolButtonSize
    var activeStyle = AnyShapeStyle(.tint)
    var idleStyle = AnyShapeStyle(.foreground)

    var body: some View {
        RoutePickerButton(controller: controller)
            .id(ObjectIdentifier(controller))
            .frame(width: size, height: size)
            .overlay {
                PlaybackToolGlyph(symbol: symbol)
                    .foregroundStyle(controller.isActive ? activeStyle : idleStyle)
                    .opacity(controller.isRoutePickerPressed ? PlayerControlButtonStyle.pressedOpacity : 1)
                    .allowsHitTesting(false)
            }
            .help("AirPlay")
            .accessibilityLabel("AirPlay")
    }
}
#endif
