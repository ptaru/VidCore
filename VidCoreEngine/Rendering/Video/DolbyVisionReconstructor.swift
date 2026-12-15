import CoreVideo
import Foundation
@preconcurrency import Metal
import os

/// A presentation queue generation may become obsolete while its GPU work is waiting.
final class VideoPictureRequest: Sendable {
    private enum State: Sendable {
        case active((@Sendable () -> Void)?)
        case cancelled
    }

    private let state = OSAllocatedUnfairLock(initialState: State.active(nil))

    var isCancelled: Bool {
        state.withLock {
            if case .cancelled = $0 { return true }
            return false
        }
    }

    func observeCancellation(using reconstructor: DolbyVisionReconstructor) {
        state.withLock {
            guard case .active(nil) = $0 else { return }
            $0 = .active { [weak reconstructor] in
                Task { await reconstructor?.discardObsoleteWaiters() }
            }
        }
    }

    func cancel() {
        let notify = state.withLock { state -> (@Sendable () -> Void)? in
            guard case .active(let notify) = state else { return nil }
            state = .cancelled
            return notify
        }
        notify?()
    }
}

/// Shared by copies of a decoded frame. A completed result does not reference this
/// storage, which is released with the last owner of the decoded frame.
final class DolbyVisionReconstruction: Sendable {
    typealias Work = Task<VideoFrame?, Never>

    private enum State: Sendable {
        case idle
        case pending(Work, [VideoPictureRequest]?)
        case finished(VideoFrame?)
    }

    private let state = OSAllocatedUnfairLock(initialState: State.idle)

    var failed: Bool {
        state.withLock {
            if case .finished(nil) = $0 { return true }
            return false
        }
    }

    var picture: VideoFrame? {
        state.withLock {
            if case .finished(let picture) = $0 { return picture }
            return nil
        }
    }

    @discardableResult
    func start(
        _ frame: VideoFrame, using reconstructor: DolbyVisionReconstructor,
        request: VideoPictureRequest? = nil
    ) -> Work? {
        request?.observeCancellation(using: reconstructor)
        return state.withLock { state in
            guard request?.isCancelled != true else { return nil }
            switch state {
            case .idle:
                let work = Task.detached(priority: .userInitiated) { [weak self] in
                    await reconstructor.reconstruct(frame, ifNeededBy: self)
                }
                state = .pending(work, request.map { [$0] })
                return work
            case .pending(let work, var requests):
                if let request {
                    requests?.removeAll { $0.isCancelled }
                    if requests?.contains(where: { $0 === request }) == false {
                        requests?.append(request)
                    }
                } else {
                    // A screenshot needs the picture independently of either queue.
                    requests = nil
                }
                state = .pending(work, requests)
                return work
            case .finished:
                return nil
            }
        }
    }

    /// Called only before encoding starts. Retires the shared task under the join lock
    /// so a new consumer can retry.
    fileprivate func shouldReconstruct() -> Bool {
        state.withLock { state in
            if case .pending(_, let requests) = state, requests?.allSatisfy(\.isCancelled) == true {
                state = .idle
                return false
            }
            return true
        }
    }

    fileprivate func finish(_ picture: VideoFrame?) {
        state.withLock { $0 = .finished(picture) }
    }
}

/// Resolves the decoded signal before display-specific processing; asynchronous command
/// buffers let decoding and later GPU submissions overlap.
actor DolbyVisionReconstructor {
    private let offline: Bool
    private lazy var engine: RenderingEngine? = {
        let engine = RenderingEngine(reconstructionStatistics: statistics)
        engine?.processor.offline = offline
        return engine
    }()
    private var availableSubmissions = 3

    init(offline: Bool = false) {
        self.offline = offline
    }

    func takeOfflineFailure() -> String? {
        engine?.processor.takeOfflineFailure()
    }
    private struct SubmissionWaiter {
        let isNeeded: @Sendable () -> Bool
        let continuation: CheckedContinuation<Bool, Never>
        #if DEBUG
        let bytes: Int
        #endif
    }

    private var submissionWaiters: [SubmissionWaiter] = []
    nonisolated let statistics = DolbyVisionReconstructionStatistics()

    #if DEBUG
    private var forceFailure = false

    func forceReconstructionFailureForTesting() {
        forceFailure = true
    }

    func occupySubmissionSlotsForTesting() {
        precondition(availableSubmissions == 3 && submissionWaiters.isEmpty)
        availableSubmissions = 0
        recordQueue()
    }

    func freeSubmissionSlotsForTesting() {
        for _ in 0..<3 { releaseSubmission() }
    }
    #endif

    func picture(
        for frame: VideoFrame, usesBaseLayer: Bool = false, request: VideoPictureRequest? = nil
    ) async -> VideoFrame {
        guard let reconstruction = frame.reconstruction,
              request?.isCancelled != true,
              !Task.isCancelled, !usesBaseLayer || frame.doviProfile == 5 else { return frame }
        return await reconstruction.start(frame, using: self, request: request)?.value
            ?? reconstruction.picture ?? frame
    }

    fileprivate func reconstruct(
        _ frame: VideoFrame, ifNeededBy reconstruction: DolbyVisionReconstruction?
    ) async -> VideoFrame? {
        guard let reconstruction else { return nil }
        #if DEBUG
        let start = ContinuousClock.now
        #endif
        guard await acquireSubmission(for: frame, isNeeded: { reconstruction.shouldReconstruct() }) else {
            return nil
        }
        defer { releaseSubmission() }
        guard reconstruction.shouldReconstruct() else { return nil }
        let picture = await encodeReconstruction(frame)
        reconstruction.finish(picture)
        statistics.recordReconstruction(succeeded: picture != nil, fel: frame.doviProfile == 7 && frame.enhancement != nil)
        #if DEBUG
        statistics.recordLatency(start.duration(to: .now))
        #endif
        return picture
    }

    private func encodeReconstruction(_ frame: VideoFrame) async -> VideoFrame? {
        #if DEBUG
        if forceFailure { return nil }
        #endif
        guard let engine else { return nil }
        let picture: EncodedPicture?
        if frame.doviProfile == 5 {
            picture = engine.reconstructProfile5(frame)
        } else if let enhancement = frame.enhancement {
            picture = engine.reconstructFEL(frame, enhancement: enhancement)
        } else {
            return nil
        }
        guard let picture, await complete(picture.commandBuffer) else { return nil }
        var reconstructed = frame.withReconstructedPixels(picture.pixelBuffer)
        #if DEBUG
        reconstructed.reconstructionRetention = statistics.retainOutput(picture.pixelBuffer)
        #endif
        return reconstructed
    }

    // Shares the GPU submission budget with signal reconstruction; native sample and RPU
    // preparation belong to DolbyVisionSample.
    func prepareNativePixels(
        _ frame: VideoFrame, orientation: VideoPixelOrientation, pictureValues: SIMD4<Float>,
        processing: VideoProcessingSettings = VideoProcessingSettings(),
        request: VideoPictureRequest
    ) async -> sending CVPixelBuffer? {
        request.observeCancellation(using: self)
        guard !Task.isCancelled,
              await acquireSubmission(for: frame, isNeeded: { !request.isCancelled }) else { return nil }
        defer { releaseSubmission() }
        guard !request.isCancelled, !Task.isCancelled else { return nil }
        let picture: EncodedPicture?
        if processing.hasNativeCompatibleProcessing {
            picture = engine?.processNativePicture(
                frame, orientation: orientation, pictureValues: pictureValues, processing: processing
            )
            if offline, picture == nil {
                engine?.processor.failOffline("Native Dolby Vision picture processing failed.")
                return nil
            }
            if offline, engine?.processor.offlineFailure != nil {
                return nil
            }
        } else if !orientation.isIdentity || pictureValues != VideoPictureAdjustments.neutralShaderValues {
            picture = engine?.orientPicture(frame, orientation: orientation, pictureValues: pictureValues)
        } else {
            picture = engine?.maskActiveArea(frame)
        }
        guard let picture, await complete(picture.commandBuffer) else {
            if offline, processing.hasNativeCompatibleProcessing {
                engine?.processor.failOffline("Native Dolby Vision picture processing failed on the GPU.")
            }
            return nil
        }
        return picture.pixelBuffer
    }

    /// A cancelled consumer signals this actor immediately; a waiter can leave without
    /// taking a slot, while a committed command keeps its slot until completion.
    fileprivate func discardObsoleteWaiters() {
        submissionWaiters.removeAll { waiter in
            guard !waiter.isNeeded() else { return false }
            statistics.recordObsoleteWaiter()
            waiter.continuation.resume(returning: false)
            return true
        }
        recordQueue()
    }

    private func acquireSubmission(
        for frame: VideoFrame, isNeeded: @escaping @Sendable () -> Bool
    ) async -> Bool {
        guard isNeeded() else { return false }
        if availableSubmissions > 0 {
            availableSubmissions -= 1
            recordQueue()
            return true
        }

        discardObsoleteWaiters()
        return await withCheckedContinuation { continuation in
            #if DEBUG
            let bytes = DolbyVisionReconstructionStatistics.bytes(in: frame.pixelBuffer)
                + (frame.enhancement.map { DolbyVisionReconstructionStatistics.bytes(in: $0.pixels) } ?? 0)
            submissionWaiters.append(SubmissionWaiter(isNeeded: isNeeded, continuation: continuation, bytes: bytes))
            #else
            submissionWaiters.append(SubmissionWaiter(isNeeded: isNeeded, continuation: continuation))
            #endif
            recordQueue()
        }
    }

    private func releaseSubmission() {
        discardObsoleteWaiters()
        if submissionWaiters.isEmpty {
            availableSubmissions += 1
        } else {
            submissionWaiters.removeFirst().continuation.resume(returning: true)
        }
        recordQueue()
    }

    private func recordQueue() {
        #if DEBUG
        statistics.recordQueue(
            pending: submissionWaiters.count, bytes: submissionWaiters.reduce(0) { $0 + $1.bytes },
            submissions: 3 - availableSubmissions
        )
        #endif
    }

    private func complete(_ commandBuffer: MTLCommandBuffer) async -> Bool {
        await withCheckedContinuation { continuation in
            commandBuffer.addCompletedHandler { [statistics] command in
                #if DEBUG
                statistics.recordGPUTime(command.gpuEndTime - command.gpuStartTime)
                #endif
                continuation.resume(returning: command.status == .completed)
            }
            commandBuffer.commit()
        }
    }
}
