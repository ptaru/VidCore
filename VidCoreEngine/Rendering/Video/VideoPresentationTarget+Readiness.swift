import AVFoundation

extension VideoPresentationTarget {
    /// Suspends until `renderer` wants more media data or `timeout` passes, so a full renderer
    /// costs one wakeup per readiness change rather than polling. Main actor only; readiness,
    /// timeout and cancellation race through `NativeReadinessWait`, which resumes once.
    func waitForRenderer(
        _ renderer: AVSampleBufferVideoRenderer, watchesReadiness: Bool, timeout: Double
    ) async {
        if watchesReadiness { readinessRequestToken += 1 }
        let token = readinessRequestToken
        let wait = NativeReadinessWait()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                wait.continuation = continuation
                if watchesReadiness {
                    if Task.isCancelled || readinessRequestToken != token {
                        wait.finish()
                        return
                    }
                    renderer.requestMediaDataWhenReady(on: .main) {
                        MainActor.assumeIsolated { wait.finish() }
                    }
                }
                wait.timeout = Task { @MainActor in
                    // Cancelled once readiness, or cancellation, has already resumed.
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    wait.finish()
                }
            }
        } onCancel: {
            Task { @MainActor in wait.finish() }
        }
        wait.timeout?.cancel()
        if watchesReadiness, readinessRequestToken == token {
            renderer.stopRequestingMediaData()
        }
    }
}

/// One wait for system renderer readiness. Main actor only; `finish` resumes the
/// continuation once, whichever of readiness, timeout or cancellation comes first.
@MainActor
private final class NativeReadinessWait {
    var continuation: CheckedContinuation<Void, Never>?
    var timeout: Task<Void, Never>?

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}
