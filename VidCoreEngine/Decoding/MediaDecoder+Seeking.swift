import Foundation

public enum FrameStepDirection: Sendable {
    case backward
    case forward
}

extension MediaDecoder {
    /// QuickTime-style seek shows last picture starting at/before target; tolerance absorbs timescale rounding.
    static let seekTimestampTolerance = 0.001

    /// Picture on screen at `target`, or nil until a later picture shows where coverage ends.
    static func pictureShowing(_ target: Double, in frames: [FFmpegVideoFrame]) -> FFmpegVideoFrame? {
        guard let next = frames.firstIndex(where: { $0.presentationTime > target + seekTimestampTolerance })
        else { return nil }
        return frames[max(0, next - 1)]
    }


    struct SubtitlePacketKey: Hashable {
        let stream: Int32
        let pts: Int64
        let duration: Int64
        let data: Data

        init(_ packet: FFmpegDemuxerPacket) {
            stream = packet.streamIndex
            pts = packet.pts
            duration = packet.duration
            data = packet.data
        }
    }

    private struct SeekBudget {
        let preview: Bool
        let deadline: ContinuousClock.Instant
        let countsAllPackets: Bool
        var packetsRemaining: Int
        var bytesRemaining: Int64

        init(preview: Bool, packetLimit: Int? = nil) {
            self.preview = preview
            deadline = ContinuousClock.now + (preview ? .milliseconds(350) : .seconds(4))
            countsAllPackets = preview
            packetsRemaining = packetLimit ?? (preview ? 96 : 8_192)
            bytesRemaining = (preview ? 32 : 256) * 1_024 * 1_024
        }

        var hasHeadroom: Bool {
            if preview {
                return ContinuousClock.now + .milliseconds(120) < deadline
                    && packetsRemaining > 128 && bytesRemaining > 8 * 1_024 * 1_024
            }
            return ContinuousClock.now + .milliseconds(1_500) < deadline
                && packetsRemaining > 1_024 && bytesRemaining > 64 * 1_024 * 1_024
        }

        mutating func read(
            from demuxer: DemuxerActor, videoOnly: Bool = false, audioEndFloor: Double = .nan
        ) async throws -> FFmpegDemuxerPacket? {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, packetsRemaining > 0, bytesRemaining > 0
            else { throw MediaPlayerError.seekFailed }
            guard let packet = try await demuxer.demuxNextPacket(videoOnly: videoOnly, audioEndFloor: audioEndFloor) else { return nil }
            // Interleaved audio has thousands of small packets per GOP; committed seek bounds it by bytes/time.
            if countsAllPackets || packet.isVideo { packetsRemaining -= 1 }
            bytesRemaining -= packet.size
            guard bytesRemaining >= 0 else { throw MediaPlayerError.seekFailed }
            return packet
        }

        mutating func readBatch(
            from demuxer: DemuxerActor,
            maxCount: Int,
            videoOnly: Bool = false,
            audioEndFloor: Double = .nan
        ) async throws -> (packets: [FFmpegDemuxerPacket], reachedEOF: Bool) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, packetsRemaining > 0, bytesRemaining > 0
            else { throw MediaPlayerError.seekFailed }
            let count = countsAllPackets ? min(maxCount, packetsRemaining) : maxCount
            let (packets, reachedEOF) = try await demuxer.demuxPacketBatch(
                maxCount: count, videoOnly: videoOnly, audioEndFloor: audioEndFloor
            )
            for packet in packets {
                if countsAllPackets || packet.isVideo { packetsRemaining -= 1 }
                bytesRemaining -= packet.size
                guard bytesRemaining >= 0 else { throw MediaPlayerError.seekFailed }
            }
            return (packets, reachedEOF)
        }
    }

    /// Seeks on the elapsed playback timeline and primes the first video frame, if any.
    public func seek(to seconds: Double) async throws -> VideoFrame? {
        try await seek(to: seconds, preview: false)
    }

    public func seek(to seconds: Double, preview: Bool) async throws -> VideoFrame? {
        try await seek(to: seconds, preview: preview, frameStep: nil)
    }

    func seek(
        to seconds: Double, preview: Bool, frameStep: FrameStepDirection? = nil
    ) async throws -> VideoFrame? {
        guard seconds.isFinite else { throw MediaPlayerError.seekFailed }
        let target = frameStep == nil ? max(0, seconds) : seconds
        let started = withLock {
            guard !isClosed && !isSeeking else { return false }
            isSeeking = true
            pendingSeekPackets.removeAll()
            pendingSeekVideoFrames.removeAll()
            pendingSeekPacketIndex = 0
            seekPresentationFloor = nil
            seekAudioFloor = nil
            if !preview { lastSeekBreakdown = nil }
            return true
        }
        guard started else { throw CancellationError() }
        var breakdown = SeekDecoderBreakdown()

        defer {
            if !preview {
                let recorded = breakdown
                performUnderLock { lastSeekBreakdown = recorded }
            }
            demuxerActor.setSeekTimeout(0)
            if Task.isCancelled { demuxerActor.clearAbortIO() }
            performUnderLock { isSeeking = false }
        }

        let frame: VideoFrame? = try await withTaskCancellationHandler {
            // Recover long cues before video keyframe without decoding earlier video; separate bounded scan.
            var subtitlePreroll: [FFmpegDemuxerPacket] = []
            if !preview, withLock({ !subtitleDecoders.isEmpty }) {
                demuxerActor.setSeekTimeout(0.2)
                let prerollStart = ContinuousClock.now
                subtitlePreroll = await demuxerActor.subtitlePreroll(at: target)
                breakdown.subtitlePrerollMilliseconds = prerollStart.millisecondsElapsed
            }
            try Task.checkCancellation()
            var budget = SeekBudget(preview: preview)
            demuxerActor.setSeekTimeout(preview ? 0.35 : 4)
            async let flushVideo: Void? = videoDecoderActor?.flushCodecBuffers()
            async let flushAudio: Void? = decoderActor?.flushCodecBuffers()
            let audioPreroll = await demuxerActor.audioSeekPreroll()
            if videoInfo.width == 0 || videoInfo.height == 0 {
                try await demuxerActor.seek(to: max(0, target - audioPreroll))
                _ = await (flushVideo, flushAudio)
                try Task.checkCancellation()
                performUnderLock {
                    pendingSeekPackets = subtitlePreroll
                    seekAudioFloor = target
                }
                return nil
            }

            var retained: [FFmpegDemuxerPacket] = []
            let anchorStart = ContinuousClock.now
            guard var anchor = try await findSeekAnchor(
                target: target, audioPreroll: audioPreroll, budget: &budget, retained: &retained,
                precedingKeyframe: frameStep == .backward
            ) else {
                _ = await (flushVideo, flushAudio)
                throw MediaPlayerError.seekFailed
            }
            breakdown.anchorMilliseconds = anchorStart.millisecondsElapsed
            _ = await (flushVideo, flushAudio)
            try Task.checkCancellation()

            guard let decoder = videoDecoderActor else { throw MediaPlayerError.seekFailed }
            if !preview, await decoder.decodesEnhancementLayer,
               await decoder.enhancementLayerEntry(for: anchor) == .dependent {
                let enhancementStart = ContinuousClock.now
                anchor = try await enhancementLayerAnchor(
                    before: anchor, target: target, audioPreroll: audioPreroll, budget: &budget,
                    retained: &retained, decoder: decoder, precedingKeyframe: frameStep == .backward
                )
                breakdown.enhancementAnchorMilliseconds = enhancementStart.millisecondsElapsed
            }
            if anchor.isVideo, anchor.presentationTime.isFinite {
                breakdown.anchorDistance = target - anchor.presentationTime
            }
            let decodeStart = ContinuousClock.now
            var decodedFrames = 0
            var skippedFrames = 0
            let frame = try await seekDecodedVideo(
                anchor: anchor, target: target, preview: preview,
                audioPreroll: audioPreroll, budget: &budget, retained: &retained,
                decoder: decoder, frameStep: frameStep, decodedFrames: &decodedFrames,
                skippedFrames: &skippedFrames
            )
            breakdown.decodeMilliseconds = decodeStart.millisecondsElapsed
            breakdown.decodedFrames = decodedFrames
            breakdown.skippedFrames = skippedFrames
            if !subtitlePreroll.isEmpty {
                performUnderLock {
                    let warmed = Set(subtitlePreroll.map(SubtitlePacketKey.init))
                    pendingSeekPackets = subtitlePreroll + pendingSeekPackets.filter {
                        !$0.isSubtitle || !warmed.contains(SubtitlePacketKey($0))
                    }
                }
            }
            return frame
        } onCancel: {
            // This must reach libavformat even while the demux actor is busy.
            self.demuxerActor.requestAbortIO()
        }
        if !preview {
            try await seekExternalAudio(to: withLock { seekAudioFloor } ?? target)
        }
        return frame
    }

    func scrubAnchor(
        at target: Double, precedingKeyframe: Bool = false, preview: Bool = true
    ) async throws -> FFmpegDemuxerPacket? {
        // A DTS-based demuxer can need several reads between earlier seek attempts.
        var budget = SeekBudget(preview: preview, packetLimit: preview ? 1_024 : 4_096)
        var ignored: [FFmpegDemuxerPacket] = []
        guard let anchor = try await findSeekAnchor(
            target: target, audioPreroll: 0, budget: &budget, retained: &ignored,
            retainOtherStreams: false, precedingKeyframe: precedingKeyframe
        ) else {
            return nil
        }
        if let decoder = videoDecoderActor,
           await decoder.decodesEnhancementLayer,
           await decoder.enhancementLayerEntry(for: anchor) == .dependent {
            return try await enhancementLayerAnchor(
                before: anchor, target: target, audioPreroll: 0, budget: &budget,
                retained: &ignored, decoder: decoder, retainOtherStreams: false,
                precedingKeyframe: precedingKeyframe
            )
        }
        return anchor
    }

    private func findSeekAnchor(
        target: Double,
        audioPreroll: Double,
        budget: inout SeekBudget,
        retained: inout [FFmpegDemuxerPacket],
        retainOtherStreams: Bool = true,
        precedingKeyframe: Bool = false
    ) async throws -> FFmpegDemuxerPacket? {
        var previousPosition: Double?
        var lastSeekError: DemuxError?
        for backoff in [0.0, 0.25, 2, 10, 30, 120] {
            // DTS-based demuxers can have first keyframe DTS before elapsed zero though PTS is visible.
            let position = max(-1, target - backoff)
            guard position != previousPosition else { break }
            previousPosition = position
            retained.removeAll(keepingCapacity: true)
            do {
                try await demuxerActor.seek(to: position)
                lastSeekError = nil
            } catch let error as DemuxError {
                guard ContinuousClock.now < budget.deadline else { throw error }
                lastSeekError = error
                continue
            }

            while let packet = try await budget.read(
                from: demuxerActor, videoOnly: !retainOtherStreams,
                audioEndFloor: precedingKeyframe ? .nan : target - audioPreroll
            ) {
                if !packet.isVideo {
                    if retainOtherStreams,
                        precedingKeyframe || shouldRetain(packet, target: target, audioPreroll: audioPreroll)
                    {
                        retained.append(packet)
                    }
                    continue
                }

                // Some demuxers land without decodable video; retry earlier before a keyframe past target.
                let lastAttempt = position == -1 || backoff == 120
                if packet.isKeyframe {
                    let reachesTarget = precedingKeyframe
                        ? packet.presentationTime >= target
                        : packet.presentationTime > target
                    if !packet.presentationTime.isFinite || !reachesTarget || lastAttempt {
                        return packet
                    }
                    break
                }
                if !lastAttempt && (backoff == 0 || packet.presentationTime >= target + 0.25) {
                    break
                }
            }
        }
        if let lastSeekError { throw lastSeekError }
        return nil
    }

    /// P7 EL can place IRAPs apart from base; if anchor lacks both, seek to latest base keyframe before an EL
    /// IRAP, else keep anchor.
    private func enhancementLayerAnchor(
        before anchor: FFmpegDemuxerPacket,
        target: Double,
        audioPreroll: Double,
        budget: inout SeekBudget,
        retained: inout [FFmpegDemuxerPacket],
        decoder: DecoderActor,
        retainOtherStreams: Bool = true,
        precedingKeyframe: Bool
    ) async throws -> FFmpegDemuxerPacket {
        let anchorTime = anchor.presentationTime
        var bestAnchorTime: Double?
        for backoff in [2.0, 6.0] where anchorTime.isFinite && budget.hasHeadroom {
            do {
                try await demuxerActor.seek(to: max(-1, anchorTime - backoff))
            } catch is DemuxError {
                continue
            }
            var candidateBLTime: Double?
            while budget.hasHeadroom, let packet = try await budget.read(
                from: demuxerActor, videoOnly: true
            ) {
                // Every picture decoded before the anchor is shown before it.
                guard packet.presentationTime.isFinite, packet.presentationTime < anchorTime else { break }
                if packet.isKeyframe {
                    candidateBLTime = packet.presentationTime
                }
                if let blTime = candidateBLTime,
                   await decoder.enhancementLayerEntry(for: packet) == .randomAccess {
                    bestAnchorTime = blTime
                }
            }
            if bestAnchorTime != nil { break }
        }
        retained.removeAll(keepingCapacity: true)
        let seekTarget = bestAnchorTime ?? target
        let seekPreceding = bestAnchorTime != nil ? false : precedingKeyframe
        guard let restored = try await findSeekAnchor(
            target: seekTarget, audioPreroll: audioPreroll, budget: &budget, retained: &retained,
            retainOtherStreams: retainOtherStreams, precedingKeyframe: seekPreceding
        ) else { throw MediaPlayerError.seekFailed }
        return restored
    }

    private func shouldRetain(
        _ packet: FFmpegDemuxerPacket, target: Double, audioPreroll: Double
    ) -> Bool {
        guard packet.presentationTime.isFinite else { return true }
        if packet.isAudio {
            return packet.presentationTime + max(0, packet.durationSeconds) >= target - audioPreroll
        }
        let duration = packet.durationSeconds > 0 ? packet.durationSeconds : 3
        return packet.presentationTime + duration >= target
    }

    private func seekDecodedVideo(
        anchor: FFmpegDemuxerPacket, target: Double, preview: Bool, audioPreroll: Double,
        budget: inout SeekBudget, retained: inout [FFmpegDemuxerPacket], decoder: DecoderActor,
        frameStep: FrameStepDirection?, decodedFrames: inout Int, skippedFrames: inout Int
    ) async throws -> VideoFrame? {
        let threshold = preview ? -Double.infinity : target
        var selected: FFmpegVideoFrame?
        var lastFrame: FFmpegVideoFrame?
        var followingFrames: [FFmpegVideoFrame] = []

        func consider(_ frame: FFmpegVideoFrame) {
            decodedFrames += 1
            if selected != nil {
                followingFrames.append(frame)
                return
            }
            let time = frame.presentationTime
            // Ordinary seek keeps covering picture known once a later picture arrives; frame steps/previews differ.
            let showsCoveringPicture = frameStep == nil && !preview
            let reachedTarget = frameStep == .forward ? time > threshold
                : showsCoveringPicture ? time > threshold + Self.seekTimestampTolerance
                : time >= threshold
            if reachedTarget, frameStep == .backward || showsCoveringPicture, let lastFrame {
                selected = lastFrame
                followingFrames.append(frame)
            } else if reachedTarget {
                selected = frame
            } else {
                lastFrame = frame
            }
        }

        if anchor.isVideo {
            for frame in await decoder.decodeVideoPackets([anchor]) ?? [] {
                consider(frame)
            }
        } else if frameStep == .backward || shouldRetain(anchor, target: target, audioPreroll: audioPreroll) {
            retained.append(anchor)
        }

        // Skip unreferenced pictures superseded before target; two frame durations keep covering picture.
        let skipCutoff = frameStep == nil && !preview && videoInfo.frameRate > 0
            ? target - 2 / videoInfo.frameRate : -Double.infinity
        if skipCutoff.isFinite, anchor.isVideo {
            await decoder.beginSkippingUnreferenced(from: anchor)
        }
        var reachedEOF = false
        let audioEndFloor = frameStep == .backward ? .nan : target - audioPreroll
        let latestPTS = target + Self.seekTimestampTolerance
        // Paired FEL output arrives in decode order; allow same four-picture reorder window as dense scrub previews.
        func awaitingReorderedPicture() -> Bool {
            guard let candidate = selected, candidate.enhancementPixelBuffer != nil,
                frameStep == nil, !preview, videoInfo.frameRate > 0,
                latestPTS >= candidate.presentationTime + 1 / videoInfo.frameRate
            else { return false }
            return followingFrames.count <= 4 && !followingFrames.contains {
                $0.presentationTime <= latestPTS
                    && $0.presentationTime + 1 / videoInfo.frameRate > latestPTS
            }
        }
        while selected == nil || awaitingReorderedPicture() {
            let (batch, eof) = try await budget.readBatch(
                from: demuxerActor, maxCount: 16, audioEndFloor: audioEndFloor
            )
            var videoBatch: [FFmpegDemuxerPacket] = []
            for pkt in batch {
                if pkt.isVideo {
                    videoBatch.append(pkt)
                } else if frameStep == .backward || shouldRetain(pkt, target: target, audioPreroll: audioPreroll) {
                    retained.append(pkt)
                }
            }
            if skipCutoff.isFinite, !videoBatch.isEmpty {
                let (kept, dropped) = await decoder.droppingUnreferenced(videoBatch, before: skipCutoff)
                videoBatch = kept
                skippedFrames += dropped
            }
            if !videoBatch.isEmpty {
                for frame in await decoder.decodeVideoPackets(videoBatch) ?? [] {
                    consider(frame)
                }
            }
            if eof {
                reachedEOF = true
                break
            }
        }

        if reachedEOF && (selected == nil || awaitingReorderedPicture()) {
            await decoder.flushMediaDecoder()
            while let frame = await decoder.drainVideoFrame() {
                try Task.checkCancellation()
                consider(frame)
            }
            // Restore the decoder's ability to accept packets after draining.
            await decoder.flushCodecBuffers()
        }
        if let candidate = selected, candidate.enhancementPixelBuffer != nil, frameStep == nil, !preview,
            followingFrames.contains(where: { $0.presentationTime <= latestPTS })
        {
            let ordered = ([candidate] + followingFrames).sorted { $0.presentationTime < $1.presentationTime }
            if let index = ordered.lastIndex(where: { $0.presentationTime <= latestPTS }) {
                selected = ordered[index]
                followingFrames = Array(ordered[(index + 1)...])
            }
        }
        guard let frame = selected ?? lastFrame else { throw MediaPlayerError.seekFailed }
        try Task.checkCancellation()
        let result = makeVideoFrame(frame)
        let audioFloor: Double
        if frameStep != nil {
            audioFloor = result.presentationTime
        } else if !preview, frame.presentationTime.isFinite,
            frame.presentationTime >= target, frame.presentationTime - target < 0.5
        {
            audioFloor = frame.presentationTime
        } else {
            audioFloor = target
        }
        performUnderLock {
            pendingSeekPackets = frameStep == .backward
                ? retained.filter { shouldRetain($0, target: audioFloor, audioPreroll: audioPreroll) }
                : retained
            pendingSeekVideoFrames = followingFrames.map(makeVideoFrame)
            seekPresentationFloor = frame.presentationTime
            seekAudioFloor = audioFloor
        }
        return result
    }

    /// Decodes buffered video for a short forward seek without touching demuxer; nil if not past `target`.
    func seekForwardInBufferedPackets(
        to target: Double,
        videoPackets: inout [FFmpegDemuxerPacket]
    ) async throws -> VideoFrame? {
        try Task.checkCancellation()
        guard target.isFinite, let decoder = videoDecoderActor else { return nil }

        let started = withLock {
            guard !isClosed && !isSeeking else { return false }
            isSeeking = true
            pendingSeekPackets.removeAll()
            pendingSeekVideoFrames.removeAll()
            pendingSeekPacketIndex = 0
            seekPresentationFloor = nil
            seekAudioFloor = nil
            return true
        }
        guard started else { throw CancellationError() }
        defer { performUnderLock { isSeeking = false } }

        var firstBatch = 12
        var skipCutoff: Double?
        if let kfIdx = videoPackets.lastIndex(where: {
            $0.isKeyframe && $0.presentationTime.isFinite && $0.presentationTime <= target
        }), kfIdx > 0 {
            let decodesEL = await decoder.decodesEnhancementLayer
            let canJump: Bool
            if !decodesEL {
                canJump = true
            } else {
                canJump = await decoder.enhancementLayerEntry(for: videoPackets[kfIdx]) == .randomAccess
            }
            if canJump {
                videoPackets.removeFirst(kfIdx)
                await decoder.flushCodecBuffers()
                // Start reference tracking only at fresh RAP; keep covering packet across long VFR gap.
                if !decodesEL, videoInfo.frameRate > 0 {
                    let latest = target + Self.seekTimestampTolerance
                    var covering = -Double.infinity
                    var throughTarget = 0
                    for packet in videoPackets {
                        let pts = packet.presentationTime
                        if pts.isFinite, pts <= latest {
                            covering = max(covering, pts)
                            throughTarget += 1
                        }
                    }
                    // Fetch past target plus VT four-picture reorder window; bound cancellation checks and
                    // live surfaces.
                    firstBatch = min(18, throughTarget + 5)
                    if covering.isFinite {
                        skipCutoff = min(covering, target - 2 / videoInfo.frameRate)
                        await decoder.beginSkippingUnreferenced(from: videoPackets[0])
                    }
                }
            }
        }

        var selected: FFmpegVideoFrame?
        var lastFrame: FFmpegVideoFrame?
        var followingFrames: [FFmpegVideoFrame] = []

        func consider(_ frame: FFmpegVideoFrame) {
            if selected != nil {
                followingFrames.append(frame)
                return
            }
            let time = frame.presentationTime
            if time > target + Self.seekTimestampTolerance, let lastFrame {
                selected = lastFrame
                followingFrames.append(frame)
            } else if time > target + Self.seekTimestampTolerance {
                selected = frame
            } else {
                lastFrame = frame
            }
        }

        var cursor = 0
        while selected == nil && cursor < videoPackets.count {
            try Task.checkCancellation()
            let batchSize = cursor == 0 ? firstBatch : (skipCutoff == nil ? 12 : 6)
            let end = min(cursor + batchSize, videoPackets.count)
            var batch: [FFmpegDemuxerPacket]
            if let skipCutoff {
                // The anchor was already inspected and must always reach the decoder.
                let rest = Array(videoPackets[max(1, cursor)..<end])
                batch = await decoder.droppingUnreferenced(rest, before: skipCutoff).kept
                if cursor == 0 { batch.insert(videoPackets[0], at: 0) }
            } else {
                batch = Array(videoPackets[cursor..<end])
            }
            cursor = end
            if batch.isEmpty { continue }
            for frame in await decoder.decodeVideoPackets(batch) ?? [] {
                consider(frame)
            }
        }
        if selected == nil {
            await decoder.flushMediaDecoder()
            while let frame = await decoder.drainVideoFrame() {
                try Task.checkCancellation()
                consider(frame)
            }
        }

        guard let frame = selected else { return nil }
        videoPackets.removeFirst(cursor)

        await decoderActor?.flushCodecBuffers()
        try Task.checkCancellation()

        let result = makeVideoFrame(frame)
        let audioFloor: Double
        if frame.presentationTime.isFinite, frame.presentationTime >= target, frame.presentationTime - target < 0.5 {
            audioFloor = frame.presentationTime
        } else {
            audioFloor = target
        }

        performUnderLock {
            pendingSeekVideoFrames = followingFrames.map(makeVideoFrame)
            seekPresentationFloor = frame.presentationTime
            seekAudioFloor = audioFloor
        }

        if usesExternalAudio {
            try await seekExternalAudio(to: audioFloor)
        }
        return result
    }
}
