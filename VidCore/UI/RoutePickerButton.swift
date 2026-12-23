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
        // A cast handed to the next playlist item takes its picker along: leave that one's route alone.
        if nsView === controller.routePickerView, nsView.player !== controller.avPlayer {
            nsView.player = controller.avPlayer
        }
    }
}
