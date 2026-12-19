import AVFoundation
import CoreMedia
import CoreVideo
import MediaCore
import OSLog
import Observation
import QuartzCore

/// Routes eligible frames to system presentation, with Metal for everything the system layer
/// cannot show. One path draws at a time: while the system layer shows the video, Metal follows
/// the same frames for capture, seek previews and hand-back without drawing; when source
/// orientation or forced deinterlacing needs Metal, the system layer is not fed.
@Observable
@MainActor
public final class VideoPresentationTarget: VideoRendererTarget {
    let nativeViewport = CALayer()
    weak var nativeOrderLayer: CALayer?
    private let displayLayer = AVSampleBufferDisplayLayer()
    public var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer { displayLayer }
    var isPictureInPictureActive = false
    var isRestoringFromPictureInPicture = false
    var isMetalRestoreRevealed = false
    var isFinishingPictureInPictureRestore = false
    @ObservationIgnored var restoreRevealTask: Task<Void, Never>?
    @ObservationIgnored var restoreFinishTask: Task<Void, Never>?
    var allowsDirectVideo: Bool { usesDirectVideo || (isPictureInPictureActive && !showsDolbyVision) }
    let metal: MetalVideoPresenter
    let pictureInPicture = PictureInPicturePresentation()
    let logger = Logger(subsystem: "uk.tarun.vidcore", category: "VideoPresentation")
    private var clock: PlaybackClock?
    private(set) var videoTimebase: CMTimebase?
    private(set) var compatibilityID: Int?
    private(set) var profile: Int?
    private var usesBaseLayer = false
    private(set) var geometry = VideoDisplayGeometry()
    private(set) var picture = VideoPictureAdjustments()
    private var duration = CMTime.invalid
    private var audioDelay = 0.0
    @ObservationIgnored private var generation = 0
    private(set) var hasNativeFrame = false
    private var hasDisplayedNativeImage = false
    /// The system renderer holds samples or a picture from an earlier enqueue.
    private var nativeHasContent = false
    var showsDolbyVision = false
    var usesDirectVideo = false
    private var hasVideoFrame = false
    private var nativeFramesMissing = false
    private var nativeCrop = SIMD4<Double>(0, 0, 1, 1)
    private var fillsBounds = false
    private var viewFraming = VideoViewFraming.fit
    private var lastActiveArea: (area: DolbyVisionActiveArea, width: Int, height: Int)?
    private var cropAspectCallback: (@MainActor @Sendable (Double) -> Void)?
    private var lastReportedCropAspect: Double = 1.0

    public private(set) var dolbyVisionFallback: DolbyVisionFallbackReason?
    public var isPresentingNativeDolbyVision: Bool {
        showsDolbyVision && !nativeFailed && settingsAllowNative
    }
    private var consecutiveMissingNativeFrames = 0
    private var nativeFrameIsReconstructedFEL = false
    private var nativeFrameIsReconstructedP5 = false
    /// Set on the main actor; read only by `deinit`.
    @ObservationIgnored private nonisolated(unsafe) var decodeFailureObserver: NSObjectProtocol?
    /// Set on the main actor; read only by `deinit`.
    @ObservationIgnored private nonisolated(unsafe) var readinessObserver: NSObjectProtocol?
    /// Set on the main actor; read only by `deinit`.
    @ObservationIgnored private nonisolated(unsafe) var flushRequiredObserver: NSObjectProtocol?
    @ObservationIgnored private var backpressure = NativeRendererBackpressure()
    #if DEBUG
    @ObservationIgnored var nativeReadinessOverride: Bool?
    #endif
    @ObservationIgnored private var nativeSubmittedFrames = 0
    @ObservationIgnored private var nativeInferredPresentedFrames = 0
    @ObservationIgnored private var nativeBackpressureSkips = 0
    @ObservationIgnored private var pendingNativePresentationTimes: [Double] = []
    /// Internal so the Picture in Picture extension can set it aside; set it only here and there.
    var nativeFailure: DolbyVisionFallbackReason?
    var nativeFailed: Bool { nativeFailure != nil }
    var failedOrientation: VideoPixelOrientation?
    /// The inline failure held while PiP runs; see `setPictureInPictureActive`.
    var inlineFailureDuringPictureInPicture: (reason: DolbyVisionFallbackReason, orientation: VideoPixelOrientation?)?
    var keepsPictureInPictureStandby = false  // See `setPictureInPictureStandby`.
    var standbyHasFrame = false  // See `standbyWantsFrame`.
    var bounds = CGRect.zero

    /// Frames on their way to the system layer, in presentation order; their reconstruction
    /// runs on the GPU while later frames decode.
    @ObservationIgnored private(set) var nativeQueue: [NativeSample] = []
    @ObservationIgnored private var refillingNativeQueue = false
    @ObservationIgnored private var nativeDrain: Task<Void, Never>?
    @ObservationIgnored var readinessRequestToken = 0
    @ObservationIgnored private var nativeSpaceWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Source pictures paired with accepted samples, including the picture held across a
    /// missing sample; keep the last due picture and pending samples.
    @ObservationIgnored private var nativePictures: [VideoFrame] = []
    @ObservationIgnored private var heldNativePicture: VideoFrame?
    /// Presentation time of the last frame queued for the system layer.
    @ObservationIgnored private var lastNativeTime = -Double.infinity

    /// The benchmark matches the displayed IOSurface to its source timestamp.
    @ObservationIgnored @_spi(Benchmark) public var onNativeSample: ((CVPixelBuffer, Double) -> Void)?
    var isScrubbingPresentation = false
    /// A slider or surface scrub presented by the system layer (see `beginSystemScrub`).
    var isSystemScrub = false
    private(set) var metalIsCovered = false
    /// Metal has drawn the current frame since it was last covered.
    private(set) var metalIsCurrent = true
    private var coverChange = 0
    @ObservationIgnored var metalCurrentWaiters: [@MainActor () -> Void] = []

    /// Frames the system path may hold before decoding waits for it.
    private static let nativeLookahead = 3

    init(metal: MetalVideoPresenter) {
        self.metal = metal
        nativeViewport.masksToBounds = true
        nativeViewport.addSublayer(displayLayer)
        displayLayer.videoGravity = .resize
        displayLayer.isHidden = true
        decodeFailureObserver = NotificationCenter.default.addObserver(
            forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
            object: displayLayer.sampleBufferRenderer, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.hasNativeFrame, !self.nativeFailed else { return }
                self.fallBackToMetal()
            }
        }
        flushRequiredObserver = NotificationCenter.default.addObserver(
            forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
            object: displayLayer.sampleBufferRenderer, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.nativeFailed,
                      self.displayLayer.sampleBufferRenderer.requiresFlushToResumeDecoding else { return }
                self.fallBackToMetal()
            }
        }
        if #available(macOS 14.4, *) {
            readinessObserver = NotificationCenter.default.addObserver(
                forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
                object: displayLayer, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.displayLayer.isReadyForDisplay {
                        self.hasDisplayedNativeImage = true
                    }
                    self.updateVisibility()
                }
            }
        }
    }

    deinit {
        if let decodeFailureObserver { NotificationCenter.default.removeObserver(decodeFailureObserver) }
        if let readinessObserver { NotificationCenter.default.removeObserver(readinessObserver) }
        if let flushRequiredObserver { NotificationCenter.default.removeObserver(flushRequiredObserver) }
    }

    public func configure(for info: VideoInfo?, frameQueueCapacity: Int) {
        configure(for: info, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: false)
    }

    @MainActor
    public func configure(for info: VideoInfo?, frameQueueCapacity: Int, usesBaseLayer: Bool) {
        clear()
        configureOutput(for: info, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: usesBaseLayer)
    }

    public func switchPresentation(for info: VideoInfo, frameQueueCapacity: Int, usesBaseLayer: Bool) {
        // Metal follows the current frame even while covered; a visible native layer stays
        // up until Metal has drawn that frame in its place.
        metal.flush()
        resetNative(removingImage: true)
        configureOutput(for: info, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: usesBaseLayer)
    }

    private func configureOutput(for info: VideoInfo?, frameQueueCapacity: Int, usesBaseLayer: Bool) {
        pictureInPicture.resetStream()
        metal.configure(for: info, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: usesBaseLayer)
        self.usesBaseLayer = usesBaseLayer
        profile = info?.doviProfile
        showsDolbyVision = info?.isDolbyVision == true && !usesBaseLayer
        usesDirectVideo = info?.isInterlaced == false && !usesBaseLayer && !showsDolbyVision
        compatibilityID = usesBaseLayer
            ? nil
            : profile.flatMap { profile in
                info?.doviCompatibilityID.flatMap {
                    DolbyVisionConfiguration.systemCompatibilityID(profile: profile, compatibilityID: $0)
                }
            }
        nativeFailure = nil
        failedOrientation = nil
        inlineFailureDuringPictureInPicture = nil
        geometry = info?.displayGeometry ?? VideoDisplayGeometry()
        let fps = info?.frameRate ?? 0
        duration = fps.isFinite && fps > 0 ? CMTime(seconds: 1 / fps, preferredTimescale: 600_000) : .invalid
        updateTimebase()
        layout(in: bounds)
        updateFallbackStatus()
    }

    public func setClock(_ clock: (any VideoPresentationClock)?) {
        let nextClock = clock as? PlaybackClock
        if self.clock !== nextClock {
            clear()
            self.clock = nextClock
            videoTimebase = nil
            updateTimebase()
        }
        metal.setClock(clock)
    }

    func updateTimebase() {
        // The PiP standby may feed raw frames of any stream, so it needs the timebase too.
        guard allowsDirectVideo || compatibilityID != nil || keepsPictureInPictureStandby, let clock else {
            videoTimebase = nil
            displayLayer.controlTimebase = nil
            return
        }
        if videoTimebase == nil {
            guard CMTimebaseCreateWithSourceTimebase(
                allocator: kCFAllocatorDefault, sourceTimebase: clock.timebase, timebaseOut: &videoTimebase
            ) == noErr else {
                displayLayer.controlTimebase = nil
                return
            }
        }
        guard let videoTimebase else { return }

        // Run at the audio clock's rate through pauses and seeks; positive delay advances
        // video relative to audio, as in the Metal presenter.
        let offset = CMTime(seconds: audioDelay, preferredTimescale: 600_000)
        guard CMTimebaseSetRateAndAnchorTime(
            videoTimebase, rate: 1, anchorTime: offset, immediateSourceTime: .zero
        ) == noErr else {
            self.videoTimebase = nil
            displayLayer.controlTimebase = nil
            fallBackToMetal()
            return
        }
        if displayLayer.controlTimebase !== videoTimebase {
            displayLayer.controlTimebase = videoTimebase
        }
    }

    public func setGeometry(_ geometry: VideoDisplayGeometry) {
        let allowedNative = settingsAllowNative, fedNative = allowsNativeFeed
        let orientationChanged = self.geometry.pixelOrientation != geometry.pixelOrientation
        self.geometry = geometry
        metal.setGeometry(geometry)
        layout(in: bounds)
        if let failedOrientation, failedOrientation != geometry.pixelOrientation {
            nativeFailure = nil
            self.failedOrientation = nil
        }
        if orientationChanged, allowedNative, settingsAllowNative {
            resetNative(removingImage: true)
            resumeNative()
        } else {
            settingsChanged(fedNative: fedNative)
        }
    }

    public func setPictureAdjustments(_ picture: VideoPictureAdjustments) {
        guard self.picture != picture else { return }
        let allowedNative = settingsAllowNative, fedNative = allowsNativeFeed
        let colorsChanged = self.picture.shaderValues != picture.shaderValues
        let processingChanged = self.picture.processing.nativeCompatible != picture.processing.nativeCompatible
            || self.picture.processing.maskBlackBars != picture.processing.maskBlackBars
        let cropChanged = self.picture.processing.cropBlackBars != picture.processing.cropBlackBars
        self.picture = picture
        if cropChanged, !picture.processing.cropBlackBars, abs(lastReportedCropAspect - 1.0) > 0.01 {
            fillsBounds = true
            metal.setFillsBounds(true)
        }
        metal.setPictureAdjustments(picture)
        if cropChanged {
            updateNativeCrop()
        }
        if (colorsChanged || processingChanged), allowedNative, settingsAllowNative, showsDolbyVision, !nativeFailed {
            // Replace queued samples while holding the current system picture during slider changes.
            resetNative(removingImage: false)
            resumeNative()
        } else {
            settingsChanged(fedNative: fedNative)
        }
    }

    public func setAudioDelay(_ delay: Double) {
        guard audioDelay != delay else { return }
        audioDelay = delay
        metal.setAudioDelay(delay)
        updateTimebase()
        updateFallbackStatus()
    }

    public func setCropAspectCallback(_ callback: (@MainActor @Sendable (Double) -> Void)?) {
        cropAspectCallback = callback
        guard let callback else {
            metal.setCropAspectCallback(nil)
            return
        }
        metal.setCropAspectCallback { [weak self] aspect in
            guard let self, !self.isPresentingNativeDolbyVision else { return }
            self.lastReportedCropAspect = aspect
            callback(aspect)
        }
    }

    public func setFillsBounds(_ fill: Bool) {
        guard fillsBounds != fill else { return }
        fillsBounds = fill
        metal.setFillsBounds(fill)
        layout(in: bounds)
    }

    public func setViewFraming(_ framing: VideoViewFraming) {
        guard viewFraming != framing else { return }
        viewFraming = framing
        metal.setViewFraming(framing)
        layout(in: bounds)
    }

    func layout(in bounds: CGRect) {
        self.bounds = bounds
        let composing = isPictureInPictureActive && pictureInPicture.usesComposedCanvas(picture, geometry)
        let crop = composing ? SIMD4<Double>(0, 0, 1, 1) : nativeCrop
        let aspect = geometry.aspectRatio * (composing ? pictureInPicture.cropAspectValue : crop.z / max(crop.w, 0.01))
        guard aspect.isFinite, aspect > 0, bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Matches the Metal viewport, so both presenters cover the same points.
        #if canImport(UIKit)
        let flipped = true
        #else
        let flipped = false
        #endif
        let rect = fillsBounds
            ? VideoDisplayGeometry.filledRect(aspect: aspect, in: bounds.size)
            : VideoDisplayGeometry.framedRect(
                aspect: aspect, in: bounds.size,
                framing: (composing && !isRestoringFromPictureInPicture) ? .fit : viewFraming,
                flipped: flipped)
        nativeViewport.frame = rect.offsetBy(dx: bounds.minX, dy: bounds.minY)
        if composing {
            displayLayer.frame = nativeViewport.bounds
        } else if geometry.pixelOrientation != nil {
            displayLayer.frame = geometry.pictureFrame(in: nativeViewport.bounds.size, crop: crop)
        }
        CATransaction.commit()
    }

    private func updateNativeCrop(from frame: VideoFrame? = nil) {
        if let frame {
            let w = CVPixelBufferGetWidth(frame.pixelBuffer)
            let h = CVPixelBufferGetHeight(frame.pixelBuffer)
            if let area = frame.activeArea, area.masks(width: w, height: h) {
                lastActiveArea = (area, w, h)
            } else {
                lastActiveArea = nil
            }
        }
        let next: SIMD4<Double>
        if picture.processing.cropBlackBars, let info = lastActiveArea, info.width > 0, info.height > 0 {
            let w = Double(info.width)
            let h = Double(info.height)
            let left = Double(info.area.left) / w
            let top = Double(info.area.top) / h
            let cropW = Double(info.width - info.area.left - info.area.right) / w
            let cropH = Double(info.height - info.area.top - info.area.bottom) / h
            next = (cropW > 0.1 && cropH > 0.1) ? SIMD4(left, top, cropW, cropH) : SIMD4(0, 0, 1, 1)
        } else {
            next = SIMD4(0, 0, 1, 1)
        }
        if next != nativeCrop {
            nativeCrop = next
            layout(in: bounds)
        }
        if isPresentingNativeDolbyVision {
            let cropAspect = nativeCrop.z / max(nativeCrop.w, 0.01)
            if abs(cropAspect - lastReportedCropAspect) > 0.01 {
                lastReportedCropAspect = cropAspect
                cropAspectCallback?(cropAspect)
            }
        }
    }

    public func enqueueWhenReady(_ frame: VideoFrame) async {
        detectDolbyVision(in: frame)
        let generation = self.generation
        await metal.enqueueWhenReady(frame)
        guard self.generation == generation, !Task.isCancelled else { return }
        noteVideoFrame()
        await waitForNativeSpace(generation)
        guard self.generation == generation, !Task.isCancelled else { return }
        submitNative(frame, immediately: false)
        await waitForNativeSpace(generation)
    }

    public func display(_ frame: VideoFrame) {
        detectDolbyVision(in: frame)
        if isSystemScrub {
            if !canEnqueue(frame, immediately: true) || !systemLayerShowsVideo {
                resetNative(removingImage: true)
            }
        } else {
            resetNative(removingImage: false)
        }
        metal.display(frame)
        noteVideoFrame()
        submitNative(frame, immediately: true)
    }


    public func clear() {
        endScrubPresentation()
        isRestoringFromPictureInPicture = false
        isMetalRestoreRevealed = false
        isFinishingPictureInPictureRestore = false
        restoreRevealTask?.cancel()
        restoreRevealTask = nil
        restoreFinishTask?.cancel()
        restoreFinishTask = nil
        drainMetalCurrentWaiters()
        hasVideoFrame = false
        lastActiveArea = nil
        updateNativeCrop()
        resetNative(removingImage: true)
        metal.clear()
    }

    private func detectDolbyVision(in frame: VideoFrame) {
        updateNativeCrop(from: frame)
        guard !usesBaseLayer, profile == nil || profile == 0
                || (profile == 8 && compatibilityID == nil && frame.doviProfile == 8) else { return }
        if frame.doviProfile == 5, frame.reconstruction != nil {
            profile = 5
            compatibilityID = 1
            metal.enableInBandHDR(profile: 5)
        } else if frame.doviProfile == 8 {
            profile = 8
            if frame.inferredDolbyVisionCompatibilityID > 0 {
                compatibilityID = frame.inferredDolbyVisionCompatibilityID
                metal.enableInBandHDR(profile: 8, hlg: compatibilityID == 4)
            }
        } else {
            return
        }
        if usesDirectVideo { resetNative(removingImage: true) }
        usesDirectVideo = false
        showsDolbyVision = true
        if compatibilityID != nil { updateTimebase() }
        updateFallbackStatus()
    }

    private func noteVideoFrame() {
        guard !hasVideoFrame else { return }
        hasVideoFrame = true
        updateFallbackStatus()
    }

    public var presentedFrame: VideoFrame? { metal.presentedFrame }
    public var thumbnailFrame: VideoFrame? { visibleNativePicture() ?? metal.thumbnailFrame }

    public var statistics: VideoRendererStatistics {
        updateInferredNativePresentations()
        var result = metal.statistics
        result.nativeSubmittedFrames = nativeSubmittedFrames
        result.nativeInferredPresentedFrames = nativeInferredPresentedFrames
        result.nativeBackpressureSkips = nativeBackpressureSkips
        if !displayLayer.isHidden {
            if let native = nativePictureAtCurrentTime() { result.displayedPresentationTime = native.presentationTime }
            if usesDirectVideo { result.renderMode = "System video" }
            else if nativeFrameIsReconstructedFEL { result.renderMode = "System Dolby Vision · FEL reconstructed" }
            else if nativeFrameIsReconstructedP5 { result.renderMode = "System Dolby Vision · P5 reconstructed" }
            else { result.renderMode = "System Dolby Vision" }
        }
        return result
    }

    public func captureCurrentFrame() async -> CapturedScreenshot? {
        let frame = await visibleNativePicture()
        return await metal.captureCurrentFrame(nativeFrame: frame)
    }

    private func visibleNativePicture() -> VideoFrame? {
        displayLayer.isHidden ? nil : nativePictureAtCurrentTime()
    }

    private func nativePictureAtCurrentTime() -> VideoFrame? {
        let time = videoTimebase.map { CMTimebaseGetTime($0).seconds } ?? -.infinity
        return nativePictures.last { $0.sourcePresentationTime <= time }
            ?? heldNativePicture ?? nativePictures.first
    }

    // MARK: - Native Queue

    /// Queues `frame` for the system layer and starts any reconstruction it needs.
    /// A frame at or before the last one queued is already on its way.
    func submitNative(_ decoded: VideoFrame, immediately: Bool) {
        // The system layer has no bar detection; it masks to the Level 5 active area.
        let frame = decoded.maskingActiveArea(picture.processing.maskBlackBars)
        let pip = pictureInPictureSnapshot(for: frame)
        // A system Dolby Vision layer only takes pictures of its profile; a picture without
        // that metadata would be refused silently and freeze the layer.
        if pip == nil, showsDolbyVision, compatibilityID != nil, !nativeFailed, !isScrubbingPresentation,
           settingsAllowNative, frame.doviProfile != profile {
            fallBackToMetal(reason: .missingFrames)
            return
        }
        if isSystemScrub, immediately {
            // Keep the in-flight preparation and replace only its successor.
            while nativeQueue.count > 1 { nativeQueue.removeLast().cancelPreparation() }
        }
        let orientation = geometry.pixelOrientation
        guard nativeQueue.count < Self.nativeLookahead,
              canEnqueue(frame, immediately: immediately, composing: pip != nil),
              pip != nil || orientation != nil,
              immediately || frame.presentationTime > lastNativeTime else { return }
        if pip == nil, VideoDisplaySample.requiresMetal(frame.pixelBuffer) {
            if !feedsPictureInPictureStandby { fallBackToMetal(reason: .unsupportedProfile) }
            return
        }
        guard pip != nil || standbyWantsFrame else { return }
        lastNativeTime = frame.presentationTime
        let sampleFrame = pip.map { pictureInPicture.deinterlaced(frame, snapshot: $0) } ?? frame
        let sample = nativeSample(sampleFrame, immediately: immediately, orientation: orientation, pip: pip)
        if isSystemScrub, immediately, sample.preparation == nil, nativeQueue.isEmpty {
            enqueueNative(frame, source: decoded, immediately: true)
            return
        }
        nativeQueue.append(sample)
        if nativeDrain == nil {
            let generation = generation
            nativeDrain = Task { [weak self] in await self?.drainNative(generation) }
        }
    }

    /// Enqueues samples in order as reconstruction completes and the system renderer has room.
    private func drainNative(_ generation: Int) async {
        while self.generation == generation, let sample = nativeQueue.first {
            var decision = await nativeEnqueueDecision(for: sample, generation: generation)
            guard let initialDecision = decision else { return }
            var output: VideoFrame?
            if initialDecision == .enqueue {
                if let preparation = sample.preparation {
                    output = await preparation.value
                    guard self.generation == generation else { return }
                    decision = await nativeEnqueueDecision(for: sample, generation: generation)
                } else {
                    output = sample.frame
                }
            }
            guard self.generation == generation, let decision else { return }
            nativeQueue.removeFirst()
            if decision == .skip {
                nativeBackpressureSkips += 1
                sample.cancelPreparation()
            } else {
                enqueueNative(output, source: sample.frame, immediately: sample.immediately)
            }
            guard self.generation == generation else { return }
            if refillingNativeQueue { refillNativeQueue() }
            if nativeQueue.count < Self.nativeLookahead { resumeNativeSpaceWaiters() }
        }
        if self.generation == generation { nativeDrain = nil }
    }

    private func nativeEnqueueDecision(
        for sample: NativeSample, generation: Int
    ) async -> NativeRendererBackpressure.Decision? {
        let renderer = displayLayer.sampleBufferRenderer
        while self.generation == generation, !Task.isCancelled {
            let time = videoTimebase.map { CMTimebaseGetTime($0).seconds } ?? -.infinity
            let rate = videoTimebase.map { CMTimebaseGetEffectiveRate($0) } ?? 0
            let frameDuration = sample.frame.sourceDuration > 0 ? sample.frame.sourceDuration : duration.seconds
            let failed = renderer.requiresFlushToResumeDecoding || renderer.status == .failed
            var ready = renderer.isReadyForMoreMediaData
            #if DEBUG
            ready = nativeReadinessOverride ?? ready
            #endif
            let decision = backpressure.decide(
                ready: ready, failed: failed,
                immediately: sample.immediately, playing: rate > 0,
                now: CACurrentMediaTime(), lateness: time - sample.frame.sourcePresentationTime,
                frameDuration: frameDuration.isFinite && frameDuration > 0 ? frameDuration : 1 / 24
            )
            switch decision {
            case .enqueue, .skip:
                return decision
            case .fallBack:
                guard feedsPictureInPictureStandby else {
                    fallBackToMetal(reason: failed ? .systemUnavailable : .rendererBackpressure)
                    return nil
                }
                // The standby drops this sample, starts its judgement afresh and carries on.
                refuseNative()
                backpressure = NativeRendererBackpressure()
                return .skip
            case .wait:
                // Wake when the renderer has room, or after at most a frame interval, so
                // lateness, skips and fallback are still judged in time.
                let interval = frameDuration.isFinite && frameDuration > 0 ? frameDuration : 1 / 24
                var watchesReadiness = true
                #if DEBUG
                watchesReadiness = nativeReadinessOverride == nil
                #endif
                await waitForRenderer(
                    renderer, watchesReadiness: watchesReadiness, timeout: rate > 0 ? interval : 0.25)
            }
        }
        return nil
    }

    /// Lets decoding run a few frames ahead of the system layer, and no further.
    private func waitForNativeSpace(_ generation: Int) async {
        while self.generation == generation, nativeQueue.count >= Self.nativeLookahead, !Task.isCancelled {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    nativeSpaceWaiters[id] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.nativeSpaceWaiters.removeValue(forKey: id)?.resume() }
            }
        }
    }

    private func resumeNativeSpaceWaiters() {
        guard !nativeSpaceWaiters.isEmpty else { return }
        let waiters = nativeSpaceWaiters.values
        nativeSpaceWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Feeds the system layer again from the frame on screen and Metal's queued frames;
    /// decoded frames already among them are not queued twice.
    func resumeNative() {
        if let current = metal.pendingFrames.current {
            submitNative(current, immediately: true)
        }
        refillingNativeQueue = true
        refillNativeQueue()
    }

    private func refillNativeQueue() {
        for frame in metal.pendingFrames.queued where frame.presentationTime > lastNativeTime {
            guard nativeQueue.count < Self.nativeLookahead else { return }
            submitNative(frame, immediately: false)
        }
        refillingNativeQueue = false
    }

    func resetNative(removingImage: Bool) {
        standbyHasFrame = false
        updateInferredNativePresentations()
        pendingNativePresentationTimes.removeAll()
        heldNativePicture = displayLayer.isHidden ? nil : nativePictureAtCurrentTime()
        nativePictures.removeAll()
        generation += 1
        backpressure = NativeRendererBackpressure()
        refillingNativeQueue = false
        consecutiveMissingNativeFrames = 0
        lastNativeTime = -.infinity
        for sample in nativeQueue { sample.cancelPreparation() }
        nativeQueue.removeAll()
        nativeDrain?.cancel()
        nativeDrain = nil
        readinessRequestToken += 1
        displayLayer.sampleBufferRenderer.stopRequestingMediaData()
        resumeNativeSpaceWaiters()
        if nativeHasContent || displayLayer.sampleBufferRenderer.requiresFlushToResumeDecoding
            || displayLayer.sampleBufferRenderer.status == .failed {
            // A visible picture stays until Metal has drawn in its place (updateVisibility).
            let removesImage = removingImage && displayLayer.isHidden
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: removesImage)
            if removesImage { nativeHasContent = false }
        }
        if removingImage {
            if isSystemScrub { endSystemScrub(uncoveringMetal: true) }
            nativeFramesMissing = false
            hasNativeFrame = false
            hasDisplayedNativeImage = false
            updateVisibility()
        }
    }

    // MARK: - Visibility

    func updateVisibility() {
        let nativeReady: Bool
        if #available(macOS 14.4, *) {
            nativeReady = hasDisplayedNativeImage || displayLayer.isReadyForDisplay
        } else {
            nativeReady = true
        }
        if hasNativeFrame && nativeReady && settingsAllowNative && !nativeFailed && !feedsPictureInPictureStandby {
            nativeFramesMissing = false
            setNativeLayerHidden(false)
            if isRestoringFromPictureInPicture || isFinishingPictureInPictureRestore {
                uncoverMetal()
            } else {
                coverMetal()
            }
        } else if feedsPictureInPictureStandby && hasNativeFrame {
            uncoverMetal()
            setNativeLayerHidden(false)
        } else {
            uncoverMetal()
            // Keep the system picture up until Metal has drawn the current frame.
            if metalIsCurrent { setNativeLayerHidden(true) }
        }
        updateStandbyLayerOrder()
        updateFallbackStatus()
    }

    private func updateFallbackStatus() {
        let reason: DolbyVisionFallbackReason?
        if !showsDolbyVision || !hasVideoFrame || !metalIsCurrent || (!displayLayer.isHidden && metalIsCovered) {
            reason = nil
        } else if picture.deinterlace.mode == .forced {
            reason = .deinterlacing
        } else if geometry.pixelOrientation == nil {
            reason = .geometry
        } else if compatibilityID == nil {
            reason = .unsupportedProfile
        } else if let nativeFailure {
            reason = nativeFailure
        } else if clock != nil && videoTimebase == nil {
            reason = .systemUnavailable
        } else if nativeFramesMissing {
            reason = .missingFrames
        } else {
            reason = nil
        }
        if dolbyVisionFallback != reason { dolbyVisionFallback = reason }
    }

    private func setNativeLayerHidden(_ hidden: Bool) {
        guard displayLayer.isHidden != hidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.isHidden = hidden
        CATransaction.commit()
        // A picture held for the hand back is out of date once Metal shows the video.
        if hidden && nativeHasContent && !hasNativeFrame {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
            nativeHasContent = false
            heldNativePicture = nil
            nativePictures.removeAll()
        }
    }

    /// Stops Metal drawing under a system layer with a picture on screen. Before macOS 14.4
    /// readiness is unknown, so Metal keeps drawing.
    private func coverMetal() {
        guard #available(macOS 14.4, *), !metalIsCovered else { return }
        metalIsCovered = true
        metalIsCurrent = false
        coverChange += 1
        metal.setCovered(true)
        drainMetalCurrentWaiters()
    }

    /// `metalIsCurrent` follows once its frame is on screen.
    private func uncoverMetal() {
        guard metalIsCovered else { return }
        metalIsCovered = false
        coverChange += 1
        let change = coverChange
        let caughtUp: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.coverChange == change, !self.metalIsCurrent else { return }
            self.metalIsCurrent = true
            self.updateVisibility()
            self.drainMetalCurrentWaiters()
        }
        metal.setCovered(false, onDrawn: caughtUp)
        // Never leave a stale system picture up if no drawable reports presentation
        // (e.g. while occluded).
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            caughtUp()
        }
    }

    // MARK: - Enqueue

    /// During a system-layer scrub only immediate pictures are taken, not timed playback frames.
    private func canEnqueue(_ frame: VideoFrame, immediately: Bool, composing: Bool = false) -> Bool {
        let accepts = composing || standbyTakesRawFrames
            || (allowsDirectVideo ? (!usesDirectVideo || frame.doviProfile == 0) : compatibilityID != nil && frame.doviProfile == profile)
        return (!isScrubbingPresentation || (isSystemScrub && immediately)) && videoTimebase != nil
            && (!nativeFailed || feedsPictureInPictureStandby) && accepts && allowsNativeFeed
    }

    private func updateInferredNativePresentations() {
        guard !displayLayer.isHidden, metalIsCovered, let videoTimebase else { return }
        let time = CMTimebaseGetTime(videoTimebase).seconds
        pendingNativePresentationTimes.removeAll { presentationTime in
            guard presentationTime <= time else { return false }
            nativeInferredPresentedFrames += 1
            return true
        }
    }

    private func displaySample(_ frame: VideoFrame, immediately: Bool) -> CMSampleBuffer? {
        if frame.isComposedForPictureInPicture {
            return VideoDisplaySample.make(from: frame, duration: duration, immediately: immediately)
        }
        if allowsDirectVideo || standbyTakesRawFrames {
            // The standby sits under Metal, so woven fields are never seen; they keep it playing.
            return VideoDisplaySample.make(
                from: frame, duration: duration, immediately: immediately,
                acceptsFields: feedsPictureInPictureStandby)
        }
        guard let compatibilityID else { return nil }
        return DolbyVisionSample.make(
            from: frame, compatibilityID: compatibilityID, duration: duration, immediately: immediately
        )
    }

    func enqueueNative(_ output: VideoFrame?, source: VideoFrame, immediately: Bool) {
        guard !nativeFailed || feedsPictureInPictureStandby else { return }
        if profile == 7, !standbyTakesRawFrames, source.enhancement == nil,
           DolbyVisionSample.payload(from: source) == nil {
            // Hold the last reconstructed picture across an isolated missing frame; flushing
            // for every miss visibly alternates HDR presentations.
            consecutiveMissingNativeFrames += 1
            if hasNativeFrame && (immediately || consecutiveMissingNativeFrames >= 4) {
                resetNative(removingImage: true)
                nativeFramesMissing = true
                updateFallbackStatus()
            } else if consecutiveMissingNativeFrames >= 4 && !nativeFramesMissing {
                nativeFramesMissing = true
                updateFallbackStatus()
            }
            return
        }
        if output == nil && (source.reconstruction?.failed == true
            || (source.doviProfile == 5 && source.reconstruction == nil)) {
            refuseNative(.reconstructionFailed)
            return
        }
        let renderer = displayLayer.sampleBufferRenderer
        guard !renderer.requiresFlushToResumeDecoding && renderer.status != .failed,
              let output
        else {
            refuseNative()
            return
        }
        guard let sample = displaySample(output, immediately: immediately) else {
            if !feedsPictureInPictureStandby {
                // The system renderer takes only progressive pictures; Metal deinterlaces.
                fallBackToMetal(reason: output.fieldOrder == .progressive ? .systemUnavailable : .interlacedSource)
            }
            return
        }
        consecutiveMissingNativeFrames = 0
        let generation = generation
        nativeHasContent = true
        renderer.enqueue(sample)
        if feedsPictureInPictureStandby { standbyHasFrame = true }
        guard self.generation == generation else { return }
        guard renderer.status != .failed else {
            refuseNative()
            return
        }
        updateInferredNativePresentations()
        onNativeSample?(output.pixelBuffer, source.presentationTime)
        nativeSubmittedFrames += 1
        pendingNativePresentationTimes.append(immediately ? -.infinity : source.sourcePresentationTime)
        nativeFrameIsReconstructedFEL = profile == 7 && output.reconstructedSignal
        nativeFrameIsReconstructedP5 = profile == 5 && output.reconstructedSignal
        if immediately {
            if isSystemScrub { metal.noteSystemScrubSubmission(source.presentationTime) }
            nativePictures.removeAll()
            heldNativePicture = source
        } else if let videoTimebase {
            let time = CMTimebaseGetTime(videoTimebase).seconds
            if let current = nativePictures.lastIndex(where: { $0.sourcePresentationTime <= time }) {
                nativePictures.removeFirst(current)
                heldNativePicture = nil
            }
        }
        nativePictures.append(source)
        if !hasNativeFrame {
            logger.info("Queued first system Dolby Vision sample for source profile \(self.profile ?? 0)")
            hasNativeFrame = true
            updateVisibility()
        }
    }
}
