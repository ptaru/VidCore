import Foundation

extension MediaDecoder {
    func scrubFrameStep(
        _ direction: FrameStepDirection, from sourceTime: Double, session: DecodedScrubSession
    ) async throws -> VideoFrame? {
        try Task.checkCancellation()
        switch direction {
        case .forward:
            return try await scrubFrameStepForward(from: sourceTime, session: session)
        case .backward:
            return try await scrubFrameStepBackward(from: sourceTime, session: session)
        }
    }

    private func scrubFrameStepForward(
        from sourceTime: Double, session: DecodedScrubSession
    ) async throws -> VideoFrame? {
        if let next = session.cachedFrameStep(.forward, from: sourceTime) {
            session.target = next.presentationTime
            return makeVideoFrame(next)
        }
        if let active = session.activeSegment, active.atEnd { return nil }

        demuxerActor.setSeekTimeout(4)
        defer { demuxerActor.setSeekTimeout(0) }

        if session.target == nil || session.activeSegment == nil {
            session.beginNewSegment()
            await session.decoder.flushCodecBuffers()
            guard let anchor = try await scrubAnchor(at: sourceTime, preview: false) else {
                return nil
            }
            session.target = sourceTime
            await decodeScrubPacketBatch([anchor], session: session)
        }

        guard session.activeSegment != nil else { return nil }

        var packetsRead = 0
        while packetsRead < 4_096 {
            try Task.checkCancellation()
            if let next = session.activeSegment?.frames.first(where: { $0.presentationTime > sourceTime }) {
                session.target = next.presentationTime
                return makeVideoFrame(next)
            }
            let (packets, reachedEOF) = try await demuxScrubPacketBatch(
                maxCount: min(8, 4_096 - packetsRead), session: session
            )
            packetsRead += packets.count
            if !packets.isEmpty {
                await decodeScrubPacketBatch(packets, session: session)
            }
            if reachedEOF {
                await session.decoder.flushMediaDecoder()
                while let frame = await session.decoder.drainVideoFrame() {
                    try Task.checkCancellation()
                    session.cache(frame)
                }
                await session.decoder.flushCodecBuffers()
                session.withActiveSegment { $0.atEnd = true }
                if let next = session.activeSegment?.frames.first(where: { $0.presentationTime > sourceTime }) {
                    session.target = next.presentationTime
                    return makeVideoFrame(next)
                }
                return nil
            }
        }
        return nil
    }

    private func scrubFrameStepBackward(
        from sourceTime: Double, session: DecodedScrubSession
    ) async throws -> VideoFrame? {
        if let prev = session.cachedFrameStep(.backward, from: sourceTime) {
            session.target = prev.presentationTime
            return makeVideoFrame(prev)
        }
        if let active = session.activeSegment, active.atStart,
            let first = active.frames.first, sourceTime <= first.presentationTime
        {
            return nil
        }

        demuxerActor.setSeekTimeout(4)
        defer { demuxerActor.setSeekTimeout(0) }

        session.target = nil
        session.beginNewSegment()
        await session.decoder.flushCodecBuffers()

        guard let anchor = try await scrubAnchor(
            at: sourceTime, precedingKeyframe: true, preview: false
        ) else {
            session.withActiveSegment { $0.atStart = true }
            return nil
        }
        session.target = sourceTime

        var bestBefore: FFmpegVideoFrame?
        var reachedSource = false

        func processPackets(_ packets: [FFmpegDemuxerPacket]) async {
            var videoBatch: [FFmpegDemuxerPacket] = []
            for packet in packets {
                if packet.isSubtitle {
                    await decodeScrubSubtitle(packet, session: session)
                } else if packet.isVideo {
                    videoBatch.append(packet)
                }
            }
            guard !videoBatch.isEmpty else { return }
            for frame in await session.decoder.decodeVideoPackets(videoBatch) ?? [] {
                session.cache(frame)
                if frame.presentationTime < sourceTime {
                    if bestBefore.map({ frame.presentationTime > $0.presentationTime }) ?? true {
                        bestBefore = frame
                    }
                } else {
                    reachedSource = true
                }
            }
        }

        await processPackets([anchor])

        var packetsRead = 0
        while !reachedSource && packetsRead < 4_096 {
            try Task.checkCancellation()
            let (packets, reachedEOF) = try await demuxScrubPacketBatch(
                maxCount: min(8, 4_096 - packetsRead), session: session
            )
            packetsRead += packets.count
            if !packets.isEmpty {
                await processPackets(packets)
            }
            if reachedEOF {
                await session.decoder.flushMediaDecoder()
                while let frame = await session.decoder.drainVideoFrame() {
                    try Task.checkCancellation()
                    session.cache(frame)
                    if frame.presentationTime < sourceTime {
                        bestBefore = frame
                    } else {
                        reachedSource = true
                    }
                }
                await session.decoder.flushCodecBuffers()
                session.withActiveSegment { $0.atEnd = true }
                break
            }
        }

        if let prev = bestBefore {
            session.target = prev.presentationTime
            return makeVideoFrame(prev)
        }
        session.withActiveSegment { $0.atStart = true }
        return nil
    }
}
