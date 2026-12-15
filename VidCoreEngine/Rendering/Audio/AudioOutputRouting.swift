import CoreAudio
import Foundation
import os

/// An audio device with at least one output stream.
public struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    /// Persistent Core Audio UID.
    public let id: String
    public let name: String
    let objectID: AudioObjectID
}

/// The chosen device is remembered by UID and survives reconnection and relaunch. While it is
/// missing, playback follows the system default and returns to it when it reappears. Renderers
/// observe `didChangeNotification` on selection, device-list or default-device changes.
public enum AudioOutputRouting {
    public static let didChangeNotification = Notification.Name("AudioOutputRoutingDidChange")
    public static let didWakeNotification = Notification.Name("AudioOutputRoutingDidWake")
    static let preferenceKey = "AudioOutputDeviceUID"

    private static let listening = OSAllocatedUnfairLock(initialState: false)
    private static let listenerQueue = DispatchQueue(label: "com.player.AudioOutputRouting")

    /// UID of the chosen device, or nil to follow the system default.
    public static var preferredDeviceUID: String? {
        get { UserDefaults.standard.string(forKey: preferenceKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: preferenceKey)
            postChange()
        }
    }

    /// Devices that can play audio, in Core Audio's order.
    public static func outputDevices() -> [AudioOutputDevice] {
        startListening()
        let ids: [AudioObjectID] = array(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)
        return ids.compactMap { id in
            let streams: [AudioStreamID] = array(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
            guard !streams.isEmpty, let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            // Skip hidden devices, and the private aggregate AVAudioEngine creates in this process.
            let hidden: [UInt32] = array(id, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal)
            guard hidden.first ?? 0 == 0, !uid.hasPrefix("CADefaultDeviceAggregate") else { return nil }
            return AudioOutputDevice(id: uid, name: string(id, kAudioObjectPropertyName) ?? uid, objectID: id)
        }
    }

    /// The device audio should go to now: the chosen one if present, otherwise the system default.
    public static func effectiveOutputDevice() -> AudioOutputDevice? {
        startListening()
        let devices = outputDevices()
        if let uid = preferredDeviceUID, let chosen = devices.first(where: { $0.id == uid }) {
            return chosen
        }
        let defaults: [AudioObjectID] = array(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal)
        guard let id = defaults.first, id != kAudioObjectUnknown else { return nil }
        return devices.first { $0.objectID == id }
    }

    /// UID to give AVSampleBufferAudioRenderer. Its setter rejects nil, so the system default is
    /// named explicitly; the default-device listener re-points renderers when it changes.
    static func rendererDeviceUID() -> String? {
        effectiveOutputDevice()?.id
    }

    /// Watches the device list and the system default, once per process.
    static func startListening() {
        let first = listening.withLock { started -> Bool in
            defer { started = true }
            return !started
        }
        guard first else { return }
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, listenerQueue
            ) { _, _ in postChange() }
        }
    }

    private static func postChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else {
            return nil
        }
        return value.takeRetainedValue() as String
    }

    static func array<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope
    ) -> [T] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let capacity = size
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, storage) == noErr else { return [] }
        guard size <= capacity else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        return (0..<count).map { storage.load(fromByteOffset: $0 * MemoryLayout<T>.stride, as: T.self) }
    }
}
