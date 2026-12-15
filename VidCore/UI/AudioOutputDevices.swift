import Foundation
import Observation
import VidCoreEngine

@MainActor
@Observable
final class AudioOutputDevices {
    static let shared = AudioOutputDevices()

    private(set) var devices: [AudioOutputDevice] = []
    /// UID of the chosen device; nil follows the system default.
    private(set) var selectedUID: String?
    /// Device actually in use (default, or fallback if the chosen one is missing).
    private(set) var activeUID: String?

    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        refresh()
        observer = NotificationCenter.default.addObserver(
            forName: AudioOutputRouting.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func select(_ uid: String?) {
        AudioOutputRouting.preferredDeviceUID = uid
        refresh()
    }

    var isSelectionMissing: Bool {
        guard let selectedUID else { return false }
        return !devices.contains { $0.id == selectedUID }
    }

    private func refresh() {
        devices = AudioOutputRouting.outputDevices()
        selectedUID = AudioOutputRouting.preferredDeviceUID
        activeUID = AudioOutputRouting.effectiveOutputDevice()?.id
    }
}
