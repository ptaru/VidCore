import AVKit
import SwiftUI

/// Borrows the controller's long-lived picker: deallocating it ends an active AirPlay route.
struct RoutePickerButton: NSViewRepresentable {
    let controller: AirPlayController

    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = controller.routePickerView!
        // A previous host may still be fading out.
        picker.removeFromSuperview()
        return picker
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        if nsView.player !== controller.avPlayer {
            nsView.player = controller.avPlayer
        }
    }
}
