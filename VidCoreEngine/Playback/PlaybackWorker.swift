import AVFoundation
import CoreAudio
import Foundation

actor PlaybackWorker {
    private(set) weak var delegate: (any PlaybackWorkerDelegate)?
    private var decoder: MediaDecoder?
    private var packetQueue: PacketQueue
    private var audioPacketQueue = PacketQueue(maxSize: 2400)
    private var videoBitrate = BitrateEstimator()
    private var audioBitrate = BitrateEstimator()
    private weak var renderer: (any VideoRendererTarget)?
    private(set) var audioOutput: AudioRendering
    private var volume: Double = 1.0

    private var demuxTask: Task<Void, Never>?
    private var videoTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var externalAudioTask: Task<Void, Never>?
    private var hasSignaledAudio = false
    /// Set when the system renderer rejects compressed audio; FFmpeg decodes from then on.
    private var compressedAudioFailed = false
    var spatial: SpatialAudioSession?
    private var spatialSource = SpatialSourceHistory()
    private var spatialStarted = false
    var routeState = SpatialRouteState()

    /// The source the receiver is currently taking, if bitstreaming.
    private var bitstreamSource: BitstreamSource?
    /// Sources the receiver could not take, so they are decoded instead.
    private var rejectedBitstreamSource: BitstreamSource?
    /// The output device that rejected it; a different default output gets another try.
    private var rejectedBitstreamDevice: AudioObjectID?

    private var videoFinished = false
    private var audioFinished = false
    private var presentationEnd: Double?
    private var needsVideoPrime = false
    private var needsAudioPrime = false
    private var videoPrimed = false
    private var audioPrimed = false
    private var primedAudioDuration: Double = 0
    private var primeWaiters: [(UUID, CheckedContinuation<Void, Never>)] = []

    private var lastStatsRefresh: ContinuousClock.Instant?
    private var lastFrameMirror: ContinuousClock.Instant?
    private var mirrorNextVideoFrame = true

    private(set) var isPausedForSeek = false
    private var inFlightLoops = 0
    private var quiesceWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeWaiters: [(UUID, CheckedContinuation<Void, Never>)] = []

    var hasActiveTasks: Bool {
        demuxTask != nil || videoTask != nil || audioTask != nil || externalAudioTask != nil
    }

    func audioQueueStats() async -> (count: Int, max: Int) {
        (await audioPacketQueue.count, audioPacketQueue.maxSize)
    }

    /// Rolling content bitrates in bits per second, nil until enough has been decoded.
    func bitrateStats() -> (video: Double?, audio: Double?) {
        (videoBitrate.bitsPerSecond, audioBitrate.bitsPerSecond)
    }

    private func resetBitrates() {
        videoBitrate.reset()
        audioBitrate.reset()
    }

    init(
        decoder: MediaDecoder?,
        packetQueue: PacketQueue,
        renderer: (any VideoRendererTarget)?,
        audioOutput: AudioRendering,
        delegate: any PlaybackWorkerDelegate
    ) {
        self.decoder = decoder
        self.packetQueue = packetQueue
        self.renderer = renderer
        self.audioOutput = audioOutput
        self.delegate = delegate
    }

    func updateDecoder(_ decoder: MediaDecoder?) {
        self.decoder = decoder
        hasSignaledAudio = false
        resetSpatial()
        compressedAudioFailed = false
        rejectedBitstreamSource = nil
        if bitstreamSource != nil {
            bitstreamSource = nil
            let output = audioOutput
            Task { await output.stopBitstream() }
        }
    }

    func updatePacketQueue(_ packetQueue: PacketQueue) {
        self.packetQueue = packetQueue
    }

    func updateRenderer(_ renderer: (any VideoRendererTarget)?) {
        self.renderer = renderer
    }

    func updateVolume(_ volume: Double) {
        self.volume = volume
        audioOutput.setVolume(Float(volume))
    }

    func suspend() async {
        await packetQueue.suspend()
        await audioPacketQueue.suspend()
    }

    func resume() async {
        await packetQueue.resume()
        await audioPacketQueue.resume()
    }

    func resetQueues() async {
        // A completed reader retains its task handle even while the renderer has video left;
        // retire old loops before reopening queues so resumeFromSeek starts fresh readers.
        if isPausedForSeek {
            let videoClosed = await packetQueue.isClosedQueue
            let audioClosed = await audioPacketQueue.isClosedQueue
            if videoClosed || audioClosed { await stop() }
        }
        resetBitrates()
        await packetQueue.reset()
        await audioPacketQueue.reset()
    }

    func start(primeVideo: Bool = false, primeAudio: Bool = false) {
        if demuxTask == nil && videoTask == nil && audioTask == nil {
            videoFinished = false
            audioFinished = false
            presentationEnd = nil
            needsVideoPrime = primeVideo
            needsAudioPrime = primeAudio
            videoPrimed = !primeVideo
            audioPrimed = !primeAudio
            primedAudioDuration = 0
            mirrorNextVideoFrame = true
            lastStatsRefresh = nil
            lastFrameMirror = nil
        }

        if demuxTask == nil {
            demuxTask = Task { [weak self] in
                await self?.runDemuxLoop()
            }
        }

        if videoTask == nil {
            videoTask = Task { [weak self] in
                await self?.runVideoLoop()
            }
        }

        if audioTask == nil {
            audioTask = Task { [weak self] in
                await self?.runAudioLoop()
            }
        }

        if externalAudioTask == nil, decoder?.usesExternalAudio == true {
            externalAudioTask = Task { [weak self] in
                await self?.runExternalAudioDemuxLoop()
            }
        }
    }

    func waitForPrime(timeout: Duration = .milliseconds(150)) async {
        if isPrimeSatisfied || Task.isCancelled {
            return
        }

        let timeoutTask = Task { [weak self] in
            try? await ContinuousClock().sleep(for: timeout)
            await self?.resolvePrimeWaiters()
        }
        defer { timeoutTask.cancel() }

        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if isPrimeSatisfied || Task.isCancelled {
                    continuation.resume()
                } else {
                    primeWaiters.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelPrimeWaiter(waiterID) }
        }
    }

    func stop() async {
        demuxTask?.cancel()
        videoTask?.cancel()
        audioTask?.cancel()
        externalAudioTask?.cancel()
        let interruptedDecoder = demuxTask == nil ? nil : decoder
        interruptedDecoder?.requestDemuxAbort()

        // Wake up any blocked producers/consumers so they can observe cancellation.
        await suspend()
        await audioOutput.flush()
        resolvePrimeWaiters()

        await demuxTask?.value
        interruptedDecoder?.clearDemuxAbort()
        await videoTask?.value
        await audioTask?.value
        await externalAudioTask?.value

        demuxTask = nil
        videoTask = nil
        audioTask = nil
        resetSpatial()
        externalAudioTask = nil
        needsVideoPrime = false
        needsAudioPrime = false
        videoPrimed = false
        audioPrimed = false
        primedAudioDuration = 0
        isPausedForSeek = false
        await audioOutput.setWaitsInterrupted(false)
        inFlightLoops = 0
        resolveQuiesceWaiters()
        resolveResumeWaiters()
    }

    /// Pauses active worker loops at a safe boundary without tearing down tasks or clearing queues.
    func quiesceForSeek() async {
        guard hasActiveTasks else { return }
        isPausedForSeek = true
        decoder?.requestDemuxAbort()
        await suspend()
        // Clock is paused, so interrupt audio waiting for the renderer and flush video waiting
        // for queue space; this also drops stale frames after the seek's own flush.
        await audioOutput.setWaitsInterrupted(true)
        await renderer?.flush()
        if inFlightLoops > 0 && !Task.isCancelled {
            await withCheckedContinuation { continuation in
                if inFlightLoops == 0 {
                    continuation.resume()
                } else {
                    quiesceWaiters.append(continuation)
                }
            }
        }
        decoder?.clearDemuxAbort()
    }

    func resumeFromSeek(resetQueues: Bool, primeVideo: Bool, primeAudio: Bool) async {
        resetSpatial()
        compressedAudioFailed = false
        if resetQueues {
            resetBitrates()
            await packetQueue.reset()
            await audioPacketQueue.reset()
        } else {
            await packetQueue.resume()
            await audioPacketQueue.resume()
        }

        videoFinished = false
        audioFinished = false
        presentationEnd = nil
        needsVideoPrime = primeVideo
        needsAudioPrime = primeAudio
        videoPrimed = !primeVideo
        audioPrimed = !primeAudio
        primedAudioDuration = 0
        mirrorNextVideoFrame = true
        lastStatsRefresh = nil
        lastFrameMirror = nil

        isPausedForSeek = false
        await audioOutput.setWaitsInterrupted(false)
        resolveResumeWaiters()

        if !hasActiveTasks {
            start(primeVideo: primeVideo, primeAudio: primeAudio)
        }
    }

    /// Attempts a short forward seek using only already-queued packets. Must be called while quiesced.
    func tryBufferedForwardSeek(to target: Double, hasAudio: Bool) async throws -> VideoFrame? {
        guard let decoder, decoder.videoInfo.width > 0, decoder.videoInfo.height > 0 else {
            return nil
        }
        guard let lastVideoPTS = await packetQueue.lastPresentationTime, lastVideoPTS >= target + 0.05 else {
            return nil
        }
        let needsContainerAudio = hasAudio && !decoder.usesExternalAudio
        let audioPreroll = needsContainerAudio ? await decoder.demuxerActor.audioSeekPreroll() : 0
        if needsContainerAudio {
            guard let firstAudioPTS = await audioPacketQueue.firstPresentationTime,
                firstAudioPTS <= target - audioPreroll + 0.001
            else {
                return nil
            }
        }

        var videoPackets = await packetQueue.popAll()
        guard let frame = try await decoder.seekForwardInBufferedPackets(to: target, videoPackets: &videoPackets) else {
            return nil
        }
        await packetQueue.prepend(videoPackets)
        if needsContainerAudio {
            let audioFloor = decoder.withLock { decoder.seekAudioFloor } ?? target
            let cutoff = audioFloor - audioPreroll
            await audioPacketQueue.dropPackets { packet in
                packet.presentationTime.isFinite && packet.presentationTime + max(0, packet.durationSeconds) < cutoff
            }
        }
        return frame
    }

    private func waitForSeekResume() async {
        guard isPausedForSeek, !Task.isCancelled else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !isPausedForSeek || Task.isCancelled {
                    continuation.resume()
                } else {
                    resumeWaiters.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelResumeWaiter(waiterID) }
        }
    }

    private func finishLoopStep() {
        inFlightLoops = max(0, inFlightLoops - 1)
        if inFlightLoops == 0 {
            resolveQuiesceWaiters()
        }
    }

    private func resolveQuiesceWaiters() {
        let current = quiesceWaiters
        quiesceWaiters.removeAll()
        for waiter in current {
            waiter.resume()
        }
    }

    private func resolveResumeWaiters() {
        let current = resumeWaiters
        resumeWaiters.removeAll()
        for (_, waiter) in current {
            waiter.resume()
        }
    }

    private func cancelResumeWaiter(_ id: UUID) {
        if let index = resumeWaiters.firstIndex(where: { $0.0 == id }) {
            let (_, waiter) = resumeWaiters.remove(at: index)
            waiter.resume()
        }
    }

    func primeFirstVideoFrame() async throws -> VideoFrame? {
        guard let decoder, decoder.videoInfo.width > 0, decoder.videoInfo.height > 0 else {
            return nil
        }

        return try await decoder.primeFirstVideoFrame()
    }

    // MARK: - Prime Coordination

    private var isPrimeSatisfied: Bool {
        (!needsVideoPrime || videoPrimed || videoFinished)
            && (!needsAudioPrime || audioPrimed || audioFinished)
    }

    private func checkPrimeSatisfied() {
        if isPrimeSatisfied {
            resolvePrimeWaiters()
        }
    }

    private func resolvePrimeWaiters() {
        let current = primeWaiters
        primeWaiters.removeAll()
        for (_, waiter) in current {
            waiter.resume()
        }
    }

    private func cancelPrimeWaiter(_ id: UUID) {
        if let index = primeWaiters.firstIndex(where: { $0.0 == id }) {
            let (_, waiter) = primeWaiters.remove(at: index)
            waiter.resume()
        }
    }

    private func checkStreamFinished() async {
        guard videoFinished && audioFinished && !Task.isCancelled else { return }
        await delegate?.workerDidSubmitEndOfStream(at: presentationEnd)
    }

    // MARK: - Loops

    private func runDemuxLoop() async {
        guard let decoder else {
            await packetQueue.close()
            await audioPacketQueue.close()
            return
        }

        // External audio has its own reader, which ends the audio queue.
        let readsAudio = !decoder.usesExternalAudio
        var pendingAudioBatch: [FFmpegDemuxerPacket] = []
        var pendingVideoBatch: [FFmpegDemuxerPacket] = []
        while !Task.isCancelled {
            if isPausedForSeek {
                pendingAudioBatch.removeAll()
                pendingVideoBatch.removeAll()
                await waitForSeekResume()
                continue
            }
            if await packetQueue.suspended {
                await packetQueue.waitUntilResumed()
                continue
            }

            inFlightLoops += 1
            defer { finishLoopStep() }
            if !pendingAudioBatch.isEmpty {
                pendingAudioBatch = await audioPacketQueue.pushBatch(pendingAudioBatch)
                if !pendingAudioBatch.isEmpty { continue }
            }
            if !pendingVideoBatch.isEmpty {
                pendingVideoBatch = await packetQueue.pushBatch(pendingVideoBatch)
                if !pendingVideoBatch.isEmpty { continue }
            }
            do {
                let packets = try await decoder.demuxNextPackets(maxCount: 32)
                if packets.isEmpty {
                    if !Task.isCancelled && !isPausedForSeek {
                        await packetQueue.close()
                        if readsAudio { await audioPacketQueue.close() }
                        break
                    }
                    continue
                }
                try Task.checkCancellation()
                if isPausedForSeek { continue }

                var videoBatch: [FFmpegDemuxerPacket] = []
                var audioBatch: [FFmpegDemuxerPacket] = []
                for packet in packets {
                    if packet.isAudio {
                        audioBatch.append(packet)
                    } else if packet.isVideo {
                        videoBatch.append(packet)
                    } else if packet.isSubtitle {
                        let decoded = await decoder.decodePacket(packet)
                        for case .subtitle(let subtitleFrame) in decoded {
                            await delegate?.workerDidDecodeSubtitle(subtitleFrame)
                        }
                    }
                }

                if !audioBatch.isEmpty {
                    pendingAudioBatch = await audioPacketQueue.pushBatch(audioBatch)
                }
                if !videoBatch.isEmpty {
                    pendingVideoBatch = await packetQueue.pushBatch(videoBatch)
                }
            } catch is CancellationError {
                break
            } catch DemuxError.interrupted where isPausedForSeek {
                continue
            } catch {
                guard !Task.isCancelled else { break }
                videoTask?.cancel()
                audioTask?.cancel()
                externalAudioTask?.cancel()
                await packetQueue.close()
                await audioPacketQueue.close()
                resolvePrimeWaiters()
                await delegate?.workerDidFailDemux(error.localizedDescription)
                break
            }
        }
    }

    private func runExternalAudioDemuxLoop() async {
        guard let decoder else { return }
        var pendingBatch: [FFmpegDemuxerPacket] = []
        while !Task.isCancelled {
            if isPausedForSeek {
                pendingBatch.removeAll()
                await waitForSeekResume()
                continue
            }
            if await audioPacketQueue.suspended {
                await audioPacketQueue.waitUntilResumed()
                continue
            }
            if await audioPacketQueue.isClosedQueue { break }
            inFlightLoops += 1
            defer { finishLoopStep() }
            if !pendingBatch.isEmpty {
                pendingBatch = await audioPacketQueue.pushBatch(pendingBatch)
                if !pendingBatch.isEmpty {
                    if await audioPacketQueue.isClosedQueue { break }
                    continue
                }
            }
            do {
                let packets = try await decoder.demuxExternalAudioPackets(maxCount: 32)
                guard !packets.isEmpty else {
                    if !Task.isCancelled && !isPausedForSeek {
                        await audioPacketQueue.close()
                        break
                    }
                    continue
                }
                pendingBatch = await audioPacketQueue.pushBatch(packets)
                if !pendingBatch.isEmpty, await audioPacketQueue.isClosedQueue { break }
            } catch DemuxError.interrupted where isPausedForSeek {
                continue
            } catch {
                // A failing audio file ends the audio; the video plays on.
                if !Task.isCancelled { await audioPacketQueue.close() }
                break
            }
        }
    }

    private func runVideoLoop() async {
        guard let decoder else {
            videoFinished = true
            checkPrimeSatisfied()
            await checkStreamFinished()
            return
        }

        while !Task.isCancelled {
            if isPausedForSeek {
                await waitForSeekResume()
                continue
            }
            for frame in decoder.consumePendingSeekVideoFrames() {
                guard !Task.isCancelled, !isPausedForSeek else { break }
                await processVideoFrame(frame, frameRate: decoder.videoInfo.frameRate)
            }
            if isPausedForSeek || Task.isCancelled { continue }

            if await packetQueue.suspended {
                await packetQueue.waitUntilResumed()
                continue
            }

            inFlightLoops += 1
            defer { finishLoopStep() }
            guard let packet = await packetQueue.pop() else {
                if isPausedForSeek { continue }
                if await packetQueue.suspended { continue }

                if await packetQueue.isClosedQueue {
                    await drainVideoDecoder(decoder)
                    videoFinished = true
                    checkPrimeSatisfied()
                    await checkStreamFinished()
                    break
                }
                continue
            }

            if packet.isVideo { videoBitrate.add(packet) }
            let decodedFrames = await decoder.decodePacket(packet)
            for frame in decodedFrames {
                if isPausedForSeek || Task.isCancelled { break }
                switch frame {
                case .video(let videoFrame):
                    await processVideoFrame(videoFrame, frameRate: decoder.videoInfo.frameRate)
                case .audio(let buffer, let pts):
                    await processAudioBatch([(buffer, pts)])
                case .subtitle(let subtitleFrame):
                    await delegate?.workerDidDecodeSubtitle(subtitleFrame)
                }
            }
        }
    }

    private func runAudioLoop() async {
        guard let decoder else {
            audioFinished = true
            checkPrimeSatisfied()
            await checkStreamFinished()
            return
        }

        while !Task.isCancelled {
            if isPausedForSeek {
                await waitForSeekResume()
                continue
            }
            if await audioPacketQueue.suspended {
                await audioPacketQueue.waitUntilResumed()
                continue
            }

            inFlightLoops += 1
            defer { finishLoopStep() }
            let batch = await audioPacketQueue.popBatch(maxCount: 32)
            if batch.isEmpty {
                if isPausedForSeek { continue }
                if await audioPacketQueue.suspended { continue }

                if await audioPacketQueue.isClosedQueue {
                    if spatial != nil {
                        let fallback = await processSpatial([], decoder: decoder, finishing: true)
                        if !fallback.isEmpty { await processAudioBatch(await decoder.decodeAudioPackets(fallback)) }
                    }
                    await drainAudioDecoder(decoder)
                    await audioOutput.flushPending()
                    audioFinished = true
                    checkPrimeSatisfied()
                    await checkStreamFinished()
                    break
                }
                continue
            }

            for packet in batch where packet.isAudio { audioBitrate.add(packet) }
            if await routeToReceiver(batch, decoder: decoder) {
                if spatial != nil { resetSpatial() }
                continue
            }

            var local = batch
            if !compressedAudioFailed, audioOutput.supportsCompressedAudio,
                let codec = spatial?.codec ?? decoder.spatialCodec {
                local = await processSpatial(batch, decoder: decoder, codec: codec)
                if local.isEmpty { continue }
            }

            if !compressedAudioFailed, audioOutput.supportsCompressedAudio,
                let format = decoder.compressedAudioFormat(for: batch)
            {
                let packets = decoder.compressedAudioPackets(batch, format: format)
                if await processCompressedAudio(packets, format: format) { continue }
                compressedAudioFailed = true
                await audioOutput.flush()
            }

            let frames = await decoder.decodeAudioPackets(local)
            if !frames.isEmpty {
                await processAudioBatch(frames)
            }
        }
    }

    private func resetSpatial() {
        routeState.routeRefresh?.cancel()
        routeState = SpatialRouteState()
        spatial = nil
        spatialStarted = false
        spatialSource = SpatialSourceHistory()
    }

    /// Returns source packets for software decoding only if the spatial path fails.
    private func processSpatial(_ batch: [FFmpegDemuxerPacket], decoder: MediaDecoder,
                                codec: SpatialCodec? = nil, finishing: Bool = false) async -> [FFmpegDemuxerPacket] {
        guard #available(macOS 26, *), let output = audioOutput as? SystemAudioRenderer else { return batch }
        spatialSource.append(batch, playhead: spatialStarted ? output.synchronizer.currentTime().seconds : nil)
        do {
            if spatial == nil, let codec {
                try startSpatial(codec: codec, floor: decoder.withLock { decoder.seekAudioFloor }, first: batch.first)
            }
            guard let spatial else { throw APACEncoder.Failure.unavailable }
            let packets: [SpatialPacket]
            if finishing {
                packets = try spatial.finish()
            } else {
                packets = try batch.flatMap { try spatial.push($0.data, time: $0.presentationTime) }
            }
            if packets.isEmpty {
                guard spatialStarted || spatialSource.count < 256 else { throw APACEncoder.Failure.missingSync }
                return []
            }
            let format = spatial.format
            for packet in packets {
                guard await output.waitUntilReady(), !Task.isCancelled else { return [] }
                guard await output.enqueueSpatial(packet, format: format) else { throw APACEncoder.Failure.renderer }
                spatialStarted = true
                let duration = Double(format.framesPerPacket - packet.trim - packet.endTrim) / format.sampleRate
                guard duration > 0 else { continue }
                if !hasSignaledAudio {
                    hasSignaledAudio = true
                    await delegate?.workerDidDetectAudio()
                }
                recordPresentationEnd(packet.time + Double(format.framesPerPacket - packet.endTrim) / format.sampleRate)
                if !audioPrimed {
                    primedAudioDuration += duration
                    if primedAudioDuration >= 0.10 {
                        audioPrimed = true
                        checkPrimeSatisfied()
                    }
                }
            }
            return []
        } catch {
            NSLog("Spatial audio: falling back to channel bed (%@)", String(describing: error))
            let retry = spatialSource.packets
            if spatialStarted {
                // Decode preroll for codec state, but present only the unplayed suffix.
                let now = output.synchronizer.currentTime().seconds
                if now.isFinite {
                    decoder.withLock { decoder.seekAudioFloor = max(decoder.seekAudioFloor ?? now, now) }
                }
                primedAudioDuration = 0
            }
            resetSpatial()
            compressedAudioFailed = true
            await output.flush()
            return retry
        }
    }

    // MARK: - Helpers

    private func drainVideoDecoder(_ decoder: MediaDecoder) async {
        await decoder.flushMediaDecoder()

        while !Task.isCancelled {
            guard let frame = await decoder.drainVideoFrame() else { break }
            await processVideoFrame(frame, frameRate: decoder.videoInfo.frameRate)
        }
    }

    private func drainAudioDecoder(_ decoder: MediaDecoder) async {
        await decoder.flushAudioDecoder()
        var remaining: [(AVAudioPCMBuffer, Double)] = []
        while !Task.isCancelled {
            guard let frame = await decoder.drainAudioFrame() else { break }
            remaining.append(frame)
        }
        if !remaining.isEmpty {
            await processAudioBatch(remaining)
        }
    }

    private func recordPresentationEnd(_ time: Double) {
        guard time.isFinite else { return }
        presentationEnd = max(presentationEnd ?? time, time)
    }

    private func processVideoFrame(_ frame: VideoFrame, frameRate: Double) async {
        await renderer?.enqueueWhenReady(frame)
        guard !Task.isCancelled else { return }

        let frameDuration = frameRate.isFinite && frameRate > 0 ? 1 / frameRate : 0
        recordPresentationEnd(frame.presentationTime + frameDuration)
        if !videoPrimed {
            videoPrimed = true
            checkPrimeSatisfied()
        }

        let now = ContinuousClock.now
        if mirrorNextVideoFrame || lastFrameMirror.map({ now - $0 >= .milliseconds(250) }) ?? true {
            mirrorNextVideoFrame = false
            lastFrameMirror = now
            await delegate?.workerDidRenderVideoFrame(frame)
        }
        if lastStatsRefresh.map({ now - $0 >= .milliseconds(250) }) ?? true {
            lastStatsRefresh = now
            await delegate?.workerRefreshDebugStats(videoPTS: frame.presentationTime)
        }
    }

    /// Sends the batch to an HDMI receiver untouched when the selected stream is bitstreamed.
    private func routeToReceiver(_ batch: [FFmpegDemuxerPacket], decoder: MediaDecoder) async -> Bool {
        guard let source = decoder.bitstreamSource(for: batch) else {
            if bitstreamSource != nil {
                bitstreamSource = nil
                await audioOutput.stopBitstream()
            }
            return false
        }
        if bitstreamSource != nil, await audioOutput.bitstreamNeedsReroute() {
            // The receiver went away or the default output changed: try the current device.
            bitstreamSource = nil
            rejectedBitstreamSource = nil
            await audioOutput.stopBitstream()
        }
        if rejectedBitstreamSource != nil, BitstreamAudioOutput.currentOutputDevice != rejectedBitstreamDevice {
            rejectedBitstreamSource = nil
        }
        if source != bitstreamSource {
            guard source != rejectedBitstreamSource else { return false }
            if await audioOutput.prepareBitstream(source) {
                bitstreamSource = source
            } else {
                bitstreamSource = nil
                rejectedBitstreamSource = source
                rejectedBitstreamDevice = BitstreamAudioOutput.currentOutputDevice
                return false
            }
        }

        let packets = decoder.bitstreamPackets(batch)
        guard !packets.isEmpty else { return true }
        guard await audioOutput.waitUntilReady(), !Task.isCancelled else { return true }
        await audioOutput.enqueueBitstream(packets)
        if !hasSignaledAudio {
            hasSignaledAudio = true
            await delegate?.workerDidDetectAudio()
        }
        for packet in packets where packet.presentationTime.isFinite {
            let duration = max(0, packet.durationSeconds)
            recordPresentationEnd(packet.presentationTime + duration)
            if !audioPrimed { primedAudioDuration += duration }
        }
        if !audioPrimed, primedAudioDuration >= 0.10 {
            audioPrimed = true
            checkPrimeSatisfied()
        }
        return true
    }

    /// Returns `false` only if the system rejected the stream, so the caller can decode instead.
    private func processCompressedAudio(
        _ packets: [CompressedAudioPacket], format: CompressedAudioFormat
    ) async -> Bool {
        guard audioOutput.isEnabled, !packets.isEmpty else { return true }
        guard await audioOutput.waitUntilReady() else { return true }
        guard !Task.isCancelled else { return true }

        guard await audioOutput.enqueueCompressed(packets, format: format) else { return false }
        if !hasSignaledAudio {
            hasSignaledAudio = true
            await delegate?.workerDidDetectAudio()
        }
        for packet in packets {
            let start = packet.presentationTime + Double(packet.trimFrames) / format.sampleRate
            let duration = Double(packet.frameCount - packet.trimFrames) / format.sampleRate
            recordPresentationEnd(start + duration)
            if !audioPrimed { primedAudioDuration += duration }
        }
        if !audioPrimed, primedAudioDuration >= 0.10 {
            audioPrimed = true
            checkPrimeSatisfied()
        }
        return true
    }

    private func processAudioBatch(_ frames: sending [(AVAudioPCMBuffer, Double)]) async {
        guard audioOutput.isEnabled, !frames.isEmpty else { return }
        guard await audioOutput.waitUntilReady() else { return }
        guard !Task.isCancelled else { return }

        // Read the spans before the buffers go to the renderer, which owns them after.
        let spans = frames.compactMap { buffer, pts -> (pts: Double, duration: Double)? in
            guard buffer.format.sampleRate > 0 else { return nil }
            return (pts, Double(buffer.frameLength) / buffer.format.sampleRate)
        }
        await audioOutput.enqueueBatch(frames, volume: Float(volume))
        if !hasSignaledAudio {
            hasSignaledAudio = true
            await delegate?.workerDidDetectAudio()
        }
        for (pts, duration) in spans {
            recordPresentationEnd(pts + duration)
            if !audioPrimed { primedAudioDuration += duration }
        }
        if !audioPrimed {
            if primedAudioDuration >= 0.10 {
                audioPrimed = true
                checkPrimeSatisfied()
            }
        }
    }
}
