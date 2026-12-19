// Sends IEC 61937 bitstreams (AC-3, E-AC-3, TrueHD in MAT) to an HDMI receiver.

import AVFoundation
import CoreAudio
import Foundation
import os

/// The audio stream a bitstream output is asked to carry.
/// Sendable: `config` is not mutated after it is built.
public struct BitstreamSource: @unchecked Sendable, Equatable {
    public let streamIndex: Int
    public let codecName: String
    /// E-AC-3 with Joint Object Coding (Dolby Atmos).
    public let isAtmos: Bool
    let config: [String: Any]

    public static func == (lhs: BitstreamSource, rhs: BitstreamSource) -> Bool {
        lhs.streamIndex == rhs.streamIndex && lhs.codecName == rhs.codecName && lhs.isAtmos == rhs.isAtmos
    }

    /// Codecs the receiver can be sent untouched.
    static let codecs: Set<String> = ["ac3", "eac3", "truehd"]
}

#if os(macOS)
/// Sends IEC 61937 bitstreams to the default HDMI receiver over HDMI. Takes the device
/// exclusively (hog mode, mixing off) and switches it to the codec's non-PCM format (`cac3`
/// 48 kHz, `cec3`/`cc+3` 192 kHz, `mtc+`/`mtct` 768 kHz) for the IOProc to write FFmpeg spdif
/// bursts. The device clock is master: re-anchor on drift, and close large gaps by dropping
/// stale bursts or writing silence; non-1x rates and mute write silence.
/// Sendable: `session`, `packer`, and `isTerminated` are guarded by `sessionLock`;
/// `revalidate()` (any thread) and the IOProc (Core Audio's thread) touch `state`, under its lock.
/// Lock order when both are held: `sessionLock` before `state`.
public final class BitstreamAudioOutput: @unchecked Sendable {
    public static let preferenceKey = "BitstreamAudioToReceiver"

    /// Whether the user opted into bitstreaming. `PLAYER_BITSTREAM=1` forces it on for testing.
    public static var isEnabledByUser: Bool {
        let forced = ProcessInfo.processInfo.environment["PLAYER_BITSTREAM"] ?? "0"
        return forced == "1" || UserDefaults.standard.bool(forKey: preferenceKey)
    }

    private struct Burst {
        let data: Data
        let presentationTime: Double
        let duration: Double
        var offset = 0
    }

    private struct State {
        var bursts: [Burst] = []
        var isPlaying = false
        var rate = 1.0
        var isMuted = false
        var bytesPerSecond = 0.0
        var lastAnchorNanos: UInt64 = 0
        /// The device went away, stopped being the default, or left our format.
        var isInvalidated = false
        /// The open session's device, stream and format, for `revalidate()` on other threads.
        var route: (device: AudioObjectID, stream: AudioStreamID, format: AudioStreamBasicDescription)?
    }

    private struct Session {
        let device: AudioObjectID
        let stream: AudioStreamID
        let streamIndex: Int
        let originalFormat: AudioStreamBasicDescription
        let restoresMixing: Bool
        let format: AudioStreamBasicDescription
        let source: BitstreamSource
        let latency: Double
        var ioProc: AudioDeviceIOProcID?
        var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    }

    private struct SessionState {
        var session: Session?
        var packer: FFmpegSpdifPacker?
        var isTerminated = false
    }

    private let synchronizer: AVSampleBufferRenderSynchronizer
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let sessionLock = OSAllocatedUnfairLock(uncheckedState: SessionState())
    private let anchorQueue = DispatchQueue(label: "com.player.BitstreamAudioOutput.anchor")
    private let listenerQueue = DispatchQueue(label: "com.player.BitstreamAudioOutput.listener")

    /// Drift tolerated before the clock is re-anchored to the audio.
    private let anchorThreshold = 0.002
    /// Larger offsets are closed by dropping bursts or waiting with silence.
    private let resyncThreshold = 0.1

    private var terminationObserver: NSObjectProtocol?

    init(synchronizer: AVSampleBufferRenderSynchronizer) {
        self.synchronizer = synchronizer
        // Hand the receiver back in its previous format if the app quits mid-playback.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("NSApplicationWillTerminateNotification"), object: nil, queue: nil
        ) { [weak self] _ in self?.terminate() }
    }

    deinit {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        stop()
    }

    /// Four-character code of the physical format in use, for diagnostics.
    var activeFormatName: String? {
        sessionLock.withLockUnchecked { $0.session.map { Self.fourCC($0.format.mFormatID) } }
    }

    var isActive: Bool {
        sessionLock.withLockUnchecked { $0.session != nil }
    }

    /// Whether the session lost its device and the source must be routed again.
    var needsReroute: Bool {
        sessionLock.withLockUnchecked { $0.session != nil } && state.withLock { $0.isInvalidated }
    }

    /// Seconds of packed audio waiting for the device.
    var bufferedDuration: Double {
        state.withLock { state in
            state.bursts.reduce(0) { total, burst in
                total + burst.duration * Double(burst.data.count - burst.offset) / Double(max(burst.data.count, 1))
            }
        }
    }

    // MARK: - Session

    /// Takes the default output device for `source`. Returns false if it offers no matching format.
    func prepare(_ source: BitstreamSource) async -> Bool {
        let shouldContinue = sessionLock.withLockUnchecked { state -> Bool in
            if state.isTerminated { return false }
            if let session = state.session, session.source == source { return false }
            stopLocked(&state)
            return true
        }
        if !shouldContinue {
            return sessionLock.withLockUnchecked {
                !$0.isTerminated && $0.session?.source == source
            }
        }

        guard let device = Self.defaultOutputDevice() else { return false }
        guard let (stream, streamIndex, format) = Self.findFormat(for: source, on: device) else {
            NSLog("BitstreamAudioOutput: %@ offers no %@ format (non-PCM formats: %@); decoding instead",
                  Self.name(of: device), source.codecName, Self.compressedFormatNames(on: device))
            return false
        }
        guard let originalFormat = Self.physicalFormat(of: stream),
            let packer = try? FFmpegSpdifPacker(audioConfig: source.config)
        else { return false }

        guard Self.takeHog(device) else {
            NSLog("BitstreamAudioOutput: another process owns %@", Self.name(of: device))
            return false
        }
        let restoresMixing = Self.setMixing(false, on: device)
        guard await Self.setPhysicalFormat(format, on: stream) else {
            NSLog("BitstreamAudioOutput: %@ refused %@", Self.name(of: device), Self.fourCC(format.mFormatID))
            Self.restore(device: device, stream: stream, format: originalFormat, mixing: restoresMixing)
            return false
        }

        let latencyFrames = Self.uint32(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput)
            + Self.uint32(stream, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal)
        let latency = Double(latencyFrames) / format.mSampleRate
        var newSession = Session(
            device: device, stream: stream, streamIndex: streamIndex, originalFormat: originalFormat,
            restoresMixing: restoresMixing, format: format, source: source, latency: latency)

        let installed = sessionLock.withLockUnchecked { sessionState -> Bool in
            guard !sessionState.isTerminated else { return false }
            stopLocked(&sessionState)
            state.withLock { state in
                state.bursts.removeAll()
                state.bytesPerSecond = format.mSampleRate * Double(format.mBytesPerFrame)
                state.isInvalidated = false
            }
            sessionState.packer = packer

            var procID: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) {
                [weak self] _, _, _, output, outputTime in
                self?.render(into: output, at: outputTime, streamIndex: streamIndex, latency: latency)
            }
            guard status == noErr, let procID, AudioDeviceStart(device, procID) == noErr else {
                if let procID { AudioDeviceDestroyIOProcID(device, procID) }
                sessionState.packer = nil
                return false
            }
            newSession.ioProc = procID
            newSession.listeners = watchDevice(device, stream: stream, format: format)
            sessionState.session = newSession
            state.withLock { $0.route = (device, stream, format) }
            return true
        }
        guard installed else {
            Self.restore(device: device, stream: stream, format: originalFormat, mixing: restoresMixing)
            return false
        }
        NSLog("BitstreamAudioOutput: %@ on %@ at %.0f Hz",
              Self.fourCC(format.mFormatID), Self.name(of: device), format.mSampleRate)
        return true
    }

    /// Releases the device and restores its previous format.
    func stop() {
        sessionLock.withLockUnchecked { stopLocked(&$0) }
    }

    private func terminate() {
        sessionLock.withLockUnchecked {
            $0.isTerminated = true
            stopLocked(&$0)
        }
    }

    private func stopLocked(_ sessionState: inout SessionState) {
        guard let session = sessionState.session else {
            sessionState.packer = nil
            return
        }
        sessionState.session = nil
        state.withLock { $0.route = nil }
        for (object, address, block) in session.listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, listenerQueue, block)
        }
        if let procID = session.ioProc {
            AudioDeviceStop(session.device, procID)
            AudioDeviceDestroyIOProcID(session.device, procID)
        }
        Self.restore(
            device: session.device, stream: session.stream, format: session.originalFormat,
            mixing: session.restoresMixing)
        sessionState.packer = nil
        state.withLock { $0.bursts.removeAll() }
    }

    /// Invalidates the session on output change, device loss (HDMI unplug, receiver power-off) or
    /// format change; the worker then releases the device and routes the source again.
    private func watchDevice(
        _ device: AudioObjectID, stream: AudioStreamID, format: AudioStreamBasicDescription
    ) -> [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] {
        let watched: [(AudioObjectID, AudioObjectPropertySelector)] = [
            (AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
            (device, kAudioDevicePropertyDeviceIsAlive),
            (stream, kAudioStreamPropertyPhysicalFormat),
        ]
        var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
        for (object, selector) in watched {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.deviceChanged(device, stream: stream, format: format) else { return }
                NSLog("BitstreamAudioOutput: %@ changed; routing audio again", Self.name(of: device))
                self.state.withLock { $0.isInvalidated = true }
            }
            if AudioObjectAddPropertyListenerBlock(object, &address, listenerQueue, block) == noErr {
                listeners.append((object, address, block))
            }
        }
        return listeners
    }

    private func deviceChanged(
        _ device: AudioObjectID, stream: AudioStreamID, format: AudioStreamBasicDescription
    ) -> Bool {
        guard Self.defaultOutputDevice() == device, Self.uint32(device, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal) != 0,
            let current = Self.physicalFormat(of: stream)
        else { return true }
        return current.mFormatID != format.mFormatID || current.mSampleRate != format.mSampleRate
    }

    // MARK: - Data

    func enqueue(_ packets: [FFmpegDemuxerPacket]) {
        let bursts: [Burst] = sessionLock.withLockUnchecked { sessionState in
            guard let packer = sessionState.packer else { return [] }
            let bytesPerSecond = state.withLock { $0.bytesPerSecond }
            guard bytesPerSecond > 0 else { return [] }
            var packed: [Burst] = []
            for packet in packets {
                guard let burst = packer.pack(packet), burst.presentationTime.isFinite else { continue }
                packed.append(Burst(
                    data: burst.data, presentationTime: burst.presentationTime,
                    duration: Double(burst.data.count) / bytesPerSecond))
            }
            return packed
        }
        guard !bursts.isEmpty else { return }
        state.withLock { $0.bursts.append(contentsOf: bursts) }
    }

    func flush() {
        sessionLock.withLockUnchecked { sessionState in
            state.withLock { $0.bursts.removeAll() }
            sessionState.packer?.reset()
        }
    }

    func setPlaybackState(isPlaying: Bool, rate: Double) {
        state.withLock { state in
            state.isPlaying = isPlaying
            state.rate = rate
        }
    }

    func setVolume(_ volume: Float) {
        state.withLock { $0.isMuted = volume <= 0 }
    }

    // MARK: - IOProc

    private func render(
        into output: UnsafeMutablePointer<AudioBufferList>, at outputTime: UnsafePointer<AudioTimeStamp>,
        streamIndex: Int, latency: Double
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        for buffer in buffers {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        guard streamIndex < buffers.count, let destination = buffers[streamIndex].mData else { return }
        let capacity = Int(buffers[streamIndex].mDataByteSize)

        // Media time on the playback clock when this buffer reaches the receiver.
        let timebase = synchronizer.timebase
        let hostTime = CMTimeAdd(
            CMClockMakeHostTimeFromSystemUnits(outputTime.pointee.mHostTime),
            CMTime(seconds: latency, preferredTimescale: 1_000_000_000))
        let mediaTime = CMSyncConvertTime(hostTime, from: CMClockGetHostTimeClock(), to: timebase).seconds
        let clockRate = CMTimebaseGetRate(timebase)

        // The lock's closure must be Sendable, so the buffer address goes in as an integer.
        let destinationAddress = UInt(bitPattern: destination)
        let anchor: Double? = state.withLock { state -> Double? in
            guard state.bytesPerSecond > 0, mediaTime.isFinite,
                let destination = UnsafeMutableRawPointer(bitPattern: destinationAddress)
            else { return nil }
            let bytesPerSecond = state.bytesPerSecond
            func position(_ burst: Burst) -> Double {
                burst.presentationTime + Double(burst.offset) / bytesPerSecond
            }

            // Drop whole bursts the clock has already passed, so the demuxer never stalls.
            while let first = state.bursts.first, first.offset == 0,
                first.presentationTime + first.duration < mediaTime - resyncThreshold
            {
                state.bursts.removeFirst()
            }

            let audible = state.isPlaying && state.rate == 1 && clockRate == 1 && !state.isMuted
            guard let first = state.bursts.first else { return nil }  // Underrun: silence.
            if !audible {
                // Keep consuming at clock pace; a burst in progress is finished silently.
                if clockRate != 0, first.offset > 0 { state.bursts.removeFirst() }
                return nil
            }

            let error = position(first) - mediaTime
            if first.offset == 0, error > resyncThreshold { return nil }  // Not due yet.
            var anchor: Double?
            if abs(error) > anchorThreshold {
                let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                if now &- state.lastAnchorNanos > 500_000_000 {
                    state.lastAnchorNanos = now
                    anchor = position(first)
                }
            }

            var written = 0
            while written < capacity, !state.bursts.isEmpty {
                var burst = state.bursts[0]
                let count = min(capacity - written, burst.data.count - burst.offset)
                let offset = burst.offset
                burst.data.withUnsafeBytes { bytes in
                    _ = memcpy(destination.advanced(by: written), bytes.baseAddress!.advanced(by: offset), count)
                }
                written += count
                burst.offset += count
                if burst.offset >= burst.data.count {
                    state.bursts.removeFirst()
                } else {
                    state.bursts[0] = burst
                }
            }
            return anchor
        }

        if let anchor {
            // The audio is the master: move the clock so this burst is on time.
            let synchronizer = self.synchronizer
            anchorQueue.async { [weak self] in
                // Never restart a clock the user just paused or retimed.
                guard let self, synchronizer.rate == 1,
                    self.state.withLock({ $0.isPlaying && $0.rate == 1 })
                else { return }
                synchronizer.setRate(1, time: CMTime(seconds: anchor, preferredTimescale: 1_000_000_000), atHostTime: hostTime)
            }
        }
    }

    // MARK: - Device Helpers

    /// Physical format IDs to try for a source, best first.
    static func formatIDs(for source: BitstreamSource) -> [(AudioFormatID, Double)] {
        switch source.codecName {
        case "ac3":
            return [(fourCC("cac3"), 48000), (fourCC("IAC3"), 48000), (fourCC("iac3"), 48000)]
        case "eac3":
            // A JOC format for plain E-AC-3 makes receivers reset their input repeatedly.
            let atmos = source.isAtmos ? [fourCC("cc+3"), fourCC("cd+3")] : []
            return (atmos + [fourCC("cec3")]).map { ($0, 192000) }
        case "truehd":
            return [(fourCC("mtc+"), 768000), (fourCC("mtct"), 768000)]
        default:
            return []
        }
    }

    private static func findFormat(
        for source: BitstreamSource, on device: AudioObjectID
    ) -> (AudioStreamID, Int, AudioStreamBasicDescription)? {
        let streams: [AudioStreamID] = array(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        for (formatID, sampleRate) in formatIDs(for: source) {
            for (index, stream) in streams.enumerated() {
                let formats: [AudioStreamRangedDescription] =
                    array(stream, kAudioStreamPropertyAvailablePhysicalFormats, kAudioObjectPropertyScopeGlobal)
                if let match = formats.first(where: {
                    $0.mFormat.mFormatID == formatID && $0.mFormat.mSampleRate == sampleRate
                        && $0.mFormat.mChannelsPerFrame == 2
                }) {
                    return (stream, index, match.mFormat)
                }
            }
        }
        return nil
    }

    /// Non-PCM physical formats a device advertises, for diagnostics.
    private static func compressedFormatNames(on device: AudioObjectID) -> String {
        let streams: [AudioStreamID] = array(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        var names: [String] = []
        for stream in streams {
            let formats: [AudioStreamRangedDescription] =
                array(stream, kAudioStreamPropertyAvailablePhysicalFormats, kAudioObjectPropertyScopeGlobal)
            for format in formats.map(\.mFormat) where format.mFormatID != kAudioFormatLinearPCM {
                let name = "\(fourCC(format.mFormatID))@\(Int(format.mSampleRate))x\(format.mChannelsPerFrame)"
                if !names.contains(name) { names.append(name) }
            }
        }
        return names.isEmpty ? "none" : names.joined(separator: ", ")
    }

    /// The current default output device, to notice a switch to a device that may bitstream.
    static var currentOutputDevice: AudioObjectID? { defaultOutputDevice() }

    /// Re-checks the session after an output-selection change. Called on the routing
    /// notification's thread, so it reads the locked `route` rather than `session`.
    func revalidate() {
        guard let route = state.withLock({ $0.route }),
            deviceChanged(route.device, stream: route.stream, format: route.format)
        else { return }
        NSLog("BitstreamAudioOutput: output device changed; routing audio again")
        state.withLock { $0.isInvalidated = true }
    }

    /// The device chosen in Audio > Output Device, or the system default.
    private static func defaultOutputDevice() -> AudioObjectID? {
        AudioOutputRouting.effectiveOutputDevice()?.objectID
    }

    private static func takeHog(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var owner = pid_t(-1)
        var size = UInt32(MemoryLayout<pid_t>.size)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &owner)
        let me = getpid()
        if owner == me { return true }
        guard owner == -1 else { return false }
        owner = me
        guard AudioObjectSetPropertyData(device, &address, 0, nil, size, &owner) == noErr else { return false }
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &owner)
        return owner == me
    }

    private static func releaseHog(_ device: AudioObjectID) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var owner = pid_t(-1)
        var size = UInt32(MemoryLayout<pid_t>.size)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &owner)
        guard owner == getpid() else { return }
        owner = -1
        AudioObjectSetPropertyData(device, &address, 0, nil, size, &owner)
    }

    /// Returns whether mixing was changed and so should be restored later.
    private static func setMixing(_ enabled: Bool, on device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertySupportsMixing, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(device, &address),
            AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue
        else { return false }
        var value: UInt32 = enabled ? 1 : 0
        return AudioObjectSetPropertyData(
            device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    private static func physicalFormat(of stream: AudioStreamID) -> AudioStreamBasicDescription? {
        let formats: [AudioStreamBasicDescription] =
            array(stream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal)
        return formats.first
    }

    /// Sets the format and waits for the device to report it, as the change is asynchronous.
    private static func setPhysicalFormat(_ format: AudioStreamBasicDescription, on stream: AudioStreamID) async -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value = format
        guard AudioObjectSetPropertyData(
            stream, &address, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &value) == noErr
        else { return false }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let current = physicalFormat(of: stream), current.mFormatID == format.mFormatID,
                current.mSampleRate == format.mSampleRate
            {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private static func restore(
        device: AudioObjectID, stream: AudioStreamID, format: AudioStreamBasicDescription, mixing: Bool
    ) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value = format
        AudioObjectSetPropertyData(stream, &address, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &value)
        if mixing { _ = setMixing(true, on: device) }
        releaseHog(device)
    }

    private static func uint32(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope
    ) -> UInt32 {
        let values: [UInt32] = array(object, selector, scope)
        return values.first ?? 0
    }

    private static func array<T>(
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

    private static func name(of device: AudioObjectID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr, let name else {
            return "device \(device)"
        }
        return name.takeRetainedValue() as String
    }

    static func fourCC(_ string: String) -> AudioFormatID {
        string.utf8.reduce(0) { ($0 << 8) | AudioFormatID($1) }
    }

    static func fourCC(_ id: AudioFormatID) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((id >> $0) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii) ?? "\(id)"
    }
}
#endif
