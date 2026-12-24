import AVFoundation
import Accelerate
import CoreMedia
import Foundation
import os

public struct AudioRendererDiagnostics: Sendable {
    public var automaticFlushes: Int = 0
    public var ptsDiscontinuities: Int = 0
    public var lastDiscontinuityMs: Double = 0
    public var bufferedHeadroomMs: Double = 0
}

public actor SystemAudioRenderer: AudioRendering {
    public nonisolated static var isSupportedInCurrentProcess: Bool {
        // AVSampleBufferAudioRenderer is not supported in app extensions (e.g. QuickLook).
        Bundle.main.bundleURL.pathExtension != "appex"
    }

    public nonisolated static var isForceFallbackEnabled: Bool {
        let value = ProcessInfo.processInfo.environment["VIDCORE_FORCE_AUDIO_ENGINE"] ?? "0"
        return value == "1" || value.lowercased() == "true"
    }

    nonisolated let synchronizer: AVSampleBufferRenderSynchronizer
    /// HDMI bitstream output; idle unless a source has been prepared.
    nonisolated let bitstream: BitstreamAudioOutput
    private nonisolated let atmosRoute = AtmosRoute()
    private(set) var spatialLayout: TrueHDLayout?
    private var spatialFormat: CMAudioFormatDescription?
    private var spatialReplay = SpatialReplay()
    private var spatialObservation: SpatialFlushObservation?
    private var sampleFlushObservation: SpatialFlushObservation?
    #if os(iOS)
    private var sampleRouteObservation: SpatialRouteObservation?
    #endif
    typealias AudioSample = (sample: CMSampleBuffer, voice: CMSampleBuffer?, endTime: Double, bytes: Int)
    var sampleHistory: [AudioSample] = []
    #if os(macOS)
    /// While queued audio is being replaced, a replay waits here so neither undoes the other.
    var isSplittingQueue = false
    var recoversAfterSplit = false
    #endif
    let vocals = KaraokeOutput()
    #if os(iOS)
    nonisolated let karaokeTransport = OSAllocatedUnfairLock(initialState: (playing: false, rate: 1.0))
    #endif
    private var sampleHistoryBytes = 0
    private(set) var replayTask: Task<Void, Never>?
    private var replayID = 0
    /// Samples handed to the next replay task; read and cleared by it on the actor.
    private var replaySamples: [AudioSample] = []
    private var spatialTimeline = 0
    let renderer: AVSampleBufferAudioRenderer?
    #if os(iOS)
    /// Whether `renderer` is off the clock because the music engine plays instead.
    var isRendererRemoved = false
    #endif
    public nonisolated let isEnabled: Bool
    private nonisolated(unsafe) let observers: [NSObjectProtocol]
    private nonisolated let automaticFlushCount = OSAllocatedUnfairLock(initialState: 0)
    private var ptsDiscontinuityCount: Int = 0
    private var lastDiscontinuityMs: Double = 0

    private var cachedFormatDescription: CMAudioFormatDescription?
    private var cachedFormatKey: FormatKey?
    private var cachedInterleavedFormat: AVAudioFormat?
    private var cachedInterleavedFormatKey: FormatKey?

    private let maxCoalesceFrames: AVAudioFrameCount = 2048
    private var pendingBuffer: AVAudioPCMBuffer?
    private var pendingPTS: Double?
    private var pendingFormatKey: FormatKey?
    private var lastEnqueuedEndTime: CMTime?
    private var needsFadeIn = false
    private(set) var flushGeneration: Int = 0
    private let readinessQueue = DispatchQueue(label: "com.player.SystemAudioRenderer.readiness")
    private var readinessWaiters: [(UUID, Int, CheckedContinuation<Bool, Never>)] = []
    /// Set by `setWaitsInterrupted(_:)` while a seek has the worker paused.
    private(set) var waitsInterrupted = false
    private var isRequestingReadiness = false
    private var readinessRequestID: Int = 0

    public init(enabled: Bool = SystemAudioRenderer.isSupportedInCurrentProcess) {
        self.isEnabled = enabled
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let renderer = enabled ? AVSampleBufferAudioRenderer() : nil
        if let renderer {
            renderer.audioTimePitchAlgorithm = .spectral
            // Let multichannel and Atmos (E-AC-3 JOC) streams reach the spatial renderer.
            renderer.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
            synchronizer.addRenderer(renderer)
        }
        self.synchronizer = synchronizer
        let bitstream = BitstreamAudioOutput(synchronizer: synchronizer)
        self.bitstream = bitstream
        self.renderer = renderer
        if let renderer {
            #if os(macOS)
            if let uid = AudioOutputRouting.rendererDeviceUID() {
                renderer.audioOutputDeviceUniqueID = uid
            }
            // Follow Audio > Output Device, and fall back to the default while that device is missing.
            // The renderer's properties are thread-safe; it just isn't annotated Sendable.
            nonisolated(unsafe) weak let weakRenderer = renderer
            let route = atmosRoute
            let routingObserver = NotificationCenter.default.addObserver(
                forName: AudioOutputRouting.didChangeNotification, object: nil, queue: nil
            ) { _ in
                if let renderer = weakRenderer, let uid = AudioOutputRouting.rendererDeviceUID(),
                   renderer.audioOutputDeviceUniqueID != uid {
                    renderer.audioOutputDeviceUniqueID = uid
                    route.route(to: uid)
                }
                bitstream.revalidate()
            }
            #endif
            let flushCounter = self.automaticFlushCount
            let autoFlushObserver = NotificationCenter.default.addObserver(
                forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
                object: renderer,
                queue: nil
            ) { notification in
                let count = flushCounter.withLock { value -> Int in
                    value += 1
                    return value
                }
                let flushTime = (notification.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue
                let timeDesc = flushTime.map { String(format: "%.3fs", $0.seconds) } ?? "unknown"
                NSLog("SystemAudioRenderer: flushed automatically by system (#%d at %@)", count, timeDesc)
            }
            #if os(macOS)
            observers = [routingObserver, autoFlushObserver]
            #else
            observers = [autoFlushObserver]
            #endif
        } else {
            observers = []
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    public var isReadyForMoreMediaData: Bool {
        renderer?.isReadyForMoreMediaData ?? false
    }

    /// The device route and time-pitch processing determine the renderer's preroll.
    var hasKaraokePreroll: Bool {
        #if os(iOS)
        if let engine = vocals.engine { return engine.hasPreroll }
        #endif
        return renderer?.hasSufficientMediaDataForReliablePlaybackStart == true
    }

    /// Returns `false` if interrupted or flushed while waiting.
    public func waitUntilReady() async -> Bool {
        guard let renderer, !waitsInterrupted else { return false }
        if bitstream.isActive {
            return await waitForBitstreamSpace()
        }
        if renderer.isReadyForMoreMediaData {
            return true
        }

        let startGeneration = flushGeneration
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled || flushGeneration != startGeneration || waitsInterrupted {
                    continuation.resume(returning: false)
                    return
                }
                if renderer.isReadyForMoreMediaData {
                    continuation.resume(returning: true)
                    return
                }
                readinessWaiters.append((waiterID, startGeneration, continuation))
                if !isRequestingReadiness {
                    isRequestingReadiness = true
                    readinessRequestID &+= 1
                    let requestID = readinessRequestID
                    renderer.requestMediaDataWhenReady(on: readinessQueue) { [weak self] in
                        guard let self else { return }
                        Task { await self.resolveReadinessWaiters(ready: true, requestID: requestID) }
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelReadinessWaiter(waiterID) }
        }
    }

    private func resolveReadinessWaiters(ready: Bool, requestID: Int? = nil) {
        if let requestID, requestID != readinessRequestID || !isRequestingReadiness {
            return
        }
        if isRequestingReadiness {
            isRequestingReadiness = false
            readinessRequestID &+= 1
            renderer?.stopRequestingMediaData()
        }
        let current = readinessWaiters
        readinessWaiters.removeAll()
        for (_, generation, waiter) in current {
            waiter.resume(returning: ready && generation == flushGeneration)
        }
    }

    private func cancelReadinessWaiter(_ id: UUID) {
        if let index = readinessWaiters.firstIndex(where: { $0.0 == id }) {
            let (_, _, waiter) = readinessWaiters.remove(at: index)
            waiter.resume(returning: false)
        }
        if readinessWaiters.isEmpty && isRequestingReadiness {
            isRequestingReadiness = false
            readinessRequestID &+= 1
            renderer?.stopRequestingMediaData()
        }
    }

    public func setWaitsInterrupted(_ interrupted: Bool) async {
        waitsInterrupted = interrupted
        if interrupted { resolveReadinessWaiters(ready: false) }
    }

    public func flush() async {
        stopSpatial()
        replayTask?.cancel()
        replayTask = nil
        replayID += 1
        replaySamples = []
        sampleHistory.removeAll()
        sampleHistoryBytes = 0
        renderer?.flush()
        vocals.detach(from: synchronizer)
        bitstream.flush()
        pendingBuffer = nil
        pendingPTS = nil
        pendingFormatKey = nil
        lastEnqueuedEndTime = nil
        needsFadeIn = true
        flushGeneration += 1
        resolveReadinessWaiters(ready: false)
    }

    /// Flushes any partially coalesced buffer (e.g. at EOF).
    public func flushPending() async {
        flushPendingIfNeeded()
    }

    /// Latest requested volume; out-of-order actor hops still apply the latest value.
    private nonisolated let requestedVolume = OSAllocatedUnfairLock(initialState: Float(1))

    public nonisolated func setVolume(_ volume: Float) {
        requestedVolume.withLock { $0 = volume }
        Task { await applyRequestedVolume() }
    }

    private func applyRequestedVolume() {
        _setVolume(requestedVolume.withLock { $0 })
    }

    public func enqueue(_ buffer: sending AVAudioPCMBuffer, pts: Double, volume: Float = 1.0) async {
        if let pending = replayTask {
            let generation = flushGeneration
            await pending.value
            guard generation == flushGeneration, !Task.isCancelled else { return }
        }
        _enqueue(buffer, pts: pts, volume: volume)
    }

    public func enqueueBatch(_ frames: sending [(AVAudioPCMBuffer, Double)], volume: Float = 1.0) async {
        if let pending = replayTask {
            let generation = flushGeneration
            await pending.value
            guard generation == flushGeneration, !Task.isCancelled else { return }
        }
        for (buffer, pts) in frames {
            _enqueue(buffer, pts: pts, volume: volume)
        }
    }

    private func _setVolume(_ volume: Float) {
        guard let renderer else { return }
        let clamped = max(0.0, min(volume, 1.0))
        renderer.volume = clamped
        vocals.setMaster(clamped)
        bitstream.setVolume(clamped)
    }

    private func targetCoalesceFrames(for sampleRate: Double) -> AVAudioFrameCount {
        let safeRate = sampleRate > 0 ? sampleRate : 48000.0
        return min(1024, max(128, AVAudioFrameCount((safeRate * 0.02).rounded())))
    }

    private func _enqueue(_ buffer: AVAudioPCMBuffer, pts: Double, volume: Float) {
        let bufferFormatKey = formatKey(for: buffer.format)
        let targetFrames = targetCoalesceFrames(for: buffer.format.sampleRate)
        if buffer.frameLength < targetFrames {
            if pendingFormatKey != bufferFormatKey {
                flushPendingIfNeeded()
            }
            if let pendingBuffer, let pendingPTS {
                let sampleRate = buffer.format.sampleRate
                let expectedNextPTS = pendingPTS + Double(pendingBuffer.frameLength) / sampleRate
                if abs(pts - expectedNextPTS) > max(2 / sampleRate, 0.001) {
                    flushPendingIfNeeded()
                }
            }
            if pendingBuffer == nil {
                pendingBuffer = makePendingBuffer(format: buffer.format)
                pendingFormatKey = bufferFormatKey
                pendingPTS = pts
            }
            if let pendingBuffer, append(buffer, to: pendingBuffer) {
                if pendingBuffer.frameLength >= targetFrames {
                    flushPendingIfNeeded()
                }
                return
            }
            flushPendingIfNeeded()
        } else {
            flushPendingIfNeeded()
        }

        enqueueDirect(buffer, pts: pts)
    }

    func enqueueKaraoke(_ frames: sending [(AVAudioPCMBuffer, AVAudioPCMBuffer?, Double)]) async {
        if let pending = replayTask {
            let generation = flushGeneration
            await pending.value
            guard generation == flushGeneration, !Task.isCancelled else { return }
        }
        #if os(iOS)
        let canStart = lastEnqueuedEndTime == nil && pendingBuffer == nil
        if canStart, !vocals.engineUnavailable {
            let generation = flushGeneration
            await removeIdleRenderer()
            guard generation == flushGeneration, !Task.isCancelled else { return }
        }
        if scheduleMusic(frames, canStart: canStart) { return }
        for (backing, voice, pts) in frames {
            if let voice { vocals.combine(voice, into: backing) }
            _enqueue(backing, pts: pts, volume: vocals.master)
        }
        #else
        flushPendingIfNeeded()
        for (backing, voice, pts) in frames {
            // Adding/removing a renderer stalls the clock tens of ms, so vocals join with first buffer, silent.
            let voices = (voice ?? Self.silence(like: backing)).map(Self.slices)
            var frame = 0
            for (index, slice) in Self.slices(backing).enumerated() {
                enqueueDirect(slice, pts: pts + Double(frame) / backing.format.sampleRate, voice: voices?[index])
                frame += Int(slice.frameLength)
            }
        }
        #endif
    }

    private func enqueueDirect(_ buffer: AVAudioPCMBuffer, pts: Double, voice: AVAudioPCMBuffer? = nil) {
        #if os(iOS)
        restoreIdleRenderer()
        #endif
        let renderBuffer = makeSystemRenderBuffer(buffer)
        let vocalBuffer = voice.map(makeSystemRenderBuffer)
        if needsFadeIn {
            if let vocalBuffer { applyFadeInIfNeeded(to: vocalBuffer) }
            applyFadeInIfNeeded(to: renderBuffer)
            needsFadeIn = false
        }
        guard let formatDescription = makeFormatDescription(for: renderBuffer.format) else {
            return
        }

        let timeScale = CMTimeScale(max(1, Int32(renderBuffer.format.sampleRate)))
        var presentationTime = CMTime(
            seconds: pts,
            preferredTimescale: timeScale
        )
        if let lastEnd = lastEnqueuedEndTime, lastEnd.timescale == timeScale {
            let delta = presentationTime.value - lastEnd.value
            if abs(delta) <= 2 {
                presentationTime = lastEnd
            } else {
                ptsDiscontinuityCount += 1
                lastDiscontinuityMs = (Double(delta) / Double(timeScale)) * 1000.0
            }
        }
        lastEnqueuedEndTime = CMTime(
            value: presentationTime.value + CMTimeValue(renderBuffer.frameLength),
            timescale: timeScale
        )

        guard var sbuf = Self.pcmSample(renderBuffer, formatDescription, presentationTime) else { return }
        var vocalSample: CMSampleBuffer?
        if renderer?.status == .failed {
            renderer?.flush()
        }
        ensureSampleRecoveryObservers()
        if let vocalBuffer {
            vocalSample = enqueueVoice(vocalBuffer, formatDescription, presentationTime)
            if vocalSample == nil {
                // Keep the requested mix audible if the second output is unavailable.
                vocals.combine(vocalBuffer, into: renderBuffer)
                sbuf = Self.pcmSample(renderBuffer, formatDescription, presentationTime) ?? sbuf
            }
        } else if vocals.renderer != nil, vocals.hasDrained(at: synchronizer.currentTime()) {
            vocals.detach(from: synchronizer)
        }
        renderer?.enqueue(sbuf)
        let endSeconds = (presentationTime + CMTime(value: CMTimeValue(renderBuffer.frameLength), timescale: timeScale)).seconds
        if endSeconds.isFinite {
            recordSample(sbuf, voice: vocalSample, endTime: endSeconds, bytes: CMSampleBufferGetTotalSampleSize(sbuf))
        }
    }

    private func ensureSampleRecoveryObservers() {
        guard let renderer else { return }
        if sampleFlushObservation == nil {
            sampleFlushObservation = SpatialFlushObservation(renderer: renderer) { [weak self] time in
                Task { await self?.recoverSamples(at: time) }
            }
        }
        #if os(iOS)
        if sampleRouteObservation == nil {
            sampleRouteObservation = SpatialRouteObservation(device: nil) { [weak self] reset in
                Task { await self?.recoverSamplesIfFailed(mediaReset: reset) }
            }
        }
        #endif
    }

    private func recordSample(_ sample: CMSampleBuffer, voice: CMSampleBuffer? = nil, endTime: Double, bytes: Int) {
        let size = max(bytes + (voice?.totalSampleSize ?? 0), 4096)
        sampleHistory.append((sample, voice, endTime, size))
        sampleHistoryBytes += size
        // Retain from just behind the playhead through the lead so an automatic flush/route change can replay from now.
        let played = synchronizer.currentTime().seconds
        while sampleHistory.count > 1,
              sampleHistoryBytes > 24 * 1024 * 1024
              || (played.isFinite && sampleHistory[0].endTime < played - 0.5) {
            sampleHistoryBytes -= sampleHistory.removeFirst().bytes
        }
    }

    #if os(iOS)
    private func recoverSamplesIfFailed(mediaReset: Bool) {
        guard mediaReset || renderer?.status == .failed else { return }
        recoverSamples(at: nil)
    }
    #endif

    func recoverSamples(at flushTime: Double?) {
        #if os(macOS)
        guard !isSplittingQueue else {
            recoversAfterSplit = true
            return
        }
        #endif
        guard spatialLayout == nil, !bitstream.isActive, let renderer, !waitsInterrupted, !sampleHistory.isEmpty else {
            return
        }
        let now = synchronizer.currentTime().seconds
        let floor = now.isFinite ? now : (flushTime.flatMap { $0.isFinite ? $0 : nil } ?? 0)
        let samples = sampleHistory.filter { $0.endTime >= floor - 0.05 }
        guard !samples.isEmpty else { return }
        replayTask?.cancel()
        replayID += 1
        let id = replayID
        let generation = flushGeneration
        renderer.flush()
        vocals.renderer?.flush()
        // Kept in actor state: `CMSampleBuffer` isn't Sendable and the task isn't actor-isolated until it hops back.
        replaySamples = samples
        replayTask = Task { [weak self] in
            await self?.replayPendingSamples(id: id, generation: generation)
        }
    }

    private func replayPendingSamples(id: Int, generation: Int) async {
        defer { if id == replayID { replayTask = nil } }
        guard id == replayID else { return }
        let samples = replaySamples
        replaySamples = []
        for sample in samples {
            guard !Task.isCancelled, id == replayID, generation == flushGeneration,
                  await waitUntilReady(),
                  id == replayID, generation == flushGeneration, !Task.isCancelled, let renderer
            else { return }
            if let voice = sample.voice { vocals.renderer?.enqueue(voice) }
            renderer.enqueue(sample.sample)
            if renderer.status == .failed { return }
        }
    }

    private func flushPendingIfNeeded() {
        if let pendingBuffer = pendingBuffer, let pendingPTS = pendingPTS {
            enqueueDirect(pendingBuffer, pts: pendingPTS)
        }
        pendingBuffer = nil
        pendingPTS = nil
        pendingFormatKey = nil
    }

    private func makePendingBuffer(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxCoalesceFrames)
    }

    private func append(_ src: AVAudioPCMBuffer, to dst: AVAudioPCMBuffer) -> Bool {
        guard formatsMatch(src.format, dst.format) else { return false }
        let totalFrames = dst.frameLength + src.frameLength
        guard totalFrames <= dst.frameCapacity else { return false }

        let bytesPerFrame = Int(src.format.streamDescription.pointee.mBytesPerFrame)
        let dstOffsetBytes = Int(dst.frameLength) * bytesPerFrame
        let srcBytes = Int(src.frameLength) * bytesPerFrame

        let srcBuffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: src.audioBufferList)
        )
        let dstBuffers = UnsafeMutableAudioBufferListPointer(dst.mutableAudioBufferList)
        guard srcBuffers.count == dstBuffers.count else { return false }

        for idx in 0..<srcBuffers.count {
            let srcBuffer = srcBuffers[idx]
            let dstBuffer = dstBuffers[idx]
            guard let srcData = srcBuffer.mData, let dstData = dstBuffer.mData else { return false }
            memcpy(dstData.advanced(by: dstOffsetBytes), srcData, srcBytes)
        }

        dst.frameLength = totalFrames
        return true
    }

    func makeSystemRenderBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        let format = buffer.format
        guard !format.isInterleaved, let channels = buffer.floatChannelData else { return buffer }

        // Float32 interleaved is more compatible with the system renderer.
        let key = formatKey(for: format)
        let interleavedFormat: AVAudioFormat?
        if cachedInterleavedFormatKey == key, let cached = cachedInterleavedFormat {
            interleavedFormat = cached
        } else {
            if let channelLayout = format.channelLayout {
                interleavedFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: format.sampleRate,
                    interleaved: true,
                    channelLayout: channelLayout
                )
            } else {
                interleavedFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: format.sampleRate,
                    channels: format.channelCount,
                    interleaved: true
                )
            }
            if let interleavedFormat {
                cachedInterleavedFormatKey = key
                cachedInterleavedFormat = interleavedFormat
            }
        }

        guard let interleavedFormat else { return buffer }

        guard
            let interleavedBuffer = AVAudioPCMBuffer(
                pcmFormat: interleavedFormat,
                frameCapacity: buffer.frameLength
            )
        else {
            return buffer
        }

        interleavedBuffer.frameLength = buffer.frameLength

        let channelCount = Int(format.channelCount)
        let frameCount = Int(buffer.frameLength)
        let dstAudioBuffer = interleavedBuffer.mutableAudioBufferList.pointee.mBuffers
        guard let dstData = dstAudioBuffer.mData else { return buffer }

        let dst = dstData.bindMemory(to: Float.self, capacity: frameCount * channelCount)

        for ch in 0..<channelCount {
            var zero: Float = 0
            vDSP_vsadd(
                channels[ch],
                1,
                &zero,
                dst.advanced(by: ch),
                channelCount,
                vDSP_Length(frameCount)
            )
        }

        return interleavedBuffer
    }

    private struct FormatKey: Equatable {
        let sampleRate: Double
        let channelCount: AVAudioChannelCount
        let commonFormat: AVAudioCommonFormat
        let isInterleaved: Bool
        let channelLayout: Data?
    }

    private func channelLayoutSize(_ layout: UnsafePointer<AudioChannelLayout>) -> Int {
        let descriptionSize = MemoryLayout<AudioChannelDescription>.stride
        let headerSize = MemoryLayout<AudioChannelLayout>.size - descriptionSize
        return headerSize + Int(layout.pointee.mNumberChannelDescriptions) * descriptionSize
    }

    private func formatKey(for format: AVAudioFormat) -> FormatKey {
        FormatKey(
            sampleRate: format.sampleRate,
            channelCount: format.channelCount,
            commonFormat: format.commonFormat,
            isInterleaved: format.isInterleaved,
            channelLayout: format.channelLayout.map {
                Data(bytes: $0.layout, count: channelLayoutSize($0.layout))
            }
        )
    }

    private func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }

    func makeFormatDescription(for format: AVAudioFormat) -> CMAudioFormatDescription? {
        guard isEnabled else { return nil }
        let key = formatKey(for: format)
        if key == cachedFormatKey, let cached = cachedFormatDescription {
            return cached
        }

        let asbd = format.streamDescription.pointee
        var desc: CMAudioFormatDescription?

        if let channelLayout = format.channelLayout {
            let layout = channelLayout.layout
            var asbdCopy = asbd
            let status = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbdCopy,
                layoutSize: channelLayoutSize(layout),
                layout: layout,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &desc
            )
            guard status == noErr else {
                return nil
            }
        } else {
            var asbdCopy = asbd
            let status = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbdCopy,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &desc
            )
            guard status == noErr else {
                return nil
            }
        }

        cachedFormatKey = key
        cachedFormatDescription = desc
        return desc
    }

    // MARK: - Compressed Passthrough

    public nonisolated var supportsCompressedAudio: Bool { isEnabled }

    public func enqueueCompressed(_ packets: [CompressedAudioPacket], format: CompressedAudioFormat) async -> Bool {
        if let pending = replayTask {
            let generation = flushGeneration
            await pending.value
            guard generation == flushGeneration, !Task.isCancelled else { return true }
        }
        #if os(iOS)
        restoreIdleRenderer()
        #endif
        guard let renderer else { return false }
        flushPendingIfNeeded()
        let samples = packets.compactMap { format.makeSampleBuffer($0) }
        guard !samples.isEmpty else { return true }

        // The renderer picks its decoder on the first buffer, so register the Atmos decoder first.
        if format.isAtmos, !AtmosDecoderActivation.isAvailable {
            let generation = flushGeneration
            await AtmosDecoderActivation.activate(using: Array(samples.prefix(8)))
            guard generation == flushGeneration else { return true }
        }

        if renderer.status == .failed {
            renderer.flush()
        }
        ensureSampleRecoveryObservers()
        for sample in samples {
            renderer.enqueue(sample)
            let end = (CMSampleBufferGetPresentationTimeStamp(sample) + CMSampleBufferGetDuration(sample)).seconds
            if end.isFinite {
                recordSample(sample, endTime: end, bytes: CMSampleBufferGetTotalSampleSize(sample))
            }
        }
        if renderer.status == .failed {
            let reason = renderer.error?.localizedDescription ?? "unknown error"
            NSLog("SystemAudioRenderer: compressed audio rejected (%@); decoding in software", reason)
            return false
        }
        return true
    }

    private func stopSpatial() {
        guard spatialLayout != nil else { return }
        spatialTimeline += 1
        spatialObservation = nil
        replayTask?.cancel()
        replayTask = nil
        replayID += 1
        spatialReplay = SpatialReplay()
        atmosRoute.stop()
        spatialLayout = nil
        spatialFormat = nil
    }

    func refreshSpatialRoute(_ route: SpatialOutputRoute, format: CompressedAudioFormat, wake: Bool) {
        guard spatialFormat === format.description, let renderer, !waitsInterrupted else { return }
        #if os(macOS)
        if renderer.audioOutputDeviceUniqueID != route.uid {
            renderer.audioOutputDeviceUniqueID = route.uid
        }
        atmosRoute.stop()
        atmosRoute.start(device: route.uid)
        #endif
        // Route changes can trigger system flush; after sleep replay buffered packets if clock remains in history.
        if wake {
            recoverSpatial(at: nil, timeline: spatialTimeline, format: format, requireHistory: true)
        }
    }

    private func recoverSpatial(at time: Double?, timeline: Int, format: CompressedAudioFormat,
                                requireHistory: Bool = false) {
        guard timeline == spatialTimeline, let renderer, !waitsInterrupted else { return }
        let now = synchronizer.currentTime().seconds
        let floor = time.flatMap { $0.isFinite ? $0 : nil } ?? now
        // System may retain a prefix; clear before replaying from clock or partial flush duplicates audio.
        let packets = spatialReplay.packets(from: now.isFinite ? now : floor)
        if requireHistory && packets.isEmpty { return }
        replayTask?.cancel()
        replayID += 1
        let id = replayID
        renderer.flush()
        replayTask = Task { [weak self] in
            await self?.replay(packets, format: format, id: id)
        }
    }

    private func replay(_ packets: [SpatialPacket], format: CompressedAudioFormat, id: Int) async {
        defer { if id == replayID { replayTask = nil } }
        for packet in packets {
            guard !Task.isCancelled, id == replayID, await waitUntilReady(),
                  id == replayID, !Task.isCancelled, let renderer,
                  let sample = packet.sample(format) else { return }
            renderer.enqueue(sample)
            if renderer.status == .failed { return }
        }
    }

    func enqueueSpatial(_ packet: SpatialPacket, format: CompressedAudioFormat) async -> Bool {
        let generation = flushGeneration
        while let pending = replayTask {
            await pending.value
            guard generation == flushGeneration, !Task.isCancelled, !waitsInterrupted else { return true }
            guard await waitUntilReady() else { return true }
        }
        #if os(iOS)
        restoreIdleRenderer()
        #endif
        guard let renderer, let sample = packet.sample(format) else { return false }
        flushPendingIfNeeded()
        if spatialLayout == nil {
            let channels = format.description.audioStreamBasicDescription?.mChannelsPerFrame
            let layout: TrueHDLayout = channels == 16 ? .nine : .seven
            let timeline = spatialTimeline
            spatialObservation = SpatialFlushObservation(renderer: renderer) { [weak self] time in
                Task { await self?.recoverSpatial(at: time, timeline: timeline, format: format) }
            }
            #if os(macOS)
            atmosRoute.start(device: renderer.audioOutputDeviceUniqueID)
            #endif
            spatialFormat = format.description
            spatialLayout = layout
            NSLog("Spatial audio: rendering %@ via APAC", layout.name)
        }
        renderer.enqueue(sample)
        guard renderer.status != .failed else {
            NSLog("APAC renderer failed: %@", String(describing: renderer.error))
            return false
        }
        spatialReplay.append(packet)
        return true
    }

    public nonisolated func setPlaybackState(isPlaying: Bool, rate: Double) {
        #if os(iOS)
        karaokeTransport.withLock { $0 = (isPlaying, rate) }
        Task { await musicTransportChanged() }
        #endif
        atmosRoute.setPlaying(isPlaying)
        bitstream.setPlaybackState(isPlaying: isPlaying, rate: rate)
    }

    public func prepareBitstream(_ source: BitstreamSource) async -> Bool {
        guard isEnabled, BitstreamAudioOutput.isEnabledByUser else {
            bitstream.stop()
            return false
        }
        flushPendingIfNeeded()
        let ready = await bitstream.prepare(source)
        if ready, spatialLayout != nil {
            renderer?.flush()
            stopSpatial()
        }
        return ready
    }

    public func enqueueBitstream(_ packets: [FFmpegDemuxerPacket]) async {
        bitstream.enqueue(packets)
    }

    public func stopBitstream() async {
        bitstream.stop()
    }

    public func bitstreamNeedsReroute() async -> Bool {
        bitstream.needsReroute
    }

    /// Keeps about half a second packed ahead of the device.
    private func waitForBitstreamSpace() async -> Bool {
        let generation = flushGeneration
        while bitstream.bufferedDuration > 0.5 {
            try? await Task.sleep(for: .milliseconds(10))
            // A lost device consumes nothing, so stop waiting and let the worker reroute.
            guard !Task.isCancelled, generation == flushGeneration, !waitsInterrupted,
                bitstream.isActive,
                !bitstream.needsReroute
            else { return false }
        }
        return true
    }

    public func currentPlaybackPTS() async -> Double? {
        #if os(iOS)
        return vocals.engine?.position
        #else
        return nil
        #endif
    }

    /// Snapshot of audio renderer health counters for the debug overlay.
    public func diagnostics() -> AudioRendererDiagnostics {
        let headroomMs: Double
        if let lastEnd = lastEnqueuedEndTime {
            let now = synchronizer.currentTime().seconds
            let end = lastEnd.seconds
            if now.isFinite && end.isFinite {
                headroomMs = max(0, (end - now) * 1000.0)
            } else {
                headroomMs = 0
            }
        } else {
            headroomMs = 0
        }
        return AudioRendererDiagnostics(
            automaticFlushes: automaticFlushCount.withLock { $0 },
            ptsDiscontinuities: ptsDiscontinuityCount,
            lastDiscontinuityMs: lastDiscontinuityMs,
            bufferedHeadroomMs: headroomMs
        )
    }
}
