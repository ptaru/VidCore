import CoreVideo
import Foundation
import IOSurface
import os

final class DolbyVisionReconstructionStatistics: Sendable {
    private struct Counts: Sendable {
        var felCount = 0
        var reconstructed = 0
        var failures = 0
        var obsoleteWaiters = 0
        var metrics = DolbyVisionReconstructionMetrics()
    }

    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    func populate(_ result: inout VideoRendererStatistics) {
        let snapshot = counts.withLock { $0 }
        result.felCount = snapshot.felCount
        result.reconstructedFrames = snapshot.reconstructed
        result.reconstructionFailures = snapshot.failures
        result.obsoleteReconstructionRequests = snapshot.obsoleteWaiters
        result.reconstructionMetrics = snapshot.metrics
    }

    func recordReconstruction(succeeded: Bool, fel: Bool) {
        counts.withLock {
            if succeeded && fel { $0.felCount += 1 }
            if succeeded { $0.reconstructed += 1 }
            else { $0.failures += 1 }
        }
    }

    func recordObsoleteWaiter() {
        counts.withLock { $0.obsoleteWaiters += 1 }
    }

    #if DEBUG
    func recordQueue(pending: Int, bytes: Int, submissions: Int) {
        counts.withLock {
            $0.metrics.pending = pending
            $0.metrics.peakPending = max($0.metrics.peakPending, pending)
            $0.metrics.peakSubmissions = max($0.metrics.peakSubmissions, submissions)
            $0.metrics.pendingBytes = bytes
            $0.metrics.peakTrackedBytes = max($0.metrics.peakTrackedBytes, bytes + $0.metrics.retainedBytes)
        }
    }

    func recordLatency(_ time: Duration) {
        let parts = time.components
        let milliseconds = Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
        counts.withLock {
            $0.metrics.totalLatencyMilliseconds += milliseconds
            $0.metrics.peakLatencyMilliseconds = max($0.metrics.peakLatencyMilliseconds, milliseconds)
        }
    }

    func recordGPUTime(_ seconds: Double) {
        guard seconds > 0 else { return }
        counts.withLock { $0.metrics.gpuMilliseconds += seconds * 1_000 }
    }

    func recordCheckout(reused: Bool) {
        counts.withLock {
            if reused { $0.metrics.poolReuses += 1 }
            else { $0.metrics.poolNewSurfaces += 1 }
        }
    }

    func retainOutput(_ buffer: CVPixelBuffer) -> Retention {
        let bytes = Self.bytes(in: buffer)
        counts.withLock {
            $0.metrics.retainedFrames += 1
            $0.metrics.retainedBytes += bytes
            $0.metrics.peakRetainedFrames = max($0.metrics.peakRetainedFrames, $0.metrics.retainedFrames)
            $0.metrics.peakTrackedBytes = max($0.metrics.peakTrackedBytes, $0.metrics.pendingBytes + $0.metrics.retainedBytes)
        }
        return Retention(statistics: self, bytes: bytes)
    }

    static func bytes(in buffer: CVPixelBuffer) -> Int {
        if let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() {
            return IOSurfaceGetAllocSize(surface)
        }
        return CVPixelBufferGetDataSize(buffer)
    }

    final class Retention: Sendable {
        private let statistics: DolbyVisionReconstructionStatistics
        private let bytes: Int

        init(statistics: DolbyVisionReconstructionStatistics, bytes: Int) {
            self.statistics = statistics
            self.bytes = bytes
        }

        deinit {
            statistics.counts.withLock {
                $0.metrics.retainedFrames -= 1
                $0.metrics.retainedBytes -= bytes
            }
        }
    }
    #endif
}

/// Debug-build measurements of surfaces referenced by pending work and reconstructed values; byte
/// estimates can double-count shared surfaces and omit buffers owned only by the system renderer.
public struct DolbyVisionReconstructionMetrics: Sendable {
    public internal(set) var pending = 0
    public internal(set) var peakPending = 0
    public internal(set) var pendingBytes = 0
    public internal(set) var peakSubmissions = 0
    public internal(set) var retainedFrames = 0
    public internal(set) var peakRetainedFrames = 0
    public internal(set) var retainedBytes = 0
    public internal(set) var peakTrackedBytes = 0
    public internal(set) var poolNewSurfaces = 0
    public internal(set) var poolReuses = 0
    public internal(set) var totalLatencyMilliseconds = 0.0
    public internal(set) var peakLatencyMilliseconds = 0.0
    public internal(set) var gpuMilliseconds = 0.0
}
