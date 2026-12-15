import CoreAudio
import Foundation

/// Snapshot of the effective output, including changes that preserve the device UID.
struct SpatialOutputRoute: Equatable, Sendable {
    let device: AudioObjectID
    let uid: String
    let sampleRate: Double
    let layoutTag: AudioChannelLayoutTag?

    static func current() -> Self? {
        guard let output = AudioOutputRouting.effectiveOutputDevice() else { return nil }
        let rates: [Float64] = AudioOutputRouting.array(
            output.objectID, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal)
        // The preferred channel layout is variable length. Only its leading tag
        // identifies an explicit Atmos layout. A channel count alone is ambiguous.
        let layout: [UInt32] = AudioOutputRouting.array(
            output.objectID, kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput)
        return Self(device: output.objectID, uid: output.id, sampleRate: rates.first ?? 0,
                    layoutTag: layout.first)
    }
}

/// Lifetime follows one spatial session. The worker discards queued callbacks
/// from older sessions before acting on a device or wake notification.
final class SpatialRouteObservation {
    private let queue = DispatchQueue(label: "com.player.SpatialRouteObservation")
    private var tokens: [NSObjectProtocol] = []
    private let device: AudioObjectID?
    private let listener: AudioObjectPropertyListenerBlock
    private var addresses: [AudioObjectPropertyAddress] = []

    init(device: AudioObjectID?, notify: @escaping @Sendable (Bool) -> Void) {
        self.device = device
        listener = { _, _ in notify(false) }
        for name in [AudioOutputRouting.didChangeNotification, AudioOutputRouting.didWakeNotification] {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
                notify(note.name == AudioOutputRouting.didWakeNotification)
            })
        }
        guard let device else { return }
        for (selector, scope) in [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput)
        ] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                     mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListenerBlock(device, &address, queue, listener) == noErr {
                addresses.append(address)
            }
        }
    }

    deinit {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        guard let device else { return }
        for var address in addresses {
            AudioObjectRemovePropertyListenerBlock(device, &address, queue, listener)
        }
    }
}
