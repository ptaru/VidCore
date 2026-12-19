#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreVideo
import MediaCore
@preconcurrency import Metal
import OSLog
import QuartzCore
import os

/// Presents decoded frames into a `CAMetalLayer` in time with the playback clock. A bounded
/// presentation-time queue is driven by a `CAMetalDisplayLink` on `renderThread` (seek previews
/// bypass it); while covered, frames advance without drawing. Sendable: shared state is in
/// `state`; `displayLink`, `drawnQueueGeneration`, `displayLinkRangeSettled` are `renderThread`-only,
/// and `screen`, `headroomTimer`, `clockRateObserver` are main-actor-only.
final class MetalVideoPresenter: NSObject, VideoRendererTarget, CAMetalDisplayLinkDelegate,
    @unchecked Sendable
{
    /// The layer frames are rendered into. Hosted by ``MetalVideoView``.
    let layer = CAMetalLayer()

    let reconstructor = DolbyVisionReconstructor()
    let engine: RenderingEngine?
    /// Measures combing ahead of queueing, for automatic deinterlacing.
    let combDetector: CombDetector?
    /// VideoToolbox denoising, super resolution and interpolation ahead of the queue
    /// (`VideoEnhancer` where available).
    let enhancer: AnyObject? = {
        if #available(macOS 26.0, *) { return VideoEnhancer() }
        return nil
    }()
    let logger = Logger(subsystem: "uk.tarun.vidcore", category: "MetalVideoPresenter")
    let renderThread = PresentationThread()
    /// Accessed only on `renderThread`.
    var displayLink: CAMetalDisplayLink?
    /// The last playback queue drawn on `renderThread`.
    var drawnQueueGeneration: Int?
    /// Whether the link has called back since it last resumed or changed rate; `renderThread` only.
    var displayLinkRangeSettled = false
    /// Set on the main actor (`setClock`); removed in `deinit`.
    var clockRateObserver: NSObjectProtocol?
    let state = OSAllocatedUnfairLock(uncheckedState: State())

    @MainActor weak var screen: NSScreen?
    @MainActor var headroomTimer: Timer?

    override init() {
        engine = RenderingEngine()
        combDetector = engine.flatMap { CombDetector(device: $0.device) }
        super.init()
        layer.device = engine?.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = NSColor.black.cgColor
        engine?.setShaderCompilationHandler { [weak self] name in
            self?.shaderCompilationFinished(name)
        }
        engine?.setNeuralModelLoadHandler { [weak self] name in
            self?.neuralModelLoaded(name)
        }
        engine?.setLUTLoadHandler { [weak self] name in
            self?.lutLoaded(name)
        }
    }

    deinit {
        if let clockRateObserver {
            NotificationCenter.default.removeObserver(clockRateObserver)
        }
        let link = displayLink
        let thread = renderThread
        thread.perform { link?.invalidate() }
        thread.stop()
    }

    // MARK: - VideoRendererTarget

    @MainActor
    func configure(for videoInfo: VideoInfo?, frameQueueCapacity: Int) {
        configure(for: videoInfo, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: false)
    }

    @MainActor
    func configure(for videoInfo: VideoInfo?, frameQueueCapacity: Int, usesBaseLayer: Bool) {
        let isHDR = videoInfo.map { $0.isHDR || $0.isDolbyVision } ?? false
        let isHLG = videoInfo?.colorTransfer == 18 && videoInfo?.doviProfile != 5
        let colorSpace: CGColorSpace?
        let pixelFormat: MTLPixelFormat
        var initialMinNits: Float = 0
        var initialMaxNits: Float = 0
        var hdrOutput: HDROutput?
        if isHDR {
            if !isHLG {
                initialMinNits = max(videoInfo?.masteringDisplayMinLuminance ?? 0.0001, 0.0001)
                initialMaxNits = max(
                    videoInfo?.masteringDisplayMaxLuminance ?? videoInfo?.contentPeakNits ?? 1000.0,
                    100.0
                )
            }
            let output = HDROutput(isHLG: isHLG, minNits: initialMinNits, maxNits: initialMaxNits)
            hdrOutput = output
            let toneMapping = state.withLockUnchecked { $0.picture.processing.toneMapping }
            (pixelFormat, colorSpace) = applyHDROutput(output, toneMapping: toneMapping)
        } else {
            pixelFormat = (videoInfo?.bitsPerComponent ?? 8) > 8 ? .bgr10a2Unorm : .bgra8Unorm
            colorSpace = videoInfo.flatMap { Self.sdrColorSpace(for: $0) }
                ?? CGColorSpace(name: CGColorSpace.itur_709)
            layer.edrMetadata = nil
        }
        if layer.pixelFormat != pixelFormat { layer.pixelFormat = pixelFormat }
        if layer.wantsExtendedDynamicRangeContent != isHDR { layer.wantsExtendedDynamicRangeContent = isHDR }
        if layer.colorspace != colorSpace { layer.colorspace = colorSpace }

        let hints = videoInfo.map(VideoColorHints.init) ?? VideoColorHints()
        state.withLockUnchecked {
            $0.usesBaseLayer = usesBaseLayer
            $0.hints = hints
            $0.frameRate = videoInfo?.frameRate ?? 0
            $0.codecCanInterlace = videoInfo.map { CombDetector.measures(codec: $0.codecName) } ?? true
            $0.geometry = videoInfo?.displayGeometry ?? VideoDisplayGeometry()
            $0.capacity = max(1, frameQueueCapacity)
            $0.isHDR = isHDR
            $0.isDoViProfile5 = videoInfo?.doviProfile == 5
            $0.edrMinNits = initialMinNits
            $0.edrMaxNits = initialMaxNits
            $0.masteringMaxNits = initialMaxNits
            $0.hdrOutput = hdrOutput
            $0.interpolationRate = 0
            $0.colorSpace = colorSpace
            $0.needsRedraw = true
        }
        updateHeadroom()
        updateHeadroomMonitoring()
        scheduleDisplayLinkUpdate()
    }

    @MainActor
    func setViewFraming(_ framing: VideoViewFraming) {
        state.withLockUnchecked {
            guard $0.framing != framing else { return }
            $0.framing = framing
            $0.needsRedraw = true
        }
        scheduleDisplayLinkUpdate()
    }

    @MainActor
    func setGeometry(_ geometry: VideoDisplayGeometry) {
        state.withLockUnchecked {
            $0.geometry = geometry
            $0.needsRedraw = true
        }
        scheduleDisplayLinkUpdate()
    }

    @MainActor
    func setPictureAdjustments(_ picture: VideoPictureAdjustments) {
        let toneMappingChanged = state.withLockUnchecked {
            $0.picture.processing.toneMapping != picture.processing.toneMapping && $0.hdrOutput != nil
        }
        var stillEnhancement: (frame: VideoFrame, request: VideoEnhancementRequest, generation: Int, stillGeneration: Int)?
        let waiters = state.withLockUnchecked { state in
            let enhancementChanged = state.picture.processing.superResolution != picture.processing.superResolution
                || state.picture.processing.denoise != picture.processing.denoise
            state.picture = picture
            if state.deinterlacer.settings != picture.deinterlace {
                state.deinterlacer.settings = picture.deinterlace
                // Queued pictures keep their fields; the paused picture shows the change now.
                if let current = state.current {
                    state.current = state.deinterlacer.still(current)
                }
            }
            if enhancementChanged, let current = state.current {
                state.stillEnhancementGeneration += 1
                let base = current.unenhanced
                var request = state.enhancementRequest(for: base)
                request.interpolationRate = 0
                if request.isActive {
                    stillEnhancement = (base, request, state.queueGeneration, state.stillEnhancementGeneration)
                } else {
                    state.current = base
                    if state.interpolationRate == 0 { state.enhancementLabel = "" }
                }
            }
            state.needsRedraw = true
            return state.takeSpaceWaiters()
        }
        scheduleDisplayLinkUpdate()
        waiters.forEach { $0.resume() }
        if let still = stillEnhancement, #available(macOS 26.0, *), let enhancer = enhancer as? VideoEnhancer {
            Task { [weak self] in
                guard let result = await enhancer.enhanceStill(
                    still.frame, request: still.request, generation: still.generation
                ), let self else { return }
                let redraw = self.state.withLockUnchecked { state -> Bool in
                    guard state.queueGeneration == still.generation,
                          state.stillEnhancementGeneration == still.stillGeneration,
                          state.current?.presentationTime == still.frame.presentationTime
                    else { return false }
                    state.current = result.frame
                    state.enhancementLabel = result.label
                    state.needsRedraw = true
                    return true
                }
                if redraw { self.scheduleDisplayLinkUpdate() }
            }
        }
        if toneMappingChanged {
            let toneMapping = picture.processing.toneMapping
            Task { @MainActor in self.updateHDROutput(toneMapping: toneMapping) }
        }
    }

    @MainActor
    func setAudioDelay(_ delay: Double) {
        state.withLockUnchecked {
            $0.audioDelay = delay
            $0.needsRedraw = true
        }
        scheduleDisplayLinkUpdate()
    }

    func setCropAspectCallback(_ callback: (@MainActor @Sendable (Double) -> Void)?) {
        let onCropAspectChanged: (@Sendable (Double) -> Void)?
        let onBlackBarsUpdated: (@Sendable () -> Void)?
        if let callback {
            onCropAspectChanged = { aspect in
                Task { @MainActor in callback(aspect) }
            }
            onBlackBarsUpdated = { [weak self] in
                guard let self else { return }
                self.state.withLockUnchecked { $0.needsRedraw = true }
                self.scheduleDisplayLinkUpdate()
            }
        } else {
            onCropAspectChanged = nil
            onBlackBarsUpdated = nil
        }
        renderThread.perform { [weak self] in
            guard let engine = self?.engine else { return }
            engine.onCropAspectChanged = onCropAspectChanged
            engine.onBlackBarsUpdated = onBlackBarsUpdated
        }
    }

    func setFillsBounds(_ fill: Bool) {
        state.withLockUnchecked {
            guard $0.fillsBounds != fill else { return }
            $0.fillsBounds = fill
            $0.needsRedraw = true
        }
        scheduleDisplayLinkUpdate()
    }

    @MainActor
    func setClock(_ clock: (any VideoPresentationClock)?) {
        if let clockRateObserver {
            NotificationCenter.default.removeObserver(clockRateObserver)
        }
        state.withLockUnchecked { $0.clock = clock }
        (clock as? PlaybackClock)?.setStartAnchor { [weak self] in
            await self?.nextPresentationTime()
        }
        clockRateObserver = (clock as? PlaybackClock)?.observeRateChanges { [weak self] in
            self?.scheduleDisplayLinkUpdate()
        }
        scheduleDisplayLinkUpdate()
    }

    func enqueueWhenReady(_ frame: VideoFrame) async {
        let (generation, measures) = state.withLockUnchecked {
            ($0.queueGeneration, $0.measuresCombing)
        }
        var frame = frame
        if measures, let combDetector {
            frame.combing = await combDetector.measure(frame)
        }
        let request = state.withLockUnchecked { $0.enhancementRequest(for: frame) }
        var frames = [frame]
        if #available(macOS 26.0, *), let enhancer = enhancer as? VideoEnhancer {
            frames = await enhancer.process(frame, request: request, generation: generation)
            let label = await enhancer.label
            let rate = await enhancer.interpolationRate
            state.withLockUnchecked {
                guard $0.queueGeneration == generation else { return }
                $0.enhancementLabel = label
                $0.interpolationRate = rate
            }
        }
        for frame in frames {
            guard await enqueue(frame, generation: generation) else { return }
        }
    }

    /// Queues one picture once there is room. Returns `false` if the queue was flushed.
    func enqueue(_ frame: VideoFrame, generation: Int) async -> Bool {
        while !Task.isCancelled {
            var treatmentChange: (DeinterlaceTreatment, DeinterlaceTreatment)?
            let wasEmpty = state.withLockUnchecked { state -> Bool? in
                guard state.queueGeneration == generation else { return false }
                guard state.queue.count < state.queueLimit else { return nil }
                let wasEmpty = state.queue.isEmpty
                let before = state.deinterlacer.lastTreatment
                state.enqueue(frame)
                if state.deinterlacer.lastTreatment != before {
                    treatmentChange = (before, state.deinterlacer.lastTreatment)
                }
                if state.surfaceWindow != nil { state.scrubNeedsUpdate = true }
                if frame.reconstruction != nil || state.queue.count == 1 {
                    state.updatePictureRequests(using: reconstructor)
                }
                return wasEmpty || state.scrubNeedsUpdate
            }
            if let (before, after) = treatmentChange {
                let combing = frame.combing.map { String(describing: $0) } ?? "unmeasured"
                logger.debug("""
                    Deinterlacing \(String(describing: before), privacy: .public) → \(String(describing: after), privacy: .public) \
                    at \(frame.presentationTime, format: .fixed(precision: 3)) s, \
                    flagged \(String(describing: frame.fieldOrder), privacy: .public), \
                    repeats field \(frame.repeatsFirstField), \(combing, privacy: .public)
                    """)
            }
            if let wasEmpty {
                if wasEmpty { scheduleDisplayLinkUpdate() }
                return state.withLockUnchecked { $0.queueGeneration == generation }
            }
            await waitForSpace()
        }
        return false
    }

    func surfaceSeed() -> [VideoFrame] {
        state.withLockUnchecked { $0.recentFrames + Array($0.queue.prefix(8)) }
    }

    func publishSurface(_ window: SurfaceWindow) {
        state.withLockUnchecked {
            if let previous = $0.surfaceWindow, previous.hasMotion, previous.backwards != window.backwards {
                // A submitted drawable cannot be withdrawn. Start the new leg
                // at the visible picture while the pointer catches up to it.
                let visible = $0.systemScrubSink != nil ? $0.systemScrubShown : $0.drawn?.presentationTime
                if let time = visible, abs(time - window.target) < 0.2 {
                    $0.turnPicture = (time, .now + .milliseconds(40))
                } else {
                    $0.turnPicture = nil
                }
            } else if $0.surfaceWindow == nil {
                $0.turnPicture = nil
            }
            $0.surfaceWindow = window
            $0.scrubNeedsUpdate = true
        }
        scheduleDisplayLinkUpdate()
    }

    /// Hands each surface scrub picture the display link chooses to `sink` instead of
    /// drawing it, while another layer presents the scrub. `nil` stops the hand-off.
    @MainActor
    func setSystemScrubSink(_ sink: (@MainActor @Sendable (VideoFrame) -> Void)?) {
        state.withLockUnchecked {
            if let sink {
                $0.systemScrubSink = sink
                $0.systemScrubShown = $0.current?.presentationTime
            } else {
                $0.endSystemScrub()
            }
        }
    }

    /// An FEL picture may still be on the GPU when the gesture reverses, so anchor turns
    /// to the last sample accepted by the renderer.
    @MainActor
    func noteSystemScrubSubmission(_ pts: Double) {
        state.withLockUnchecked {
            if $0.systemScrubSink != nil { $0.systemScrubShown = pts }
        }
    }

    /// Runs on the main actor after the display link queued a picture. Delivers only the
    /// newest, so a busy main thread skips stale pictures instead of falling behind.
    @MainActor
    private func deliverSystemScrubPicture() {
        let delivery = state.withLockUnchecked { state -> (VideoFrame, @MainActor @Sendable (VideoFrame) -> Void)? in
            state.systemScrubDeliveryScheduled = false
            // A committed seek's `display` ends the window; a late pick must not replace its picture.
            guard state.surfaceWindow != nil, let frame = state.systemScrubPending,
                  let sink = state.systemScrubSink else { return nil }
            state.systemScrubPending = nil
            return (frame, sink)
        }
        if let (frame, sink) = delivery { sink(frame) }
    }

    func beginScrubPresentation(window: SurfaceWindow?) {
        state.withLockUnchecked { state in
            state.isScrubbing = true
            if let window {
                state.surfaceWindow = window
                state.turnPicture = nil
                if state.advanceScrub() {
                    state.updatePictureRequests(using: reconstructor)
                    state.needsRedraw = true
                }
            }
        }
        scheduleDisplayLinkUpdate()
    }

    func endScrubPresentation() {
        state.withLockUnchecked {
            $0.endSystemScrub()
            $0.isScrubbing = false
            $0.surfaceWindow = nil
            $0.scrubNeedsUpdate = false
            $0.trimRecentFrames()
        }
        scheduleDisplayLinkUpdate()
    }

    var presentedFrame: VideoFrame? {
        state.withLockUnchecked { $0.current }
    }

    @MainActor var thumbnailFrame: VideoFrame? {
        state.withLockUnchecked { $0.drawn ?? $0.current }
    }

    /// The frame on screen and the frames queued behind it, in presentation order.
    var pendingFrames: (current: VideoFrame?, queued: [VideoFrame]) {
        state.withLockUnchecked { ($0.current, $0.queue) }
    }

    /// Stops drawing while another layer shows the video. Frames keep advancing with
    /// the clock, so capture, seek previews and queue space stay current. A redraw
    /// while covered only clears, so a resized layer never stretches a stale picture.
    ///
    /// Uncovering draws the current frame on the next refresh. `onDrawn` runs on the
    /// main actor once that frame is on screen.
    @MainActor
    func setCovered(_ covered: Bool, onDrawn: (@MainActor @Sendable () -> Void)? = nil) {
        state.withLockUnchecked {
            $0.isCovered = covered
            $0.displayGeneration += 1
            $0.onDrawn = covered ? nil : onDrawn
            if covered {
                $0.resetPictureRequests()
            } else {
                $0.needsRedraw = true
                $0.updatePictureRequests(using: reconstructor)
            }
        }
        scheduleDisplayLinkUpdate()
    }

    func display(_ frame: VideoFrame) {
        let (waiters, generation, measures) = state.withLockUnchecked { state in
            state.resetPictureRequests()
            state.queue.removeAll()
            state.recentFrames.removeAll()
            state.surfaceWindow = nil
            state.scrubNeedsUpdate = false
            state.queueGeneration += 1
            state.resetDeinterlacing()
            let frame = state.deinterlacer.still(frame)
            state.current = frame
            state.remember(frame)
            state.statistics.scheduledFrames += 1
            state.displayGeneration += 1
            state.updatePictureRequests(using: reconstructor)
            if !state.isCovered { state.needsRedraw = true }
            let measures = state.measuresCombing && frame.combing == nil
            return (state.takeSpaceWaiters(), state.queueGeneration, measures)
        }
        scheduleDisplayLinkUpdate()
        waiters.forEach { $0.resume() }
        if measures, let combDetector {
            Task { await self.redecide(frame, generation: generation, using: combDetector) }
        }
    }

    /// Replaces a single displayed picture, shown first from the stream's last
    /// decision, with one decided from its own combing once that is measured.
    func redecide(_ frame: VideoFrame, generation: Int, using detector: CombDetector) async {
        guard let result = await detector.measureWithPrevious(frame) else { return }
        let changed = state.withLockUnchecked { state -> Bool in
            guard state.queueGeneration == generation,
                  state.current?.pixelBuffer === frame.pixelBuffer
            else { return false }
            var measured = frame
            measured.combing = result.measurement
            let picture = state.deinterlacer.still(measured, previous: result.previous)
            if let index = state.recentFrames.lastIndex(where: { $0.pixelBuffer === frame.pixelBuffer }) {
                state.recentFrames[index] = picture
            }
            state.current = picture
            state.needsRedraw = true
            return true
        }
        if changed { scheduleDisplayLinkUpdate() }
    }

    /// The playback worker has stopped. Keep the visible picture, preview
    /// clock and outstanding native-to-Metal handoff intact.
    func discardPlaybackQueue() {
        let waiters = state.withLockUnchecked { state in
            state.queue.removeAll()
            state.recentFrames.removeAll()
            state.queueGeneration += 1
            state.resetDeinterlacing()
            state.updatePictureRequests(using: reconstructor)
            return state.takeSpaceWaiters()
        }
        waiters.forEach { $0.resume() }
    }

    func flush() {
        let waiters = state.withLockUnchecked { state in
            state.resetPictureRequests()
            state.queue.removeAll()
            state.recentFrames.removeAll()
            state.surfaceWindow = nil
            state.scrubNeedsUpdate = false
            state.queueGeneration += 1
            state.resetDeinterlacing()
            state.displayGeneration += 1
            return state.takeSpaceWaiters()
        }
        scheduleDisplayLinkUpdate()
        waiters.forEach { $0.resume() }
    }

    func clear() {
        combDetector?.reset()
        let (waiters, generation) = state.withLockUnchecked { state in
            state.resetPictureRequests()
            state.queue.removeAll()
            state.recentFrames.removeAll()
            state.surfaceWindow = nil
            state.scrubNeedsUpdate = false
            state.queueGeneration += 1
            state.deinterlacer.resetStream()
            state.current = nil
            state.drawn = nil
            state.clearGeneration += 1
            state.displayGeneration += 1
            state.lastDrawnTime = -.infinity
            state.needsRedraw = true
            state.enhancementLabel = ""
            state.interpolationRate = 0
            return (state.takeSpaceWaiters(), state.queueGeneration)
        }
        if #available(macOS 26.0, *), let enhancer = enhancer as? VideoEnhancer {
            Task { await enhancer.close(before: generation) }
        }
        scheduleDisplayLinkUpdate()
        waiters.forEach { $0.resume() }
    }

    func captureCurrentFrame() async -> CapturedScreenshot? {
        await captureCurrentFrame(nativeFrame: nil)
    }

    func captureCurrentFrame(nativeFrame: VideoFrame?) async -> CapturedScreenshot? {
        let snapshot = state.withLockUnchecked { state -> (work: RenderWork, isHDR: Bool, usesBaseLayer: Bool, alreadyDrawn: Bool) in
            let work = RenderWork(
                frame: nativeFrame ?? state.drawn ?? state.current, hints: state.hints, geometry: state.geometry, picture: state.picture,
                peakNits: state.displayPeakNits, colorSpace: state.colorSpace)
            return (work, state.isHDR, nativeFrame == nil && state.usesBaseLayer,
                    nativeFrame == nil && state.drawn != nil)
        }
        let work = snapshot.work
        guard let source = work.frame, let engine else { return nil }
        let frame = snapshot.alreadyDrawn ? source
            : await reconstructor.picture(for: source, usesBaseLayer: snapshot.usesBaseLayer)
        return await withCheckedContinuation { continuation in
            renderThread.perform {
                let captured = engine.captureScreenshot(
                    frame, geometry: work.geometry, hints: work.hints, isHDR: snapshot.isHDR,
                    colorSpace: work.colorSpace, picture: work.picture)
                continuation.resume(returning: captured)
            }
        }
    }

    var statistics: VideoRendererStatistics {
        var result = state.withLockUnchecked {
            var result = $0.statistics
            result.queuedFrames = $0.queue.count
            result.queueCapacity = $0.queueLimit
            result.displayedPresentationTime = ($0.drawn ?? $0.current)?.presentationTime
            result.renderMode = $0.renderMode
            result.displayPeakNits = $0.displayPeakNits
            let deinterlace = $0.deinterlacer.status
            result.fieldOrder = deinterlace.fieldOrder
            result.isInterlaced = deinterlace.isInterlaced
            result.isSoftTelecine = deinterlace.softTelecine
            result.isHardTelecine = deinterlace.hardTelecine
            result.deinterlaceMode = $0.deinterlacer.settings.mode
            result.combingAverage = deinterlace.combingAverage
            result.enhancement = $0.enhancementLabel
            return result
        }
        reconstructor.statistics.populate(&result)
        if let processing = engine?.processingStatistics {
            result.processingChain = processing.chain
            result.renderGPUMilliseconds = processing.frameGPUMilliseconds
            result.passTimings = processing.passTimings
            result.measuredPeakNits = processing.measuredPeakNits
            result.processingQualityReduction = processing.qualityReduction
            result.failedShaders = processing.failedShaders
            result.neuralModelError = processing.neuralModelError
            result.neuralMilliseconds = processing.neuralMilliseconds
            result.unavailableStages = RenderFallbacks.shared.snapshot
            if let usage = GPUResourceBudget.shared.usage {
                result.gpuMemory = String(
                    format: "%.0f / %.0f MB, %@", Double(usage.allocated) / 1_048_576,
                    Double(usage.recommended) / 1_048_576, GPUResourceBudget.shared.pressure.description)
            }
        }
        return result
    }

    // MARK: - Queue Space

    /// Waits until the queue has room or `spaceWaitTimeout` passes. Because the display
    /// link stops firing while hidden or occluded, the bounded wait lets the producer
    /// retire due frames against the clock and keep decoding in sync with audio.
    func waitForSpace() async {
        if retireFramesIfDisplayStalled() {
            return
        }
        let id = UUID()
        var timeout: Task<Void, Never>?
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Registration and cancellation take the same lock, so cancellation either
                // finds the waiter or is already visible here.
                let registered = state.withLockUnchecked { state -> Bool in
                    guard !Task.isCancelled, state.queue.count >= state.queueLimit else {
                        return false
                    }
                    state.spaceWaiters[id] = continuation
                    return true
                }
                guard registered else {
                    continuation.resume()
                    return
                }
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: Self.spaceWaitTimeout)
                    self?.resumeSpaceWaiter(id)
                }
            }
        } onCancel: {
            resumeSpaceWaiter(id)
        }
        timeout?.cancel()
    }

    static let spaceWaitTimeout: Duration = .milliseconds(100)

    /// The host time of the display link's next refresh, for anchoring the clock; nil while
    /// covered or when the link does not call back in time (hidden window, no display link).
    func nextPresentationTime() async -> CFTimeInterval? {
        let id = UUID()
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<CFTimeInterval?, Never>) in
            let registered = state.withLockUnchecked { state -> Bool in
                guard !state.isCovered else { return false }
                state.startWaiters[id] = continuation
                return true
            }
            guard registered else {
                continuation.resume(returning: nil)
                return
            }
            scheduleDisplayLinkUpdate()
            // Holds the state, not the presenter, so the wait ends even if it goes away.
            let state = state
            Task {
                // Under load the link may settle late; a refresh possibly one off the new
                // cadence still beats starting unanchored, which drops every due picture.
                do { try await Task.sleep(for: Self.startSettleTimeout) } catch {}
                state.withLockUnchecked { state in
                    if state.startWaiters[id] != nil { state.impatientStartWaiters.insert(id) }
                }
                do { try await Task.sleep(for: Self.startWaitTimeout - Self.startSettleTimeout) } catch {}
                let waiter = state.withLockUnchecked { state in
                    state.impatientStartWaiters.remove(id)
                    return state.startWaiters.removeValue(forKey: id)
                }
                if let waiter {
                    Logger(subsystem: "uk.tarun.vidcore", category: "MetalVideoPresenter")
                        .notice("Display link did not answer a start within \(Self.startWaitTimeout, privacy: .public); starting at once")
                    waiter.resume(returning: nil)
                }
            }
        }
        return result
    }

    /// How long a start waits for the link to settle on the playback cadence.
    static let startSettleTimeout: Duration = .milliseconds(150)
    /// How long a start waits for any refresh before starting at once.
    static let startWaitTimeout: Duration = .milliseconds(500)

    /// The display link counts as stalled after this long without an update.
    static let displayStallInterval: CFTimeInterval = 0.25
    static let displayRecoveryInterval: CFTimeInterval = 1.0
    static let displayRecoveryCooldown: CFTimeInterval = 2.0

    func resumeSpaceWaiter(_ id: UUID) {
        let waiter = state.withLockUnchecked { $0.spaceWaiters.removeValue(forKey: id) }
        waiter?.resume()
    }

    /// Advances to the frame due now when the display link has not fired recently.
    /// Returns whether that freed space in the queue.
    func retireFramesIfDisplayStalled() -> Bool {
        var deliversSystemScrub = false
        let result = state.withLockUnchecked { state -> (hasSpace: Bool, shouldWake: Bool, shouldRecreate: Bool) in
            let now = CACurrentMediaTime()
            let stalledFor = now - state.lastUpdateHostTime
            guard stalledFor > Self.displayStallInterval,
                let clock = state.clock
            else {
                return (false, false, false)
            }
            // Nothing is on screen to drop frames from; these are not counted.
            let advanced: Bool
            if state.surfaceWindow != nil {
                advanced = state.advanceScrub()
                if advanced { deliversSystemScrub = state.queueSystemScrubPicture() }
            } else {
                advanced = state.advance(
                    to: clock.mediaTime(atHostTime: now).seconds + state.audioDelay,
                    countingDrops: false
                )
            }
            if advanced {
                state.updatePictureRequests(using: reconstructor)
                state.needsRedraw = true
            }
            let rate = (clock as? PlaybackClock)?.rate ?? 1
            let shouldRecreate = state.isWindowVisible && (rate > 0 || state.scrubNeedsUpdate)
                && stalledFor > Self.displayRecoveryInterval
                && now - state.lastDisplayLinkRecoveryHostTime > Self.displayRecoveryCooldown
            if shouldRecreate {
                state.lastDisplayLinkRecoveryHostTime = now
            }
            return (state.queue.count < state.queueLimit, advanced || state.needsRedraw, shouldRecreate)
        }
        if deliversSystemScrub {
            Task { @MainActor [weak self] in self?.deliverSystemScrubPicture() }
        }
        if result.shouldRecreate {
            recoverDisplayLink()
        } else if result.shouldWake {
            scheduleDisplayLinkUpdate()
        }
        return result.hasSpace
    }

    // MARK: - Display Link

    @MainActor
    func setWindowVisible(_ visible: Bool) {
        let becameVisible = state.withLockUnchecked { state -> Bool in
            let wasVisible = state.isWindowVisible
            state.isWindowVisible = visible
            if visible && !wasVisible {
                state.needsRedraw = true
                state.lastUpdateHostTime = CACurrentMediaTime()
                return true
            }
            return false
        }
        if becameVisible {
            scheduleDisplayLinkUpdate()
        }
    }

    func recoverDisplayLink() {
        logger.notice("Video display link stalled while window is visible; recreating CAMetalDisplayLink")
        renderThread.perform { [weak self] in
            guard let self, self.displayLink != nil else { return }
            self.displayLink?.invalidate()
            self.displayLink = nil
            let link = CAMetalDisplayLink(metalLayer: self.layer)
            link.preferredFrameLatency = 2
            link.isPaused = true
            link.delegate = self
            link.add(to: .current, forMode: .default)
            self.displayLink = link
            self.state.withLockUnchecked { state in
                state.needsRedraw = true
                state.lastUpdateHostTime = CACurrentMediaTime()
            }
            self.updateDisplayLink()
        }
    }

    /// Starts presenting. Call when the layer is in a window.
    @MainActor
    func startDisplayLink() {
        guard engine != nil else { return }
        state.withLockUnchecked { $0.needsRedraw = true }
        renderThread.perform { [weak self] in
            guard let self else { return }
            if self.displayLink == nil {
                let link = CAMetalDisplayLink(metalLayer: self.layer)
                // Two frames of lead time absorb scheduling hiccups on the render thread.
                link.preferredFrameLatency = 2
                link.isPaused = true
                link.delegate = self
                link.add(to: .current, forMode: .default)
                self.displayLink = link
            }
            self.updateDisplayLink()
        }
    }

    func scheduleDisplayLinkUpdate() {
        renderThread.perform { [weak self] in self?.updateDisplayLink() }
    }

    func shaderCompilationFinished(_ name: String) {
        let redraw = state.withLockUnchecked { state -> Bool in
            guard state.current != nil, !state.isCovered, state.picture.comparison != .bypass,
                  state.picture.processing.userShaders.contains(name)
            else { return false }
            state.needsRedraw = true
            return true
        }
        if redraw { scheduleDisplayLinkUpdate() }
    }

    func neuralModelLoaded(_ name: String) {
        let redraw = state.withLockUnchecked { state -> Bool in
            guard state.current != nil, !state.isCovered, state.picture.comparison != .bypass,
                  state.picture.processing.neuralModel == name
            else { return false }
            state.needsRedraw = true
            return true
        }
        if redraw { scheduleDisplayLinkUpdate() }
    }

    func lutLoaded(_ name: String) {
        let redraw = state.withLockUnchecked { state -> Bool in
            guard state.current != nil, !state.isCovered, state.picture.comparison != .bypass,
                  state.picture.processing.sdrLUT == name || state.picture.processing.hdrLUT == name
            else { return false }
            state.needsRedraw = true
            return true
        }
        if redraw { scheduleDisplayLinkUpdate() }
    }

    /// Applies the latest state on the render thread, where link callbacks also run.
    func updateDisplayLink() {
        guard let displayLink else { return }
        let latency: Float = state.withLockUnchecked { $0.surfaceWindow == nil ? 2 : 1 }
        if displayLink.preferredFrameLatency != latency { displayLink.preferredFrameLatency = latency }
        let wasPaused = displayLink.isPaused
        let (shouldPause, range) = state.withLockUnchecked { state -> (Bool, CAFrameRateRange) in
            // The rate can become positive before the timebase starts; keep callbacks
            // enabled during that transition so primed frames can drain.
            let rate = (state.clock as? PlaybackClock)?.rate ?? (state.clock == nil ? 0 : 1)
            let hasPlaybackWork = (rate > 0 || !state.startWaiters.isEmpty)
                && (!state.queue.isEmpty || state.current != nil)
            let shouldPause = !state.needsRedraw && !state.scrubNeedsUpdate && !state.isScrubbing && state.surfaceWindow == nil && !hasPlaybackWork
            if shouldPause {
                state.lastPresentationTime = 0
            } else if wasPaused {
                state.lastUpdateHostTime = CACurrentMediaTime()
            }
            if (state.isScrubbing || state.surfaceWindow != nil), let maximum = state.adaptiveMaximumFPS {
                return (shouldPause, CAFrameRateRange(minimum: maximum, maximum: maximum, preferred: maximum))
            }
            // A clock waiting to start plays at the cadence it is about to need.
            let fps = state.pictureRate * (rate > 0 ? rate : 1)
            guard hasPlaybackWork, let maximum = state.adaptiveMaximumFPS,
                fps.isFinite, fps > 0
            else { return (shouldPause, .default) }

            // Ask for at least one callback per source frame where the display can keep
            // up; a higher cadence remains available for uneven frame spacing.
            let preferred = Float(min(Double(maximum), ceil(fps)))
            return (shouldPause, CAFrameRateRange(
                minimum: preferred, maximum: maximum, preferred: preferred))
        }
        // Keep the last hint while suspended so one-frame queues don't churn it.
        if !shouldPause, displayLink.preferredFrameRateRange != range {
            displayLink.preferredFrameRateRange = range
            displayLinkRangeSettled = false
        }
        if wasPaused != shouldPause {
            displayLink.isPaused = shouldPause
            displayLinkRangeSettled = false
        }
    }

    /// Stops presenting. Call when the layer leaves its window.
    @MainActor
    func stopDisplayLink() {
        renderThread.perform { [weak self] in
            self?.displayLink?.invalidate()
            self?.displayLink = nil
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let presentationTime = update.targetPresentationTimestamp
        var waiters: [CheckedContinuation<Void, Never>] = []
        var blend: (frame: VideoFrame, weight: Float)?
        // Host time minus media time at this refresh, to give queued frames host deadlines.
        var hostOffset: Double?
        var starts: [CheckedContinuation<CFTimeInterval?, Never>] = []
        var deliversSystemScrub = false
        let linkCadenceSettled = displayLinkRangeSettled
        displayLinkRangeSettled = true
        let work = state.withLockUnchecked { state -> RenderWork? in
            state.lastUpdateHostTime = CACurrentMediaTime()
            // Answer only on the playback cadence: the first callback after the link
            // resumes or changes rate can still be on the old one.
            if !state.startWaiters.isEmpty, linkCadenceSettled {
                starts = Array(state.startWaiters.values)
                state.startWaiters.removeAll()
                state.impatientStartWaiters.removeAll()
            } else if !state.impatientStartWaiters.isEmpty {
                starts = state.impatientStartWaiters.compactMap { state.startWaiters.removeValue(forKey: $0) }
                state.impatientStartWaiters.removeAll()
            }
            let interval = presentationTime - state.lastPresentationTime
            if interval > 0.002 && interval < 0.1 {
                state.refreshInterval += (interval - state.refreshInterval) * 0.1
            }
            state.lastPresentationTime = presentationTime

            var advanced = false
            if state.surfaceWindow != nil {
                state.scrubNeedsUpdate = false
                advanced = state.advanceScrub()
                if advanced { deliversSystemScrub = state.queueSystemScrubPicture() }
                waiters = state.takeSpaceWaiters()
            } else if !state.queue.isEmpty, let clock = state.clock {
                let (mediaTime, rate) = clock.mediaTime(atHostTime: presentationTime)
                let target = mediaTime + state.audioDelay
                if abs(rate - 1) < 0.01 { hostOffset = presentationTime - target }
                if abs(rate - 1) < 0.01, state.smoothMotionHelps {
                    // Smooth motion: show the frame that covers the start of this
                    // refresh, blended with the next by the share of it that one covers.
                    let half = 0.5 * state.refreshInterval
                    advanced = state.advance(to: target - half + 0.0005)
                    if let next = state.queue.first, next.reconstruction == nil,
                       next.presentationTime < target + half {
                        blend = (next, Float((target + half - next.presentationTime) / state.refreshInterval))
                    }
                } else {
                    // Show the frame due at the refresh nearest its timestamp.
                    let lead = max(0.5 * state.refreshInterval * max(rate, 0), 0.0005)
                    advanced = state.advance(to: target + lead)
                }
                waiters = state.takeSpaceWaiters()
            }
            if advanced { state.updatePictureRequests(using: reconstructor) }
            let blendChanged = blend != nil || state.blended
            state.blended = blend != nil && !state.isCovered
            guard state.needsRedraw || ((advanced || blendChanged) && !state.isCovered) else { return nil }
            state.needsRedraw = false
            var frame = state.current
            if state.pictureRequests.isEmpty, frame?.reconstruction != nil {
                state.updatePictureRequests(using: reconstructor)
            }
            if !state.isCovered, let source = frame, let reconstruction = state.reconstruction(for: source),
               let request = state.pictureRequests[ObjectIdentifier(reconstruction)] {
                if let pending = reconstruction.start(source, using: reconstructor, request: request) {
                    // Keep the previous picture on screen while the shared signal is pending.
                    guard state.awaitingReconstruction !== request else { return nil }
                    state.awaitingReconstruction = request
                    state.statistics.reconstructionMisses += 1
                    Task { [weak self] in
                        _ = await pending.value
                        guard let self else { return }
                        let redraw = self.state.withLockUnchecked { state -> Bool in
                            guard state.awaitingReconstruction === request else { return false }
                            state.awaitingReconstruction = nil
                            state.needsRedraw = true
                            return true
                        }
                        if redraw { self.scheduleDisplayLinkUpdate() }
                    }
                    return nil
                }
                frame = reconstruction.picture ?? source
            }
            var work = RenderWork(
                frame: frame, hints: state.hints, geometry: state.geometry, picture: state.picture,
                peakNits: state.displayPeakNits, colorSpace: state.colorSpace
            )
            work.displayGeneration = state.displayGeneration
            work.clearGeneration = state.clearGeneration
            work.queueGeneration = state.queueGeneration
            work.isCovered = state.isCovered
            work.pointScale = state.pointScale
            work.framing = state.framing
            work.fillsBounds = state.fillsBounds
            work.frameBudget = state.refreshInterval
            if frame?.reconstruction == nil { work.blend = blend }
            if state.surfaceWindow == nil {
                work.upcoming = state.queue.prefix(3).map { frame in
                    (frame, hostOffset.map { frame.presentationTime + $0 } ?? .infinity)
                }
            }
            return work
        }
        waiters.forEach { $0.resume() }
        starts.forEach { $0.resume(returning: presentationTime) }
        if deliversSystemScrub {
            Task { @MainActor [weak self] in self?.deliverSystemScrubPicture() }
        }
        if let work { render(work, into: update.drawable) }
        updateDisplayLink()
    }

    struct RenderWork {
        let frame: VideoFrame?
        let hints: VideoColorHints
        let geometry: VideoDisplayGeometry
        let picture: VideoPictureAdjustments
        let peakNits: Float
        let colorSpace: CGColorSpace?
        /// Clear instead of drawing `frame`: another layer shows it.
        var isCovered = false
        var displayGeneration = 0
        var clearGeneration = 0
        var queueGeneration = 0
        var pointScale = 1.0
        var framing = VideoViewFraming.fit
        var fillsBounds = false
        /// The display's refresh interval, which the frame's GPU work must fit in.
        var frameBudget: Double?
        /// The next frame and its weight, for smooth motion.
        var blend: (frame: VideoFrame, weight: Float)?
        /// Frames queued after this one, which slow processing can start on early, with the
        /// host time each is due (infinity when not playing at normal speed).
        var upcoming: [(frame: VideoFrame, deadline: Double)] = []
    }

    func render(_ work: RenderWork, into drawable: CAMetalDrawable) {
        guard let engine else { return }
        if drawnQueueGeneration != work.queueGeneration {
            drawnQueueGeneration = work.queueGeneration
            engine.resetPictureAnalysis()
        }
        let commandBuffer: MTLCommandBuffer?
        if work.isCovered {
            commandBuffer = engine.clear(drawable.texture)
        } else if let frame = work.frame {
            if work.colorSpace?.name == CGColorSpace.itur_2100_PQ {
                if let dovi = frame.luminance {
                    updateEDRMetadata(
                        minNits: max(ToneMapping.pqToNits(dovi.sourceMinPQ), 0.0001),
                        maxNits: max(ToneMapping.pqToNits(dovi.sourceMaxPQ), 100.0),
                        tolerance: 1.0)
                } else if work.picture.processing.dynamicPeakDetection,
                          let measured = engine.processingStatistics.measuredPeakNits {
                    // Dynamic peak detection: describe the scene's measured peak so macOS maps
                    // it to the display, as Dolby Vision metadata does.
                    let minNits = state.withLockUnchecked { $0.edrMinNits }
                    let maxNits = min(max(measured, 100.0), 10000.0)
                    updateEDRMetadata(
                        minNits: max(minNits, 0.0001), maxNits: maxNits, tolerance: maxNits * 0.05)
                } else {
                    let (minNits, mastering) = state.withLockUnchecked { ($0.edrMinNits, $0.masteringMaxNits) }
                    if mastering > 0 {
                        updateEDRMetadata(minNits: minNits, maxNits: mastering, tolerance: 1.0)
                    }
                }
            }
            var target = RenderTarget(
                texture: drawable.texture, displayPeakNits: work.peakNits,
                colorSpace: work.colorSpace, pointScale: work.pointScale,
                frameBudget: work.frameBudget
            )
            target.framing = work.framing
            engine.fillsBounds = work.fillsBounds
            engine.isPaused = state.withLockUnchecked {
                ($0.clock?.mediaTime(atHostTime: CACurrentMediaTime()).rate ?? 0) == 0
            }
            commandBuffer = engine.render(
                frame, to: target, geometry: work.geometry, hints: work.hints, picture: work.picture,
                blending: work.blend, upcoming: work.upcoming)
        } else {
            // Nothing to show (closed or not yet loaded): release cached textures too.
            engine.flush()
            commandBuffer = engine.clear(drawable.texture)
        }
        guard let commandBuffer else {
            // Don't hold a hand back on a frame that cannot be drawn.
            let onDrawn = state.withLockUnchecked { state -> (@MainActor @Sendable () -> Void)? in
                guard state.displayGeneration == work.displayGeneration else { return nil }
                defer { state.onDrawn = nil }
                return state.onDrawn
            }
            if let onDrawn { Task { @MainActor in onDrawn() } }
            return
        }
        let submission = state.withLockUnchecked { state -> Int in
            state.drawableSubmissions &+= 1
            return state.drawableSubmissions
        }
        if !work.isCovered {
            let markPresented: @Sendable (CFTimeInterval) -> Void = { [weak self] presentedTime in
                let onDrawn = self?.state.withLockUnchecked { state -> (@MainActor @Sendable () -> Void)? in
                    if presentedTime > 0 {
                        if work.frame != nil { state.statistics.presentedFrames += 1 }
                    } else {
                        // The last drawable before the link idles (e.g. a paused seek) can reach
                        // the screen without a timestamp; a discarded drawable has a newer
                        // submission, so only the latest counts as shown.
                        guard submission == state.drawableSubmissions else { return nil }
                        if work.frame != nil {
                            state.statistics.presentedFrames += 1
                            state.statistics.presentedWithoutTimestamp += 1
                        }
                    }
                    guard state.clearGeneration == work.clearGeneration,
                          presentedTime >= state.lastDrawnTime || presentedTime == 0 else { return nil }
                    state.lastDrawnTime = max(state.lastDrawnTime, presentedTime)
                    state.drawn = work.frame
                    // A scrub calls `display` faster than drawables reach the screen, so `drawn`
                    // follows every presented picture while `onDrawn` waits for the latest.
                    guard state.displayGeneration == work.displayGeneration else { return nil }
                    defer { state.onDrawn = nil }
                    return state.onDrawn
                }
                if let onDrawn { Task { @MainActor in onDrawn() } }
            }
            #if targetEnvironment(simulator)
            // Simulator drawables have no presented handler: count the picture as shown,
            // without a timestamp, once its command buffer completes.
            commandBuffer.addCompletedHandler { _ in markPresented(0) }
            #else
            drawable.addPresentedHandler { drawable in markPresented(drawable.presentedTime) }
            #endif
        }
        if !work.isCovered && work.frame != nil {
            state.withLockUnchecked { $0.statistics.metalSubmittedFrames += 1 }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()

        guard !work.isCovered else { return }
        let mode = work.frame == nil ? "Idle" : engine.renderMode
        state.withLockUnchecked { $0.renderMode = mode }
    }

    // MARK: - Layer Geometry

    @MainActor
    func updateDrawableSize(_ size: CGSize, scale: CGFloat) {
        layer.contentsScale = scale
        let pixels = CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
        let changed = state.withLockUnchecked { state -> Bool in
            let changed = layer.drawableSize != pixels || state.pointScale != Double(scale)
            state.pointScale = Double(scale)
            state.drawableSize = pixels
            if changed { state.needsRedraw = true }
            return changed
        }
        guard changed else { return }
        layer.drawableSize = pixels
        scheduleDisplayLinkUpdate()
    }

}

/// A thread with a run loop that drives the display link.
/// Sendable: its run loop is used only from the thread itself; others enqueue work with `perform`.
final class PresentationThread: Thread, @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    var runLoop: CFRunLoop?

    override init() {
        super.init()
        name = "VidCore.VideoPresentation"
        qualityOfService = .userInteractive
        start()
        started.wait()
    }

    override func main() {
        runLoop = CFRunLoopGetCurrent()
        // A port keeps the run loop alive between display link callbacks.
        RunLoop.current.add(NSMachPort(), forMode: .default)
        started.signal()
        while !isCancelled {
            autoreleasepool {
                _ = RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }
    }

    func perform(_ block: @escaping () -> Void) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    func stop() {
        cancel()
        perform { CFRunLoopStop(CFRunLoopGetCurrent()) }
    }
}
