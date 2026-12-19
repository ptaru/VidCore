import CoreGraphics
import Foundation
import Observation

@Observable
@MainActor
public final class MediaPlayer: Sendable {
    // MARK: - Public State

    public internal(set) var state: PlaybackState = .idle {
        didSet {
            if state != .paused { surfaceHistory = nil }
        }
    }

    /// Current playback time in seconds
    public internal(set) var currentTime: Double = 0

    /// Total duration in seconds
    public internal(set) var duration: Double = 0

    public internal(set) var videoInfo: VideoInfo?
    public var chapters: [MediaChapter] = []
    /// The trimmed span playback is confined to; nil plays the whole file. Seeks clamp to it,
    /// forward playback finishes at its end and reverse playback stops at its start.
    public private(set) var editRange: ClosedRange<Double>?
    /// Wraps playback at the ends of `playbackRange`, trimmed or not.
    public var isLooping = false

    /// Not the source of truth for what is on screen.
    public internal(set) var currentFrame: VideoFrame? {
        didSet {
            let hasFrame = currentFrame != nil
            if hasCurrentFrame != hasFrame {
                hasCurrentFrame = hasFrame
            }
        }
    }

    // Commands only need frame availability. Observing the frame itself would rebuild
    // the menu during frame-by-frame presentation.
    public private(set) var hasCurrentFrame = false

    public internal(set) var currentSubtitle: SubtitleFrame?
    public internal(set) var currentSecondarySubtitle: SubtitleFrame?

    public var subtitleAppearance = SubtitleAppearance() {
        didSet { if oldValue != subtitleAppearance { refreshSubtitles() } }
    }
    public var secondarySubtitleAppearance = SubtitleAppearance(position: 1) {
        didSet { if oldValue != secondarySubtitleAppearance { refreshSubtitles() } }
    }

    var externalSubtitleTracks: [ExternalSubtitleTrack] = []
    /// Progress of subtitles being generated from speech; nil when none are.
    public internal(set) var speechSubtitleProgress: SpeechSubtitleProgress?
    /// Why the last subtitle generation stopped early.
    public internal(set) var speechSubtitleError: String?
    @ObservationIgnored var speechSubtitleTask: Task<Void, Never>?
    /// Select the generated track when it next appears (generation was just started).
    @ObservationIgnored var selectsGeneratedSubtitles = false
    var externalAudioTracks: [ExternalAudioTrack] = []
    @ObservationIgnored var externalAudioResyncTask: Task<Void, Never>?
    public var isLoadingExternalSubtitles = false
    public var selectedSecondarySubtitleTrackIndex = -1

    public internal(set) var hasAudio: Bool = false

    public internal(set) var debugStats = PlayerDebugStats()
    /// Stage timings of the last discrete seek that completed.
    public internal(set) var lastSeekTiming: SeekTiming?
    /// Set while picture processing drops frames at normal speed, so the UI can say so.
    public internal(set) var processingLag: ProcessingLag?
    @ObservationIgnored var processingLoadMonitor = ProcessingLoadMonitor()

    public var viewSize: CGSize = .zero {
        didSet { if oldValue != viewSize && hasRenderedSubtitles { refreshSubtitles() } }
    }
    public var contentScale: CGFloat = 2.0 {
        didSet { if oldValue != contentScale && hasRenderedSubtitles { refreshSubtitles() } }
    }
    public private(set) var sourceURL: URL?
    public var isSelectingWatermarkRegion = false
    /// Non-nil (0...1) while sampling frames and estimating a translucent watermark matte.
    public var watermarkEstimationProgress: Double?
    public var watermarkError: String?
    @ObservationIgnored var watermarkTask: Task<Void, Never>?
    /// Identifies the current estimation: only the task holding it may publish progress
    /// or results, or clear `watermarkTask`.
    @ObservationIgnored var watermarkEstimationID: UUID?
    @ObservationIgnored public var isDebugOverlayVisible: Bool = false

    // MARK: - Volume Control

    /// Playback volume (0.0 to 1.0)
    public var volume: Double = 1.0 {
        didSet {
            let clamped = max(0.0, min(volume, 1.0))
            if volume != clamped {
                volume = clamped
                return
            }
            // Chained so a fast slider drag reaches the worker in order and ends at the
            // latest value, rather than racing unordered tasks.
            let previous = volumeUpdate
            volumeUpdate = Task {
                await previous?.value
                await worker.updateVolume(self.volume)
            }
        }
    }
    @ObservationIgnored private var volumeUpdate: Task<Void, Never>?

    /// Playback rate (0.25 to 3.0 recommended)
    public var playbackRate: Double = 1.0 {
        didSet {
            let clamped = max(0.1, min(playbackRate, 32.0))
            if playbackRate != clamped {
                playbackRate = clamped
                return
            }
            if state == .playing, playbackDirection == .forward {
                let generation = playbackTransitionGeneration
                let previous = playbackTransitionTask
                playbackTransitionTask = Task { [weak self] in
                    await withTaskCancellationHandler {
                        _ = await previous?.result
                    } onCancel: {
                        previous?.cancel()
                    }
                    guard let self, self.playbackTransitionGeneration == generation,
                        state == .playing, playbackDirection == .forward else { return }
                    await playbackClock.setRate(clamped)
                }
                audioOutput.setPlaybackState(isPlaying: true, rate: clamped)
            }
        }
    }

    /// Audio delay in seconds (-10.0 to 10.0). Positive delays audio relative to video.
    public var audioDelay: Double = 0 {
        didSet {
            let clamped = max(-10.0, min(audioDelay, 10.0))
            if audioDelay != clamped {
                audioDelay = clamped
                return
            }
            renderer?.setAudioDelay(clamped)
            refreshSubtitles()
        }
    }

    /// Primary subtitle delay in seconds (-60.0 to 60.0). Positive delays subtitles relative to video.
    public var subtitleDelay: Double = 0 {
        didSet {
            let clamped = max(-60.0, min(subtitleDelay, 60.0))
            if subtitleDelay != clamped {
                subtitleDelay = clamped
                return
            }
            refreshSubtitles()
        }
    }

    public var secondarySubtitleDelay: Double = 0 {
        didSet {
            let clamped = max(-60.0, min(secondarySubtitleDelay, 60.0))
            if secondarySubtitleDelay != clamped {
                secondarySubtitleDelay = clamped
                return
            }
            refreshSubtitles()
        }
    }

    public var geometryOverrides = VideoGeometryOverrides() {
        didSet {
            applyDisplayGeometry()
        }
    }

    public var pictureAdjustments = VideoPictureAdjustments() {
        didSet {
            if pictureAdjustments != oldValue {
                renderer?.setPictureAdjustments(pictureAdjustments)
            }
        }
    }

    public var effectiveDisplayGeometry: VideoDisplayGeometry {
        videoInfo?.displayGeometry(overrides: geometryOverrides) ?? VideoDisplayGeometry()
    }

    /// Normalised width/height multiplier from active black-bar cropping (1.0 when uncropped).
    private(set) var activeCropAspectMultiplier: Double = 1.0

    public var effectiveDisplayAspectRatio: Double {
        let base = effectiveDisplayGeometry.aspectRatio
        guard pictureAdjustments.processing.cropBlackBars,
              geometryOverrides.aspectRatio == .default else { return base }
        return base * activeCropAspectMultiplier
    }

    /// Scale and position of the picture in its view (iOS pinch zoom). Unlike `geometryOverrides.zoom`,
    /// which magnifies inside the fitted picture, this grows the picture into the bars first.
    public var viewFraming = VideoViewFraming.fit {
        didSet { if viewFraming != oldValue { renderer?.setViewFraming(viewFraming) } }
    }

    func applyDisplayGeometry() {
        renderer?.setGeometry(effectiveDisplayGeometry)
        renderer?.setViewFraming(viewFraming)
    }

    /// Captures the presented frame, optionally burning in subtitles.
    public func captureScreenshot(
        includeSubtitles: Bool,
        includeTextSubtitles: Bool = true
    ) async -> CapturedScreenshot? {
        guard let captured = await renderer?.captureCurrentFrame() else { return nil }
        guard includeSubtitles else { return captured }

        let time = currentTime
        let layers = subtitleLayers(at: time)
        let request = SubtitleRenderRequest(
            layers: layers, time: time,
            size: CGSize(width: captured.image.width, height: captured.image.height),
            scale: 1, info: videoInfo)
        let frames = await request.render()
        let subtitles = zip(frames, layers.map(\.appearance)).compactMap { frame, appearance -> (SubtitleFrame, SubtitleAppearance)? in
            guard let frame else { return nil }
            if !includeTextSubtitles, case .text = frame.content { return nil }
            return (frame, appearance)
        }
        return CapturedScreenshot.composite(captured, subtitles: subtitles)
    }

    private var preMuteVolume: Double = 1.0

    public var isMuted: Bool {
        get { volume == 0 }
        set {
            if newValue {
                preMuteVolume = volume > 0 ? volume : 1.0
                volume = 0
            } else {
                volume = preMuteVolume
            }
        }
    }

    public func toggleMute() {
        isMuted.toggle()
    }

    // MARK: - Internal Components

    var audioOutput: AudioRendering
    public var decoder: MediaDecoder?
    public var isSwitchingVideoTrack = false
    public var selectedVideoTrackID: Int?
    public internal(set) var selectedVideoTrackIndex: Int {
        get { videoTracks.firstIndex { $0.id == selectedVideoTrackID } ?? -1 }
        set { selectedVideoTrackID = videoTracks.indices.contains(newValue) ? videoTracks[newValue].id : nil }
    }
    var dolbyVisionEnhancementLayers: [Int: Bool] = [:]
    var hdr10PlusStreams: Set<Int> = []
    /// Whether a decoded picture has carried a Dolby Vision Level 5 active area.
    public internal(set) var hasBlackBarMetadata = false
    var packetQueue: PacketQueue
    var buffers: Buffers
    /// Decoded frames the renderer may queue ahead, resolved per stream from `buffers`.
    var frameQueueCapacity: Int

    var playbackClock: PlaybackClock
    public weak var renderer: (any VideoRendererTarget)?

    var lastVideoPTS: Double = 0
    var lastStatsUpdateTime: TimeInterval = 0

    @ObservationIgnored
    lazy var worker = PlaybackWorker(
        decoder: nil,
        packetQueue: packetQueue,
        renderer: nil,
        audioOutput: audioOutput,
        delegate: self
    )
    public internal(set) var playbackDirection: PlaybackDirection = .forward
    @ObservationIgnored var reversePlaybackTask: Task<Void, Never>?

    var currentSeekTask: Task<Void, Never>?
    /// The clock pause of the latest discrete seek. Each waits for the one before, so a
    /// seek that awaits its own has every earlier pause behind it before it plays.
    var seekClockPause: Task<Void, Never>?
    @ObservationIgnored private var playbackTransitionTask: Task<Void, Never>?
    @ObservationIgnored private var playbackTransitionGeneration: UInt64 = 0
    var isScrubbing: Bool = false
    public var wasPlayingBeforeScrub: Bool = false
    @ObservationIgnored
    lazy var displayLink = DisplayLink { [weak self] in
        guard let self = self else { return }
        Task { @MainActor in
            await self.updateTimeFromClock()
        }
    }

    var subtitles: [Int: [SubtitleFrame]] = [:]
    var lastSubtitleUpdateTime: Double = 0
    @ObservationIgnored var isRebuildingSubtitles = false
    @ObservationIgnored @_spi(Benchmark) public var exactScrubBenchmark = false
    @ObservationIgnored @_spi(Benchmark) public var scrubPreviewSubmitted: ((_ pts: Double, _ progress: Bool) -> Void)?
    @ObservationIgnored @_spi(Benchmark) public internal(set) var scrubReleaseStages: [String: Double] = [:]
    @ObservationIgnored var sliderRequests = ScrubTraversal()
    var scrubTarget: Double?
    @ObservationIgnored var isSliderScrub = true
    @ObservationIgnored var bufferedScrubLastPositionUpdate: ContinuousClock.Instant?
    var scrubUpdates: AsyncStream<Double>.Continuation?
    var frameStepUpdates: AsyncStream<FrameStepDirection>.Continuation?
    var pendingFrameStepDirection: FrameStepDirection?
    @ObservationIgnored var activeScrubSession: MediaDecoder.DecodedScrubSession?
    @ObservationIgnored var surfaceHistory: SurfaceHistory?
    @ObservationIgnored var surfaceScrub: SurfaceScrub?
    /// Decoded pictures around the stepped picture, kept between frame steps. While it
    /// exists the demuxer and decoders are positioned for it, not for forward playback.
    @ObservationIgnored var frameStepBuffer: MediaDecoder.FrameStepBuffer?
    var scrubGeneration: UInt64 = 0
    var seekRequestGeneration: UInt64 = 0
    var scrubPreparationTask: Task<Void, Never>?
    var subtitleRenderTask: Task<Void, Never>?
    @ObservationIgnored var timeUpdateTask: Task<Void, Never>?
    @ObservationIgnored var isUpdatingTime: Bool = false
    var pendingSubtitleRender: SubtitleRenderRequest?

    /// Play requested but still waiting for the first frame to start the clock.
    var pendingPlay: Bool = false
    var presentationEnd: Double?

    // MARK: - Initialisation

    /// Configures the player before `load(url:)`; `buffers` defaults to `.auto`, sizing
    /// queues when the decoder is initialised.
    public init(buffers: Buffers = .auto) {
        self.buffers = buffers

        let packetQueueSize = buffers.packetQueueSize
        self.packetQueue = PacketQueue(maxSize: packetQueueSize)
        self.frameQueueCapacity = buffers.frameBufferSize

        let forceFallback = SystemAudioRenderer.isForceFallbackEnabled
        let audioRenderer = SystemAudioRenderer(
            enabled: SystemAudioRenderer.isSupportedInCurrentProcess && !forceFallback
        )
        if audioRenderer.isEnabled {
            self.audioOutput = audioRenderer
        } else {
            self.audioOutput = AudioEngineRenderer()
        }
        self.playbackClock = PlaybackClock(synchronizer: audioRenderer.synchronizer)
        // Warm the software grain kernel before the first file needs it.
        FFmpegDecoder.prepareSoftwareDecoding(waiting: false)
    }

    /// Creates a player for loading separately; `url` is ignored and buffers resolve at decoder init.
    public convenience init(url _: URL, buffers: Buffers = .auto) {
        self.init(buffers: buffers)
    }

    // MARK: - Public API

    public func setRenderer(_ target: (any VideoRendererTarget)?) async {
        if renderer !== target {
            (renderer as? VideoPresentationTarget)?.endScrubPresentation()
        }
        renderer = target
        if let target {
            target.setClock(playbackClock)
            let usesBaseLayer = videoTracks.indices.contains(selectedVideoTrackIndex)
                && videoTracks[selectedVideoTrackIndex].usesBaseLayer
            target.configure(for: videoInfo, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: usesBaseLayer)
            applyDisplayGeometry()
            target.setAudioDelay(audioDelay)
            target.setPictureAdjustments(pictureAdjustments)
            target.setCropAspectCallback { [weak self] multiplier in
                guard let self,
                      self.state != .seeking,
                      !self.isSwitchingVideoTrack,
                      abs(self.activeCropAspectMultiplier - multiplier) > 0.01 else { return }
                self.activeCropAspectMultiplier = multiplier
            }
            if let currentFrame {
                target.display(currentFrame)
            }
        }
        await worker.updateRenderer(target)
    }

    /// Syncs time updates to the source display's refresh; pass the rendering view so
    /// multi-monitor setups follow the display showing the video.
    public func setDisplayLinkSource(_ source: DisplayLinkSource?) {
        displayLink.setSource(source)
    }

    /// Shared with the FFmpeg interrupt callback during synchronous remote probing.
    @ObservationIgnored private var networkOpen: Progress?
    @ObservationIgnored private(set) var loadGeneration: UInt64 = 0

    private func invalidateLoad() {
        loadGeneration &+= 1
        networkOpen?.cancel()
        networkOpen = nil
        externalAudioResyncTask?.cancel()
        externalAudioResyncTask = nil
    }

    public var canSeek: Bool { decoder?.supportsSeeking == true }

    @concurrent private static func openRemote(_ url: URL, progress: Progress) async throws -> MediaDecoder {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try progress.performAsCurrent(withPendingUnitCount: 1) {
                try MediaDecoder(url: url, videoStreamIndex: -1, nativePlanarPlayback: true)
            }
        } onCancel: {
            progress.cancel()
        }
    }

    /// - Throws: `MediaPlayerError` if the file cannot be loaded.
    public func load(url: URL) async throws {
        try await load(url: url, titleID: nil)
    }

    public func load(
        url: URL, titleID: String?, preservingLastFrame: Bool = false,
        discoverSidecarSubtitles: Bool = true
    ) async throws {
        invalidateLoad()
        let generation = loadGeneration
        func checkLoad() throws {
            guard generation == loadGeneration else { throw CancellationError() }
            try Task.checkCancellation()
        }
        let opening = url.isFileURL ? nil : Progress(totalUnitCount: 1)
        networkOpen = opening
        defer { if networkOpen === opening { networkOpen = nil } }
        // An estimation of another file must not apply its matte to this one.
        if url != sourceURL { cancelWatermarkEstimation() }
        dolbyVisionEnhancementLayers.removeAll()
        hdr10PlusStreams.removeAll()
        hasBlackBarMetadata = false
        hasAudio = false
        clearSubtitleFrames()
        cancelSubtitleGeneration()
        externalSubtitleTracks.removeAll()
        externalAudioTracks.removeAll()
        selectedSubtitleTrackIndex = -1
        selectedSecondarySubtitleTrackIndex = -1
        chapters = []
        audioDelay = 0
        subtitleDelay = 0
        secondarySubtitleDelay = 0
        geometryOverrides = VideoGeometryOverrides()
        pictureAdjustments = pictureAdjustments.resettingControls
        lastSubtitleUpdateTime = -.infinity
        resetEditing()
        if !preservingLastFrame {
            state = .loading
        }

        do {
            let decoder: MediaDecoder
            if let opening {
                decoder = try await Self.openRemote(url, progress: opening)
            } else {
                decoder = try MediaDecoder(url: url, videoStreamIndex: -1, titleID: titleID, nativePlanarPlayback: true)
            }
            // Queue setup can suspend before the player owns this decoder.
            defer { if self.decoder !== decoder { decoder.close() } }
            try checkLoad()
            let resolvedBuffers = buffers.resolved(
                isHardwareAccelerated: decoder.videoInfo.isHardwareAccelerated)
            if packetQueue.maxSize != resolvedBuffers.packetQueueSize {
                await worker.resetQueues()
                try checkLoad()
                packetQueue = PacketQueue(maxSize: resolvedBuffers.packetQueueSize)
                await worker.updatePacketQueue(packetQueue)
            }
            try checkLoad()
            frameQueueCapacity = resolvedBuffers.frameBufferSize

            self.decoder = decoder
            sourceURL = url
            await worker.updateDecoder(decoder)
            try checkLoad()
            await worker.updateRenderer(renderer)
            try checkLoad()
            await worker.updateVolume(volume)
            try checkLoad()

            duration = decoder.videoInfo.duration
            videoInfo = decoder.videoInfo
            selectedVideoTrackIndex = videoTracks.firstIndex {
                $0.streamIndex == decoder.selectedVideoStreamIndex
            } ?? -1
            chapters = decoder.chapters.filter { duration <= 0 || $0.startTime < duration }
            hasAudio = !decoder.videoInfo.audioTracks.isEmpty
            if preservingLastFrame {
                renderer?.switchPresentation(for: decoder.videoInfo, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: false)
            } else {
                renderer?.configure(for: decoder.videoInfo, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: false)
            }
            applyDisplayGeometry()

            if hasAudio {
                let selectedStreamIndex = await decoder.selectedAudioStreamIndex()
                try checkLoad()
                selectedAudioTrackIndex =
                    decoder.videoInfo.audioTracks.firstIndex {
                        $0.streamIndex == selectedStreamIndex
                    } ?? 0
            } else {
                selectedAudioTrackIndex = -1
            }

            if !decoder.videoInfo.subtitleTracks.isEmpty {
                let selectedStreamIndex = await decoder.selectedSubtitleStreamIndex()
                try checkLoad()
                selectedSubtitleTrackIndex =
                    decoder.videoInfo.subtitleTracks.firstIndex {
                        $0.streamIndex == selectedStreamIndex
                    }
                    ?? -1
            } else {
                selectedSubtitleTrackIndex = -1
            }

            if url.isFileURL, discoverSidecarSubtitles {
                await discoverExternalSubtitles(for: decoder)
            }
            try checkLoad()
            updateDisplayLinkFrameRate()
            await refreshDebugStats()
            try checkLoad()

            if decoder.videoInfo.width > 0 && decoder.videoInfo.height > 0 {
                if let firstFrame = try await worker.primeFirstVideoFrame() {
                    try checkLoad()
                    await primeSubtitles(from: decoder)
                    try checkLoad()
                    await renderFrame(firstFrame)
                    try checkLoad()
                    await playbackClock.seek(to: firstFrame.presentationTime)
                }
            } else {
                await playbackClock.seek(to: 0)
            }
            try checkLoad()
            state = .ready
        } catch {
            try checkLoad()

            state = .error(.decoderInitFailed(error.localizedDescription))
            throw MediaPlayerError.decoderInitFailed(error.localizedDescription)
        }
    }

    public var isPlaying: Bool {
        state == .playing
    }

    /// Playing, or in a discrete seek that resumes playing when it lands. Controls show
    /// this, so a skip during playback neither flashes the paused state nor reruns what
    /// pausing triggers; `pause()` during such a seek makes it land paused.
    public var isPlayingOrResuming: Bool {
        state == .playing || (state == .seeking && wasPlayingBeforeScrub)
    }

    public func play() {
        if !isSwitchingVideoTrack, case .error(let failure) = state, failure.isRecoverableBySeeking, decoder != nil {
            // A failed seek or decode leaves the decoder usable (iOS, for example, tears down
            // hardware sessions in the background). Seek again to the shown time, then play.
            Task {
                await performDiscreteSeek(to: currentTime, forceDecode: true)
                if state == .paused { play() }
            }
            return
        }
        guard !isSwitchingVideoTrack,
            state == .ready || state == .paused || state == .finished else { return }
        if playbackDirection == .backward {
            startReversePlayback()
            return
        }
        let clampedRate = max(0.1, min(playbackRate, 32.0))

        if state == .finished, !canSeek {
            // A sequential stream has no seek target. Retire its EOF queues before reopening.
            guard let previous = decoder else { return }
            let generation = loadGeneration
            state = .loading
            enqueuePlaybackTransition { [weak self] transition in
                guard let self, generation == loadGeneration else { return }
                await worker.stop()
                guard generation == loadGeneration else { return }
                await worker.resetQueues()
                guard generation == loadGeneration, playbackTransitionGeneration == transition else { return }
                previous.close()
                decoder = nil
                renderer?.flush()
                do {
                    try await load(url: previous.url, titleID: nil, preservingLastFrame: true)
                } catch {
                    // load publishes its own error or was superseded by close or another load.
                    return
                }
                if state == .ready, playbackTransitionGeneration == transition { play() }
            }
            return
        }

        if state == .finished {
            let initialGeneration = scrubGeneration
            let expectedGeneration = initialGeneration &+ 1
            state = .seeking
            wasPlayingBeforeScrub = false
            Task { [weak self] in
                guard let self, decoder != nil, state == .seeking,
                    scrubGeneration == initialGeneration else { return }
                await seek(to: playbackRange.lowerBound)
                guard decoder != nil, state == .paused,
                    scrubGeneration == expectedGeneration else { return }
                await worker.resume()
                guard decoder != nil, state == .paused,
                    scrubGeneration == expectedGeneration else { return }
                state = .ready
                play()
            }
            return
        }

        if state == .paused, frameStepBuffer != nil {
            // Frame steps left the demuxer where their session needed it.
            // An accurate seek at the stepped picture rebuilds the playback queues.
            frameStepBuffer = nil
            state = .playing
            Task { await performDiscreteSeek(to: currentTime, forceDecode: true) }
            return
        }

        if state == .paused {
            state = .playing
            audioOutput.setPlaybackState(isPlaying: true, rate: clampedRate)

            let primeVideo = (videoInfo?.width ?? 0) > 0 && (videoInfo?.height ?? 0) > 0
            let primeAudio = hasAudio
            enqueuePlaybackTransition { [weak self] generation in
                guard let self, self.playbackTransitionGeneration == generation,
                    state == .playing, playbackDirection == .forward, !isScrubbing else { return }
                // After a seek while paused (including resuming to a saved position),
                // the worker was stopped and audioOutput was flushed; prime before starting
                // the clock so audio buffers are not already late when playback begins.
                let needsPrime = !(await worker.hasActiveTasks)
                await worker.resume()
                guard self.playbackTransitionGeneration == generation,
                    state == .playing, playbackDirection == .forward, !isScrubbing else { return }
                await worker.start(
                    primeVideo: needsPrime && primeVideo,
                    primeAudio: needsPrime && primeAudio
                )
                if needsPrime {
                    await worker.waitForPrime(timeout: .milliseconds(150))
                }
                guard self.playbackTransitionGeneration == generation,
                    state == .playing, playbackDirection == .forward, !isScrubbing, !Task.isCancelled else { return }
                let rate = max(0.1, min(self.playbackRate, 32.0))
                await playbackClock.play(rate: rate)
            }

            startTimeUpdates()
            return
        }

        pendingPlay = false
        state = .playing
        audioOutput.setPlaybackState(isPlaying: true, rate: clampedRate)
        startTimeUpdates()

        let primeVideo = (videoInfo?.width ?? 0) > 0 && (videoInfo?.height ?? 0) > 0
        let primeAudio = hasAudio
        enqueuePlaybackTransition { [weak self] generation in
            guard let self, self.playbackTransitionGeneration == generation,
                state == .playing, playbackDirection == .forward, !isScrubbing else { return }
            await worker.start(primeVideo: primeVideo, primeAudio: primeAudio)
            await worker.waitForPrime(timeout: .milliseconds(150))
            guard self.playbackTransitionGeneration == generation,
                state == .playing, playbackDirection == .forward, !isScrubbing, !Task.isCancelled else { return }
            let rate = max(0.1, min(self.playbackRate, 32.0))
            await playbackClock.play(rate: rate)
        }
    }

    public func pause() {
        if state == .seeking, wasPlayingBeforeScrub {
            // The seek task reads this once its picture is up, and stops there.
            wasPlayingBeforeScrub = false
            return
        }
        guard state == .playing else { return }

        pendingPlay = false
        state = .paused
        if playbackDirection == .backward {
            reversePlaybackTask?.cancel()
            return
        }
        audioOutput.setPlaybackState(isPlaying: false, rate: playbackRate)
        enqueuePlaybackTransition { [weak self] generation in
            guard let self, self.playbackTransitionGeneration == generation, state == .paused else { return }
            await playbackClock.pause()
            guard self.playbackTransitionGeneration == generation, state == .paused else { return }
            await worker.suspend()
            if self.playbackTransitionGeneration == generation, state == .paused {
                prepareSurfaceHistory()
            }
        }
        stopTimeUpdates()
    }

    private func enqueuePlaybackTransition(
        _ body: @escaping @MainActor (UInt64) async -> Void
    ) {
        playbackTransitionGeneration &+= 1
        let generation = playbackTransitionGeneration
        let previous = playbackTransitionTask
        previous?.cancel()
        playbackTransitionTask = Task { [weak self] in
            _ = await previous?.result
            guard let self, self.playbackTransitionGeneration == generation else { return }
            await body(generation)
        }
    }

    func cancelPlaybackTransitions() {
        playbackTransitionGeneration &+= 1
        playbackTransitionTask?.cancel()
        playbackTransitionTask = nil
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: Double) async {
        await performDiscreteSeek(to: seconds)
    }

    /// Confines playback to `range`, or the whole file for nil. A range covering the whole
    /// file is stored as nil. The playhead moves inside the new range if it is outside.
    public func setEditRange(_ range: ClosedRange<Double>?) {
        var range = range
        if let r = range, duration > 0 {
            let lower = max(0, r.lowerBound)
            let upper = min(duration, r.upperBound)
            range = lower < upper && (lower > 0 || upper < duration) ? lower...upper : nil
        }
        guard range != editRange else { return }
        editRange = range
        if let range, !range.contains(currentTime) {
            Task { await seek(to: range.lowerBound) }
        }
    }

    public var playbackRange: ClosedRange<Double> {
        editRange ?? 0...max(0, duration)
    }

    var loopRange: ClosedRange<Double>? {
        isLooping && duration > 0 ? playbackRange : nil
    }

    private func resetEditing() {
        editRange = nil
        isLooping = false
    }

    public func close(preservingLastFrame: Bool = false) async {
        invalidateLoad()
        cancelWatermarkEstimation()
        invalidateSeekRequests()
        reversePlaybackTask?.cancel()
        decoder?.requestDemuxAbort()
        await reversePlaybackTask?.value
        reversePlaybackTask = nil
        playbackDirection = .forward
        _ = await currentSeekTask?.result
        await scrubPreparationTask?.value
        scrubPreparationTask = nil
        currentSeekTask = nil

        if isPlaying {
            pause()
        }

        await audioOutput.flush()

        await stopTasks()
        await playbackClock.pause()
        if preservingLastFrame {
            renderer?.flush()
        } else {
            activeCropAspectMultiplier = 1.0
        renderer?.clear()
        }
        await audioOutput.flush()

        await worker.resetQueues()

        decoder?.close()
        decoder = nil
        await worker.updateDecoder(nil)

        if !preservingLastFrame {
            currentFrame = nil
            videoInfo = nil
        }
        clearSubtitleFrames()
        cancelSubtitleGeneration()
        externalSubtitleTracks.removeAll()
        externalAudioTracks.removeAll()
        selectedSecondarySubtitleTrackIndex = -1
        chapters = []
        audioDelay = 0
        subtitleDelay = 0
        secondarySubtitleDelay = 0
        geometryOverrides = VideoGeometryOverrides()
        pictureAdjustments = pictureAdjustments.resettingControls
        lastSubtitleUpdateTime = -.infinity
        resetEditing()
        duration = 0
        currentTime = 0
        debugStats = PlayerDebugStats()
        selectedVideoTrackIndex = -1
        selectedAudioTrackIndex = -1
        selectedSubtitleTrackIndex = -1
        pendingPlay = false
        lastVideoPTS = 0
        lastStatsUpdateTime = 0
        hasAudio = false

        if !preservingLastFrame {
            state = .idle
        }
    }

    // MARK: - Internal Helpers

    /// Shows a frame immediately, independent of the clock (first frame, seeks, scrubbing).
    func renderFrame(
        _ frame: VideoFrame, playbackTime: Double? = nil, isPreview: Bool = false
    ) async {
        updateDolbyVisionEnhancementLayer(from: frame)
        if !isPreview || isDebugOverlayVisible || currentFrame == nil {
            currentFrame = frame
        }
        currentTime = playbackTime ?? frame.presentationTime
        updateSubtitles(for: currentTime)
        renderer?.display(frame)
        if isDebugOverlayVisible {
            await refreshDebugStats(videoPTS: frame.presentationTime)
        }
    }

    // MARK: - Task Management

    func stopTasks() async {
        await worker.stop()
        presentationEnd = nil

        stopTimeUpdates()
    }

    func startTimeUpdates() {
        guard state == .playing, playbackDirection == .forward else { return }
        isUpdatingTime = true
        syncTimeUpdateMode()
    }

    func syncTimeUpdateMode() {
        guard isUpdatingTime else { return }
        if hasRenderedSubtitles {
            timeUpdateTask?.cancel()
            timeUpdateTask = nil
            displayLink.start()
        } else {
            displayLink.stop()
            if timeUpdateTask == nil {
                timeUpdateTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(100))
                        guard !Task.isCancelled, let self else { break }
                        await self.updateTimeFromClock()
                    }
                }
            }
        }
    }

    func stopTimeUpdates() {
        isUpdatingTime = false
        displayLink.stop()
        timeUpdateTask?.cancel()
        timeUpdateTask = nil
        cancelSubtitleRendering()
    }

    private func updateTimeFromClock() async {
        guard isUpdatingTime else { return }
        let generation = scrubGeneration
        let clockTime = playbackClock.getCurrentTime()
        var time = clockTime

        // Steer clock if audio renderer provides a more accurate PTS (e.g. AudioEngineRenderer fallback)
        if !(audioOutput is SystemAudioRenderer),
            let audioPTS = await audioOutput.currentPlaybackPTS(),
            isUpdatingTime, scrubGeneration == generation
        {
            let drift = abs(audioPTS - clockTime)
            if drift > 0.020 {  // 20ms threshold
                await playbackClock.setTime(audioPTS)
                time = audioPTS
            }
        }

        guard isUpdatingTime, scrubGeneration == generation else { return }
        self.currentTime = time
        self.updateSubtitles(for: time)

        if state == .playing, let range = loopRange {
            let boundary = min(range.upperBound, presentationEnd ?? range.upperBound)
            if time >= boundary, boundary > range.lowerBound {
                // Seeking stops time updates, including the task that called this method.
                Task { [weak self] in
                    guard let self, state == .playing, isUpdatingTime,
                        scrubGeneration == generation, loopRange == range
                    else { return }
                    await seek(to: range.lowerBound)
                }
                return
            }
        } else if state == .playing, let end = editRange?.upperBound, time >= end {
            await finishAtEditEnd(end)
            return
        }
        await finishIfPresentationEnded(at: time)
    }

    private func finishAtEditEnd(_ end: Double) async {
        state = .finished
        presentationEnd = nil
        stopTimeUpdates()
        audioOutput.setPlaybackState(isPlaying: false, rate: playbackRate)
        await playbackClock.pause()
        await playbackClock.setTime(end)
        await worker.suspend()
        currentTime = end
        updateSubtitles(for: end)
    }

    // MARK: - Cleanup

    public nonisolated func cancelAllTasks() {
        cancelLocalTasks()
        Task { @MainActor [weak self] in
            self?.currentSeekTask?.cancel()
            self?.reversePlaybackTask?.cancel()
        }
    }

    private nonisolated func cancelLocalTasks() {
        Task { @MainActor [weak self] in
            self?.stopTimeUpdates()
            await self?.worker.stop()
        }
    }

    private func invalidateSeekRequests() {
        surfaceHistory = nil
        (renderer as? VideoPresentationTarget)?.endScrubPresentation()
        bufferedScrubLastPositionUpdate = nil
        seekRequestGeneration &+= 1
        scrubGeneration &+= 1
        isScrubbing = false
        scrubTarget = nil
        activeScrubSession = nil
        frameStepBuffer = nil
        surfaceScrub = nil
        scrubUpdates?.finish()
        scrubUpdates = nil
        frameStepUpdates?.finish()
        frameStepUpdates = nil
        pendingFrameStepDirection = nil
        currentSeekTask?.cancel()
    }

    /// Synchronous close for use from deinit or when async cannot be awaited.
    public nonisolated func closeSync() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { closeOnMainActor() }
        } else {
            DispatchQueue.main.sync { closeOnMainActor() }
        }
    }

    private func closeOnMainActor() {
        invalidateLoad()
        cancelWatermarkEstimation()
        reversePlaybackTask?.cancel()
        playbackDirection = .forward
        invalidateSeekRequests()
        currentSeekTask = nil
        scrubPreparationTask = nil
        stopTimeUpdates()
        presentationEnd = nil
        if isPlaying { pause() }
        cancelPlaybackTransitions()

        decoder?.close()
        decoder = nil
        activeCropAspectMultiplier = 1.0
        renderer?.clear()
        currentFrame = nil
        clearSubtitleFrames()
        cancelSubtitleGeneration()
        externalSubtitleTracks.removeAll()
        externalAudioTracks.removeAll()
        selectedSecondarySubtitleTrackIndex = -1
        videoInfo = nil
        chapters = []
        audioDelay = 0
        subtitleDelay = 0
        secondarySubtitleDelay = 0
        geometryOverrides = VideoGeometryOverrides()
        pictureAdjustments = pictureAdjustments.resettingControls
        lastSubtitleUpdateTime = -.infinity
        resetEditing()
        duration = 0
        currentTime = 0
        debugStats = PlayerDebugStats()
        selectedVideoTrackIndex = -1
        selectedAudioTrackIndex = -1
        selectedSubtitleTrackIndex = -1
        pendingPlay = false
        lastVideoPTS = 0
        lastStatsUpdateTime = 0
        hasAudio = false
        state = .idle

        let worker = self.worker
        let clock = playbackClock
        let output = audioOutput
        Task {
            await worker.stop()
            await worker.updateDecoder(nil)
            await clock.pause()
            await output.flush()
            await worker.resetQueues()
        }
    }

    // MARK: - Audio Track Selection

    /// -1 if no audio track is selected.
    public internal(set) var selectedAudioTrackIndex: Int = -1

    // MARK: - Subtitle Track Selection

    /// -1 if no subtitle track is selected (subtitles disabled).
    public internal(set) var selectedSubtitleTrackIndex: Int = -1

    isolated deinit {
        stopTimeUpdates()
        watermarkTask?.cancel()
        externalAudioResyncTask?.cancel()
        currentSeekTask?.cancel()
        reversePlaybackTask?.cancel()
        scrubPreparationTask?.cancel()
        playbackTransitionTask?.cancel()
        seekClockPause?.cancel()
        volumeUpdate?.cancel()
        let worker = self.worker
        Task { await worker.stop() }
    }
}
