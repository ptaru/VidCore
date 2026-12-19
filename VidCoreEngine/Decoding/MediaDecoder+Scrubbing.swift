import CoreVideo
import Foundation

extension MediaDecoder {
    public final class DecodedScrubSession {
        #if os(iOS)
        public static let maxCachedBytes = 384 * 1024 * 1024
        static let backwardMaxCachedBytes = 512 * 1024 * 1024
        #else
        public static let maxCachedBytes = 512 * 1024 * 1024
        /// Backward motion keeps a whole GOP of 4K pictures: decoding one GOP must not evict its own start.
        static let backwardMaxCachedBytes = 1024 * 1024 * 1024
        #endif
        static let maxCachedFrames = 180

        struct Segment {
            var frames: [FFmpegVideoFrame] = []
            var frameBytes: [Int] = []
            var bytes = 0
            var atStart = false
            var atEnd = false
            var lastAccess: UInt64 = 0
            var nextKeyframePTS: Double?
            var nextKeyframeQueried = false
            var audioPackets: [FFmpegDemuxerPacket] = []
            var subtitlePackets: [FFmpegDemuxerPacket] = []
            var prerollSubtitlePackets: [FFmpegDemuxerPacket] = []
            var audioFloor: Double?
            /// True only when the demuxer and video decoder are cleanly positioned right after `frames.last`.
            var isCommitClean = false
            /// Decoded for one target, skipping unreferenced pictures: `frames` has gaps, so only
            /// a picture known to cover a time is looked up and it is never stepped or committed.
            /// Continues toward the same or a later target until it stops.
            var isSparse = false
            /// A sparse segment stopped at its target's picture and dropped the packets after it.
            var isStopped = false
        }

        let decoder: DecoderActor
        /// Nominal picture duration, for looking up pictures in sparse segments; zero when unknown.
        var frameDuration: Double = 0
        let readsSubtitles: Bool
        let retainsAudioForCommit: Bool
        var target: Double?
        var segments: [Segment] = []
        var activeSegmentIndex: Int?
        var accessCounter: UInt64 = 0
        var totalCachedBytes = 0
        var totalCachedFrames = 0
        var subtitleFrames: [SubtitleFrame] = []
        var prerollPackets: Set<SubtitlePacketKey> = []
        static let reverseAudioSeconds = 6.0
        var reverseTarget: Double?
        var reverseWindow = Segment()

        /// Pictures left before the start of a segment when backward motion starts decoding the GOP before it.
        static let backwardPrefetchLead = 16
        static let scrubBackwardPrefetchLead = 48
        static let backwardRunwayByteLimit = 192 * 1024 * 1024

        /// The slider's covering pictures while the decoder changes anchors to the earlier GOP.
        func reversePreroll(near time: Double) -> (target: Double, frames: [FFmpegVideoFrame])? {
            guard let start = earlierGOPStart(near: time, lead: Self.scrubBackwardPrefetchLead, seconds: 2.0) else { return nil }
            let frames = backwardRunway(
                from: time, maxFrames: 60, includingSuccessor: true,
                byteLimit: Self.backwardMaxCachedBytes - maxCachedBytes
            )
            // A gesture can only resolve the covering picture once its successor shows where it ends.
            guard let last = frames.last, last.presentationTime > time + MediaDecoder.seekTimestampTolerance
            else { return nil }
            return (max(0, start - 2 * MediaDecoder.seekTimestampTolerance), frames)
        }

        /// The segment holding `sourceTime`, preferring the earliest when segments overlap.
        private func segmentIndex(holding sourceTime: Double) -> Int? {
            let tolerance = MediaDecoder.seekTimestampTolerance
            return segments.indices.filter { index in
                guard !segments[index].isSparse,
                    let first = segments[index].frames.first, let last = segments[index].frames.last else { return false }
                return sourceTime >= first.presentationTime - tolerance && sourceTime <= last.presentationTime + tolerance
            }.min { segments[$0].frames[0].presentationTime < segments[$1].frames[0].presentationTime }
        }

        /// Cached pictures leading back from the one showing `sourceTime`, oldest first, from its
        /// segment, ending with its successor when asked. Bounded by count and (unless nil) bytes,
        /// keeping at least two.
        func backwardRunway(
            from sourceTime: Double, maxFrames: Int, includingSuccessor: Bool,
            byteLimit: Int? = backwardRunwayByteLimit
        ) -> [FFmpegVideoFrame] {
            guard let index = segmentIndex(holding: sourceTime) else { return [] }
            let segment = segments[index]
            let tolerance = MediaDecoder.seekTimestampTolerance
            guard let showing = segment.frames.lastIndex(where: { $0.presentationTime <= sourceTime + tolerance })
            else { return [] }
            let end = includingSuccessor ? min(showing + 1, segment.frames.count - 1) : showing
            var bytes = 0
            var frames: [FFmpegVideoFrame] = []
            for i in (0...end).reversed().prefix(maxFrames) {
                let frame = segment.frames[i]
                bytes += segment.frameBytes[i] + (frame.enhancementPixelBuffer.map(Self.bufferSize) ?? 0)
                if let byteLimit, bytes > byteLimit && frames.count >= 2 { break }
                frames.append(frame)
            }
            touchSegment(index)
            return frames.reversed()
        }

        /// Cached pictures after `sourceTime`, oldest first, from the segment reaching furthest
        /// past it, and whether that segment ends the stream.
        func forwardRunway(from sourceTime: Double) -> (frames: [FFmpegVideoFrame], atEnd: Bool) {
            let tolerance = MediaDecoder.seekTimestampTolerance
            guard let index = segments.indices.filter({ index in
                guard !segments[index].isSparse,
                    let first = segments[index].frames.first, let last = segments[index].frames.last else { return false }
                return sourceTime >= first.presentationTime - tolerance && sourceTime <= last.presentationTime + tolerance
            }).max(by: { segments[$0].frames.last!.presentationTime < segments[$1].frames.last!.presentationTime })
            else { return ([], false) }
            touchSegment(index)
            let segment = segments[index]
            return (segment.frames.filter { $0.presentationTime > sourceTime + tolerance }, segment.atEnd)
        }

        /// Start of the segment holding `sourceTime` once backward motion is close enough to decode
        /// the GOP before; nil at stream start, when already cached, or after that decode failed.
        func earlierGOPStart(
            near sourceTime: Double,
            lead: Int = DecodedScrubSession.backwardPrefetchLead,
            seconds: Double = 0.5
        ) -> Double? {
            guard let index = segmentIndex(holding: sourceTime) else { return nil }
            let segment = segments[index]
            guard !segment.atStart, let start = segment.frames.first?.presentationTime, start > 0 else { return nil }
            let remaining = segment.frames.prefix { $0.presentationTime < sourceTime }.count
            guard remaining <= lead || sourceTime - start <= seconds else { return nil }
            let target = max(0, start - 2 * MediaDecoder.seekTimestampTolerance)
            guard cachedFrame(at: target) == nil else { return nil }
            return start
        }

        let maxCachedBytes: Int

        init(
            decoder: DecoderActor, readsSubtitles: Bool, retainsAudioForCommit: Bool = false,
            maxCachedBytes: Int = DecodedScrubSession.maxCachedBytes
        ) {
            self.decoder = decoder
            self.maxCachedBytes = maxCachedBytes
            self.readsSubtitles = readsSubtitles
            self.retainsAudioForCommit = retainsAudioForCommit
        }

        /// The picture in a sparse segment whose own duration covers `target`, since it cannot
        /// rely on a successor to say where a picture ends.
        func sparsePicture(_ target: Double, in segment: Segment) -> FFmpegVideoFrame? {
            guard frameDuration > 0 else { return nil }
            let tolerance = MediaDecoder.seekTimestampTolerance
            return segment.frames
                .filter { $0.presentationTime <= target + tolerance && target < $0.presentationTime + frameDuration - tolerance }
                .max { $0.presentationTime < $1.presentationTime }
        }

        /// The picture showing `target` in a fully decoded segment once safe to say so. Pictures
        /// arrive in decode order, so a later picture alone does not prove the one before covers
        /// `target`; trust a short-duration picture only a few pictures past its successor.
        func settledPicture(_ target: Double, in segment: Segment) -> FFmpegVideoFrame? {
            guard let frame = MediaDecoder.pictureShowing(target, in: segment.frames) else { return nil }
            guard frameDuration > 0, !segment.atEnd,
                target >= frame.presentationTime + frameDuration - MediaDecoder.seekTimestampTolerance
            else { return frame }
            guard let successor = segment.frames.first(where: { $0.presentationTime > frame.presentationTime }),
                let last = segment.frames.last
            else { return nil }
            return last.presentationTime >= successor.presentationTime + 4 * frameDuration ? frame : nil
        }

        var activeSegment: Segment? {
            guard let activeSegmentIndex, segments.indices.contains(activeSegmentIndex) else { return nil }
            return segments[activeSegmentIndex]
        }

        func takeSubtitleFrames() -> [SubtitleFrame] {
            defer { subtitleFrames.removeAll() }
            return subtitleFrames
        }

        /// Forces the next preview to seek while keeping previously decoded segments for cache hits.
        public func invalidate() {
            target = nil
            markDirty()
            activeSegmentIndex = nil
        }

        @discardableResult
        func withActiveSegment<T>(_ body: (inout Segment) -> T) -> T? {
            guard let idx = activeSegmentIndex, segments.indices.contains(idx) else { return nil }
            return body(&segments[idx])
        }

        func markDirty() {
            withActiveSegment { $0.isCommitClean = false }
        }

        func beginNewSegment() {
            markDirty()
            accessCounter &+= 1
            var segment = Segment()
            segment.lastAccess = accessCounter
            segments.append(segment)
            activeSegmentIndex = segments.count - 1
            evictIfNeeded()
        }

        func touchSegment(_ index: Int) {
            guard segments.indices.contains(index) else { return }
            accessCounter &+= 1
            segments[index].lastAccess = accessCounter
        }

        func cachedFrame(at target: Double) -> FFmpegVideoFrame? {
            if let first = reverseWindow.frames.first, first.presentationTime <= target,
                let picture = settledPicture(target, in: reverseWindow) { return picture }
            var order = Array(segments.indices)
            order.sort { lhs, rhs in
                if lhs == activeSegmentIndex { return true }
                if rhs == activeSegmentIndex { return false }
                return segments[lhs].lastAccess > segments[rhs].lastAccess
            }
            for idx in order {
                let seg = segments[idx]
                if seg.isSparse {
                    if let frame = sparsePicture(target, in: seg) {
                        touchSegment(idx)
                        return frame
                    }
                    continue
                }
                guard let first = seg.frames.first, target >= first.presentationTime else { continue }
                if let frame = settledPicture(target, in: seg) {
                    touchSegment(idx)
                    return frame
                }
                if seg.atEnd, let last = seg.frames.last, target >= last.presentationTime {
                    touchSegment(idx)
                    return last
                }
            }
            return nil
        }

        /// Smoothed time to demux and decode one video packet in the preview worker.
        var decodeCostMilliseconds: Double?

        /// Below this cost a short GOP can decode on demand without disturbing the active
        /// segment or splitting efficient small batches.
        var benefitsFromShortSlices: Bool { (decodeCostMilliseconds ?? 0) >= 3.5 }

        func noteDecodeDuration(_ duration: Duration, videoPackets: Int) {
            let elapsed = (Double(duration.components.seconds)
                + Double(duration.components.attoseconds) * 1e-18) * 1000
            guard videoPackets > 0, elapsed > 0 else { return }
            let sample = elapsed / Double(videoPackets)
            decodeCostMilliseconds = decodeCostMilliseconds.map { $0 + 0.25 * (sample - $0) } ?? sample
        }

        /// The decoded picture nearest `target` not past it, for progress previews while the
        /// exact covering picture decodes.
        func progressPicture(
            toward target: Double, requiringEnhancement: Bool
        ) -> FFmpegVideoFrame? {
            guard let active = activeSegment else { return nil }
            let tolerance = MediaDecoder.seekTimestampTolerance
            var best: FFmpegVideoFrame?
            var bestDistance = Double.infinity
            for frame in active.frames {
                let time = frame.presentationTime
                guard time.isFinite, time <= target + tolerance,
                    !requiringEnhancement || frame.enhancementPixelBuffer != nil
                else { continue }
                let distance = abs(target - time)
                if distance < bestDistance {
                    best = frame
                    bestDistance = distance
                }
            }
            return best
        }

        func cachedFrameStep(_ direction: FrameStepDirection, from sourceTime: Double) -> FFmpegVideoFrame? {
            var order = Array(segments.indices)
            order.sort { lhs, rhs in
                if lhs == activeSegmentIndex { return true }
                if rhs == activeSegmentIndex { return false }
                return segments[lhs].lastAccess > segments[rhs].lastAccess
            }
            for idx in order {
                let seg = segments[idx]
                guard !seg.isSparse, let first = seg.frames.first, let last = seg.frames.last else { continue }
                guard sourceTime >= first.presentationTime - MediaDecoder.seekTimestampTolerance,
                    sourceTime <= last.presentationTime + MediaDecoder.seekTimestampTolerance
                else { continue }
                switch direction {
                case .forward:
                    if let next = seg.frames.first(where: { $0.presentationTime > sourceTime }) {
                        touchSegment(idx)
                        return next
                    }
                case .backward:
                    if let prev = seg.frames.last(where: { $0.presentationTime < sourceTime }) {
                        touchSegment(idx)
                        return prev
                    }
                }
            }
            return nil
        }

        func cache(_ frame: FFmpegVideoFrame) {
            guard frame.presentationTime.isFinite else { return }
            if activeSegment == nil {
                beginNewSegment()
            }
            let size = Self.bufferSize(frame.pixelBuffer)
            withActiveSegment { seg in
                // Keep display order: pictures can be decoded after a later one.
                let index = seg.frames.last.map { frame.presentationTime >= $0.presentationTime } ?? true
                    ? seg.frames.endIndex
                    : (seg.frames.lastIndex { $0.presentationTime <= frame.presentationTime } ?? -1) + 1
                seg.frames.insert(frame, at: index)
                seg.frameBytes.insert(size, at: index)
                seg.bytes += size
                accessCounter &+= 1
                seg.lastAccess = accessCounter
            }
            totalCachedBytes += size
            totalCachedFrames += 1
            evictIfNeeded()
        }

        private func evictIfNeeded() {
            while totalCachedFrames > Self.maxCachedFrames || totalCachedBytes > maxCachedBytes {
                if let victimIdx = segments.indices
                    .filter({ $0 != activeSegmentIndex })
                    .min(by: { segments[$0].lastAccess < segments[$1].lastAccess })
                {
                    let removed = segments.remove(at: victimIdx)
                    totalCachedBytes -= removed.bytes
                    totalCachedFrames -= removed.frames.count
                    if let active = activeSegmentIndex, victimIdx < active {
                        activeSegmentIndex = active - 1
                    }
                    continue
                }
                guard let activeIdx = activeSegmentIndex,
                    segments.indices.contains(activeIdx),
                    segments[activeIdx].frames.count > 1
                else {
                    break
                }
                segments[activeIdx].frames.removeFirst()
                let removedSize = segments[activeIdx].frameBytes.removeFirst()
                segments[activeIdx].bytes -= removedSize
                totalCachedBytes -= removedSize
                totalCachedFrames -= 1
                // Trimming the front leaves audio/frame alignment incomplete if a later seek lands
                // before frames.first, which `pictureShowing` already guards.
            }
        }

        static func bufferSize(_ buffer: CVPixelBuffer) -> Int {
            let contiguousSize = CVPixelBufferGetDataSize(buffer)
            if contiguousSize > 0 { return contiguousSize }

            if !CVPixelBufferIsPlanar(buffer) {
                return CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
            }
            return (0..<CVPixelBufferGetPlaneCount(buffer)).reduce(0) { bytes, plane in
                bytes + CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) *
                    CVPixelBufferGetHeightOfPlane(buffer, plane)
            }
        }
    }

    public enum ScrubPreview {
        case frame(VideoFrame?)
        case needsMore(VideoFrame?)
    }

    public func makeScrubSession(
        retainAudioForCommit: Bool = false, maxCachedBytes: Int = DecodedScrubSession.maxCachedBytes
    ) -> DecodedScrubSession? {
        guard videoInfo.width > 0, videoInfo.height > 0, let videoDecoderActor else { return nil }
        let session = DecodedScrubSession(
            decoder: videoDecoderActor,
            readsSubtitles: withLock { !subtitleDecoders.isEmpty },
            retainsAudioForCommit: retainAudioForCommit,
            maxCachedBytes: maxCachedBytes
        )
        if videoInfo.frameRate > 0 { session.frameDuration = 1 / videoInfo.frameRate }
        return session
    }

    /// Use spare time after a cache hit for one bounded slice; keep current pictures alive if
    /// decoding the previous GOP evicts their segment.
    func prefetchSliderReverse(near time: Double, session: DecodedScrubSession) async throws {
        guard !session.readsSubtitles else { return }
        if let first = session.reverseWindow.frames.first, let last = session.reverseWindow.frames.last,
            time < first.presentationTime || time >= last.presentationTime {
            session.reverseWindow = .init()
            session.reverseTarget = nil
        }
        if session.reverseWindow.frames.isEmpty {
            guard let runway = session.reversePreroll(near: time),
                let first = runway.frames.first, first.presentationTime - runway.target < 0.01,
                time - runway.target > 0.25 else { return }
            session.reverseWindow.frames = runway.frames
            session.reverseTarget = runway.target
        }
        guard let target = session.reverseTarget, time > target else { return }
        if case .frame = try await scrubPreview(to: target, session: session, reversePreroll: true) {
            session.reverseTarget = nil
        }
    }

    /// Playback workers are stopped while the scrub session owns demuxing. `skipsUnreferenced`:
    /// for a jump, decode only target-needed pictures and stop (sparse segment). `reportsProgress`:
    /// report nearest decoded picture in `needsMore`; `moving` shortens slices so pointer changes win.
    public func scrubPreview(
        to target: Double, session: DecodedScrubSession, reversePreroll: Bool = false,
        skipsUnreferenced: Bool = false, reportsProgress: Bool = false, moving: Bool = false
    ) async throws -> ScrubPreview {
        try Task.checkCancellation()
        // A cache hit does not reposition the decoder.
        if let frame = session.cachedFrame(at: target) {
            return .frame(makeVideoFrame(frame))
        }

        let seekTimeout = reversePreroll ? 0.035 : 0.35
        demuxerActor.setSeekTimeout(seekTimeout)
        defer { demuxerActor.setSeekTimeout(0) }

        let needsSeek: Bool
        if let active = session.activeSegment, active.isSparse,
            active.isStopped || target < (session.target ?? .infinity)
        {
            // Pictures before the previous target were skipped, and a stopped segment has none after.
            needsSeek = true
        } else if let active = session.activeSegment, let previousTarget = session.target {
            let beforeCache = active.frames.first.map { target < $0.presentationTime } ?? (target < previousTarget)
            let currentPos = active.frames.last?.presentationTime ?? previousTarget
            if beforeCache {
                needsSeek = true
            } else if target > previousTarget, target - currentPos > 1.0 {
                if !active.nextKeyframeQueried {
                    let nextKF = await demuxerActor.nextKeyframeTime(after: currentPos)
                    session.withActiveSegment {
                        $0.nextKeyframePTS = nextKF
                        $0.nextKeyframeQueried = true
                    }
                }
                if let nextKF = session.activeSegment?.nextKeyframePTS {
                    needsSeek = target >= nextKF
                } else {
                    needsSeek = target - currentPos > 2
                }
            } else {
                needsSeek = false
            }
        } else {
            needsSeek = true
        }

        let audioPreroll = session.retainsAudioForCommit ? await demuxerActor.audioSeekPreroll() : 0
        let decodesEL = await session.decoder.decodesEnhancementLayer

        if needsSeek {
            session.target = nil
            session.beginNewSegment()
            await session.decoder.flushCodecBuffers()
            if session.readsSubtitles {
                await primeScrubSubtitles(at: target, session: session)
                try Task.checkCancellation()
                demuxerActor.setSeekTimeout(seekTimeout)
            }
            guard let anchor = try await scrubAnchor(at: target) else { return .frame(nil) }
            session.target = target
            if session.retainsAudioForCommit {
                // Keep up to six seconds of reverse audio, never claiming packets before the anchor.
                let floor = min(target - audioPreroll, max(anchor.presentationTime, target - DecodedScrubSession.reverseAudioSeconds - audioPreroll))
                session.withActiveSegment { $0.audioFloor = floor }
            }
            let anchorStarted = ContinuousClock.now
            await decodeScrubPacketBatch([anchor], session: session)
            if session.activeSegment?.frames.isEmpty == true,
                let drained = await session.decoder.drainVideoReorderWindow()
            {
                for frame in drained {
                    session.cache(frame)
                }
            }
            session.noteDecodeDuration(ContinuousClock.now - anchorStarted, videoPackets: 1)
            if skipsUnreferenced, !reversePreroll, session.frameDuration > 0,
                anchor.presentationTime <= target + Self.seekTimestampTolerance
            {
                session.withActiveSegment { $0.isSparse = true }
                await session.decoder.beginSkippingUnreferenced(from: anchor)
            }
        } else {
            session.target = target
            if session.retainsAudioForCommit {
                let floor = target - DecodedScrubSession.reverseAudioSeconds - audioPreroll
                session.withActiveSegment { seg in
                    seg.audioFloor = seg.audioFloor.map { max($0, floor) } ?? floor
                }
            }
        }

        guard session.activeSegment != nil else { return .frame(nil) }

        session.withActiveSegment { $0.isCommitClean = false }
        let shortSlices = reversePreroll || (reportsProgress && moving)
        let deadline = ContinuousClock.now + .milliseconds(shortSlices ? 12 : 40)
        let packetLimit = reversePreroll ? 24 : 96
        var videoPacketsRead = 0
        // A seek decoded its anchor before the loop; report it before reading on.
        var decodedInThisCall = needsSeek
        while true {
            try Task.checkCancellation()
            if let active = session.activeSegment, active.isSparse {
                if let frame = session.sparsePicture(target, in: active) {
                    return .frame(makeVideoFrame(frame))
                }
            } else if let active = session.activeSegment {
                if let frame = session.settledPicture(target, in: active) {
                    session.withActiveSegment { $0.isCommitClean = true }
                    return .frame(makeVideoFrame(frame))
                }
                if active.atEnd {
                    session.withActiveSegment { $0.isCommitClean = true }
                    return .frame(active.frames.last.map(makeVideoFrame))
                }
            }
            if reportsProgress, decodedInThisCall,
                let progress = session.progressPicture(toward: target, requiringEnhancement: decodesEL)
            {
                return .needsMore(makeVideoFrame(progress))
            }
            guard videoPacketsRead < packetLimit, ContinuousClock.now < deadline else {
                session.withActiveSegment { $0.isCommitClean = true }
                let progress = reportsProgress ? session.progressPicture(toward: target, requiringEnhancement: decodesEL) : nil
                return .needsMore(progress.map(makeVideoFrame))
            }

            // Slow decodes take small batches so pointer changes pre-empt them and progress
            // pictures arrive between batches even when held still; fast decodes keep full batches.
            let adaptiveBatch = session.decodeCostMilliseconds.map { cost -> Int in
                let budget = shortSlices && session.benefitsFromShortSlices ? 10.0 : 20.0
                return max(1, min(24, Int(budget / max(cost, 0.001))))
            } ?? 4
            let videoBatchLimit = min(
                reversePreroll ? min(8, adaptiveBatch) : (reportsProgress ? adaptiveBatch : 24),
                packetLimit - videoPacketsRead
            )
            let audioFloor = session.retainsAudioForCommit
                ? (session.activeSegment?.audioFloor ?? (target - audioPreroll))
                : .nan
            // Cancellation during a read can lose a partial batch; only a completely consumed
            // batch can be handed to the release task.
            session.withActiveSegment { $0.isCommitClean = false }
            let batchStarted = ContinuousClock.now
            let (packets, reachedEOF) = try await demuxScrubPacketBatch(
                maxCount: reportsProgress ? min(96, max(32, videoBatchLimit * 4)) : 96,
                maxVideoPackets: videoBatchLimit, session: session, audioEndFloor: audioFloor
            )
            let batchVideoPackets = packets.lazy.filter(\.isVideo).count
            videoPacketsRead += batchVideoPackets
            if session.activeSegment?.isSparse == true {
                // Decode order reaches the target's picture after pictures it needs: drop the rest
                // and unreferenced pictures shown before it.
                let tolerance = Self.seekTimestampTolerance
                var video = packets.filter(\.isVideo)
                let coverIndex = video.firstIndex {
                    let duration = $0.durationSeconds > 0 ? $0.durationSeconds : session.frameDuration
                    return $0.presentationTime <= target + tolerance && target < $0.presentationTime + duration - tolerance
                }
                let cover = coverIndex.map { video[$0].presentationTime }
                if let coverIndex { video.removeSubrange((coverIndex + 1)...) }
                let (kept, _) = await session.decoder.droppingUnreferenced(
                    video, before: target - 2 * session.frameDuration
                )
                await decodeScrubPacketBatch(packets.filter { !$0.isVideo } + kept, session: session)
                session.noteDecodeDuration(
                    ContinuousClock.now - batchStarted, videoPackets: max(1, batchVideoPackets)
                )
                if let cover {
                    session.withActiveSegment { $0.isStopped = true }
                    func covering() -> FFmpegVideoFrame? {
                        session.activeSegment?.frames.first { abs($0.presentationTime - cover) <= tolerance }
                    }
                    if covering() == nil {
                        // A frame-threaded decoder can hold the last pictures until more input
                        // arrives; nothing more comes for a stopped segment, so drain. The next
                        // request seeks, which flushes the decoder.
                        await session.decoder.flushMediaDecoder()
                        while let frame = await session.decoder.drainVideoFrame() {
                            try Task.checkCancellation()
                            session.cache(frame)
                        }
                    }
                    if let frame = covering() {
                        return .frame(makeVideoFrame(frame))
                    }
                    // The demuxer is past dropped pictures: the next request seeks again.
                    guard reportsProgress else { return .needsMore(nil) }
                    return .needsMore(session.progressPicture(toward: target, requiringEnhancement: decodesEL)
                        .map(makeVideoFrame))
                }
                decodedInThisCall = !kept.isEmpty
            } else if !packets.isEmpty {
                await decodeScrubPacketBatch(packets, session: session)
                session.noteDecodeDuration(
                    ContinuousClock.now - batchStarted, videoPackets: max(1, batchVideoPackets)
                )
                decodedInThisCall = true
                if !reachedEOF { session.withActiveSegment { $0.isCommitClean = true } }
            }
            if reachedEOF {
                await session.decoder.flushMediaDecoder()
                while let frame = await session.decoder.drainVideoFrame() {
                    try Task.checkCancellation()
                    session.cache(frame)
                }
                await session.decoder.flushCodecBuffers()
                session.withActiveSegment {
                    $0.atEnd = true
                    $0.isCommitClean = true
                }
                // With no later picture, the last one covers the target.
                let lastCovered = session.activeSegment.flatMap { active in
                    Self.pictureShowing(target, in: active.frames) ?? active.frames.last
                }
                return .frame(lastCovered.map(makeVideoFrame))
            }
        }
    }

    /// Reuse the preview lookup, including sparse duration checks, without adopting decoder state.
    func releasePreview(_ session: DecodedScrubSession, at target: Double, displayedPTS: Double?) -> VideoFrame? {
        guard let frame = session.cachedFrame(at: target), frame.presentationTime != displayedPTS else { return nil }
        return makeVideoFrame(frame)
    }

    /// Commits a decoded scrub session without re-seeking or re-decoding the video GOP. Nil when
    /// a full seek is required (incomplete audio preroll or embedded subtitles); a muted scrub
    /// worker only takes over with decoded successors to present.
    func commitScrubSession(
        _ session: DecodedScrubSession, at target: Double, videoOnly: Bool = false
    ) async throws -> VideoFrame? {
        try Task.checkCancellation()
        guard let activeIdx = session.activeSegmentIndex,
            session.segments.indices.contains(activeIdx)
        else { return nil }
        let active = session.segments[activeIdx]
        guard active.isCommitClean, !active.isSparse else { return nil }
        // Resuming a muted worker needs decoded runway beyond this picture.
        if videoOnly, active.atEnd { return nil }

        // Embedded subtitles use a 30s preroll on commit; fall back to full seek when active.
        guard videoOnly || withLock({ subtitleDecoders.isEmpty }) else { return nil }

        let covering: FFmpegVideoFrame?
        if let shown = session.settledPicture(target, in: active) {
            covering = shown
        } else if active.atEnd, let last = active.frames.last, target >= last.presentationTime - Self.seekTimestampTolerance {
            covering = last
        } else {
            covering = nil
        }
        guard let frame = covering,
            let frameIndex = active.frames.firstIndex(where: { $0 === frame })
        else { return nil }

        let followingFrames = active.frames[(frameIndex + 1)...]
        if videoOnly, followingFrames.isEmpty { return nil }
        let audioFloor: Double
        if frame.presentationTime.isFinite, frame.presentationTime >= target, frame.presentationTime - target < 0.5 {
            audioFloor = frame.presentationTime
        } else {
            audioFloor = target
        }

        let needsContainerAudio = !videoOnly && !usesExternalAudio && videoInfo.audioCodecName != nil
        let audioPreroll = needsContainerAudio ? await demuxerActor.audioSeekPreroll() : 0
        if needsContainerAudio {
            guard session.retainsAudioForCommit,
                let capturedFloor = active.audioFloor,
                capturedFloor <= audioFloor - audioPreroll + 0.001
            else { return nil }
        }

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

        // Flush only the audio decoder; the video decoder and demuxer stay positioned after `active.frames.last`.
        if !videoOnly { await decoderActor?.flushCodecBuffers() }
        try Task.checkCancellation()

        let retainedAudio = needsContainerAudio
            ? active.audioPackets.filter { shouldRetainAudio($0, target: audioFloor, audioPreroll: audioPreroll) }
            : []
        let result = makeVideoFrame(frame)
        performUnderLock {
            pendingSeekPackets = retainedAudio
            pendingSeekVideoFrames = followingFrames.map(makeVideoFrame)
            pendingSeekPacketIndex = 0
            seekPresentationFloor = frame.presentationTime
            seekAudioFloor = audioFloor
        }

        if !videoOnly && usesExternalAudio {
            try await seekExternalAudio(to: audioFloor)
        }
        return result
    }

    private func shouldRetainAudio(
        _ packet: FFmpegDemuxerPacket, target: Double, audioPreroll: Double
    ) -> Bool {
        guard packet.presentationTime.isFinite else { return true }
        return packet.presentationTime + max(0, packet.durationSeconds) >= target - audioPreroll
    }

    func decodeScrubPacketBatch(
        _ packets: [FFmpegDemuxerPacket], session: DecodedScrubSession
    ) async {
        var videoBatch: [FFmpegDemuxerPacket] = []
        videoBatch.reserveCapacity(packets.count)

        func flushVideoBatch() async {
            guard !videoBatch.isEmpty else { return }
            if videoBatch.contains(where: \.isKeyframe),
                let activeIdx = session.activeSegmentIndex,
                session.segments.indices.contains(activeIdx)
            {
                session.segments[activeIdx].nextKeyframeQueried = false
                session.segments[activeIdx].nextKeyframePTS = nil
            }
            for frame in await session.decoder.decodeVideoPackets(videoBatch) ?? [] {
                session.cache(frame)
            }
            videoBatch.removeAll(keepingCapacity: true)
        }

        for packet in packets {
            if packet.isVideo {
                videoBatch.append(packet)
            } else if packet.isAudio {
                if session.retainsAudioForCommit,
                    let activeIdx = session.activeSegmentIndex,
                    session.segments.indices.contains(activeIdx)
                {
                    session.segments[activeIdx].audioPackets.append(packet)
                }
            } else if packet.isSubtitle {
                if session.prerollPackets.remove(SubtitlePacketKey(packet)) == nil {
                    await decodeScrubSubtitle(packet, session: session)
                }
            }
        }
        await flushVideoBatch()
    }

    func demuxScrubPacketBatch(
        maxCount: Int,
        maxVideoPackets: Int? = nil,
        session: DecodedScrubSession,
        audioEndFloor: Double = .nan
    ) async throws -> (packets: [FFmpegDemuxerPacket], reachedEOF: Bool) {
        try await demuxerActor.demuxPacketBatch(
            maxCount: maxCount,
            maxVideoPackets: maxVideoPackets,
            videoOnly: !session.readsSubtitles && !session.retainsAudioForCommit,
            skipAudio: !session.retainsAudioForCommit,
            audioEndFloor: audioEndFloor
        )
    }

    private func primeScrubSubtitles(
        at target: Double, session: DecodedScrubSession
    ) async {
        // Look behind the video anchor for cues already in progress; keep this pass short so a
        // new pointer position can take over promptly.
        session.prerollPackets.removeAll()
        demuxerActor.setSeekTimeout(0.02)
        let packets = await demuxerActor.subtitlePreroll(at: target, lookback: 4)
        let deadline = ContinuousClock.now + .milliseconds(8)
        for packet in packets.suffix(64) {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            if session.prerollPackets.insert(SubtitlePacketKey(packet)).inserted {
                session.withActiveSegment { $0.prerollSubtitlePackets.append(packet) }
                await decodeScrubSubtitle(packet, session: session)
            }
        }
    }

    func decodeScrubSubtitle(_ packet: FFmpegDemuxerPacket, session: DecodedScrubSession) async {
        for case .subtitle(let frame) in await decodePacket(packet) {
            session.subtitleFrames.append(frame)
        }
    }
}

