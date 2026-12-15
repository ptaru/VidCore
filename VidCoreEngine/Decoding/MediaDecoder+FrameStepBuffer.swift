import Foundation

extension MediaDecoder {
    /// Owns a scrub session for reverse playback and frame steps, one decode at a time.
    /// While the earlier GOP decodes in the background, callers show pictures from a runway copy.
    actor FrameStepBuffer {
        struct Batch: Sendable {
            // The newest picture is last, so the player can release each picture as it presents it.
            var frames: [VideoFrame] = []
            var subtitles: [SubtitleFrame] = []
        }

        nonisolated let decoder: MediaDecoder
        nonisolated let videoDecoder: DecoderActor
        private let session: DecodedScrubSession
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var prefetch: Task<Void, Never>?
        private var prefetchIsCancellable = false

        init?(decoder: MediaDecoder) {
            guard let session = decoder.makeScrubSession(
                maxCachedBytes: DecodedScrubSession.backwardMaxCachedBytes
            ) else { return nil }
            self.decoder = decoder
            self.session = session
            videoDecoder = session.decoder
        }

        private func acquire() async {
            guard busy else {
                busy = true
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        private func release() {
            if waiters.isEmpty {
                busy = false
            } else {
                waiters.removeFirst().resume()
            }
        }

        /// Runs a decode with the session to itself. A failure leaves the demuxer mid-segment.
        private func exclusive<T>(_ body: () async throws -> T) async throws -> T {
            await acquire()
            defer { release() }
            do {
                return try await body()
            } catch {
                session.invalidate()
                throw error
            }
        }

        /// Up to 32 pictures before `sourceTime`, oldest first, decoding the GOP before it on a miss.
        func fill(before sourceTime: Double, lowerBound: Double) async throws -> Batch {
            try await exclusive {
                guard sourceTime > lowerBound, let first = try await decoder.scrubFrameStep(
                    .backward, from: sourceTime, session: session
                ), first.sourcePresentationTime >= lowerBound else { return Batch() }
                // Stop at a cache miss. The next fill can seek while this batch plays.
                let runway = session.backwardRunway(
                    from: first.sourcePresentationTime, maxFrames: 32, includingSuccessor: false
                ).filter { $0.presentationTime >= lowerBound }
                let frames = runway.isEmpty ? [first] : runway.map(decoder.makeVideoFrame)
                return Batch(frames: frames, subtitles: session.takeSubtitleFrames())
            }
        }

        /// The picture one step from `sourceTime`, or nil at the start or end of the stream.
        func step(
            _ direction: FrameStepDirection, from sourceTime: Double
        ) async throws -> (frame: VideoFrame?, subtitles: [SubtitleFrame]) {
            try await exclusive {
                let frame = try await decoder.scrubFrameStep(direction, from: sourceTime, session: session)
                return (frame, session.takeSubtitleFrames())
            }
        }

        /// Pictures decoded ahead of a held forward step before it starts reading further.
        static let forwardReadahead = 24

        /// Cached pictures from `sourceTime` in `direction`, oldest first, for held steps.
        /// Near their end it starts decoding further: earlier GOP backward, later pictures forward.
        func runway(
            _ direction: FrameStepDirection, near sourceTime: Double
        ) -> (frames: [FFmpegVideoFrame], prefetching: Bool) {
            let lead = DecodedScrubSession.backwardPrefetchLead
            switch direction {
            case .backward:
                // The copy keeps the whole GOP alive even when the decode evicts it from the session.
                let runway = session.backwardRunway(
                    from: sourceTime, maxFrames: DecodedScrubSession.maxCachedFrames, includingSuccessor: false,
                    byteLimit: nil
                )
                if prefetch != nil { return (runway, true) }
                guard !busy, let start = session.earlierGOPStart(near: sourceTime) else { return (runway, false) }
                startPrefetch(cancellable: false) { decoder, session in
                    _ = try await decoder.scrubFrameStep(.backward, from: start, session: session)
                }
                return (runway, true)
            case .forward:
                let (runway, atEnd) = session.forwardRunway(from: sourceTime)
                if prefetch != nil { return (runway, true) }
                guard !busy, !atEnd, runway.count <= lead else { return (runway, false) }
                let from = runway.last?.presentationTime ?? sourceTime
                startPrefetch(cancellable: true) { decoder, session in
                    var time = from
                    for _ in 0..<Self.forwardReadahead {
                        guard let next = try await decoder.scrubFrameStep(.forward, from: time, session: session)
                        else { break }
                        time = next.sourcePresentationTime
                    }
                }
                return (runway, true)
            }
        }

        private func startPrefetch(
            cancellable: Bool, _ body: @escaping (MediaDecoder, DecodedScrubSession) async throws -> Void
        ) {
            prefetchIsCancellable = cancellable
            prefetch = Task {
                _ = try? await exclusive { try await body(decoder, session) }
                prefetch = nil
            }
        }

        /// Waits for a background decode so another owner can take the demuxer; abandons
        /// readahead but keeps the earlier GOP for the steps that usually follow.
        func finishPrefetch(cancelling: Bool) async {
            if cancelling || prefetchIsCancellable { prefetch?.cancel() }
            await prefetch?.value
        }
    }
}
