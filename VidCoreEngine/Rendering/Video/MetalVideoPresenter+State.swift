#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreVideo
import MediaCore
@preconcurrency import Metal
import OSLog

extension MetalVideoPresenter {
    /// State shared by `enqueue`, the main actor and the display-link thread's `draw`.
    /// `MetalVideoPresenter.state` guards it all so queue, picture, requests and generation
    /// change together; no GPU work, waits or callbacks under it, and re-check `queueGeneration` after awaits.
    struct State {
        var queue: [VideoFrame] = []
        /// Decoded frames the queue holds. Field pictures count half.
        var capacity = Buffers.software.frameBufferSize
        var deinterlacer = DeinterlaceSequencer()
        var codecCanInterlace = true

        var measuresCombing: Bool {
            codecCanInterlace && deinterlacer.settings.mode == .automatic
        }
        var current: VideoFrame?
        /// Whether the last draw blended in the next frame (smooth motion).
        var blended = false
        /// Frames per second VideoToolbox interpolates to, or 0.
        var interpolationRate = 0.0
        var enhancementLabel = ""
        var drawableSize = CGSize.zero
        /// The HDR signal the layer is set up for, so it can switch between native
        /// output and VidCore's own tone mapping.
        var hdrOutput: HDROutput?
        var drawn: VideoFrame?
        var recentFrames: [VideoFrame] = []
        var isScrubbing = false
        var surfaceWindow: SurfaceWindow?
        var turnPicture: (time: Double, until: ContinuousClock.Instant)?
        /// While the system layer presents a surface scrub, receives each picture the display
        /// link chooses for it, on the main actor. Metal stays covered.
        var systemScrubSink: (@MainActor @Sendable (VideoFrame) -> Void)?
        /// The latest chosen picture not yet handed to the sink; only the newest is kept.
        var systemScrubPending: VideoFrame?
        var systemScrubDeliveryScheduled = false
        /// The last picture handed to the system layer, for the turn limit in place of `drawn`.
        var systemScrubShown: Double?
        var scrubNeedsUpdate = false
        var displayGeneration = 0
        /// Bumped only when the picture is cleared, so a scrub's newer `display` calls
        /// don't stop a presented drawable from becoming `drawn`.
        var clearGeneration = 0
        var queueGeneration = 0
        var stillEnhancementGeneration = 0
        var lastDrawnTime = -Double.infinity
        var usesBaseLayer = false
        var pictureRequests: [ObjectIdentifier: VideoPictureRequest] = [:]
        var awaitingReconstruction: VideoPictureRequest?

        mutating func resetPictureRequests() {
            for request in pictureRequests.values { request.cancel() }
            pictureRequests.removeAll()
            awaitingReconstruction = nil
        }

        /// Keeps the current and next queued picture during playback; the surface scrub
        /// window supplies its own directional lookahead.
        mutating func updatePictureRequests(using reconstructor: DolbyVisionReconstructor) {
            guard !isCovered else { return }
            guard !pictureRequests.isEmpty || current?.reconstruction != nil || queue.first?.reconstruction != nil
            else { return }
            var retained: [ObjectIdentifier: VideoPictureRequest] = [:]
            var candidates = [current, queue.first].compactMap { $0 }
            if let surfaceWindow, let current {
                candidates += surfaceWindow.neighbours(of: current.presentationTime)
            }
            for frame in candidates {
                guard let reconstruction = reconstruction(for: frame) else { continue }
                let key = ObjectIdentifier(reconstruction)
                if let request = pictureRequests.removeValue(forKey: key) {
                    retained[key] = request
                } else if retained[key] == nil {
                    let request = VideoPictureRequest()
                    reconstruction.start(frame, using: reconstructor, request: request)
                    retained[key] = request
                }
            }
            for request in pictureRequests.values { request.cancel() }
            pictureRequests = retained
        }

        func reconstruction(for frame: VideoFrame) -> DolbyVisionReconstruction? {
            if usesBaseLayer && frame.doviProfile != 5 { return nil }
            return frame.reconstruction
        }
        var needsRedraw = true
        /// Drawables handed to Core Animation, including covered and idle clears.
        var drawableSubmissions = 0
        /// Another layer shows the video. Frames advance without being drawn.
        var isCovered = false
        /// Runs on the main actor once the first frame drawn after uncovering is on screen.
        var onDrawn: (@MainActor @Sendable () -> Void)?
        var clock: (any VideoPresentationClock)?
        var frameRate = 0.0
        var adaptiveMaximumFPS: Float?
        var spaceWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        /// Clock starts waiting for the next refresh's presentation time, keeping the
        /// display link running at the playback cadence.
        var startWaiters: [UUID: CheckedContinuation<CFTimeInterval?, Never>] = [:]
        /// Start waiters past `startSettleTimeout`, answered by the next refresh even
        /// if the link has not yet settled on the playback cadence.
        var impatientStartWaiters: Set<UUID> = []

        var hints = VideoColorHints()
        var geometry = VideoDisplayGeometry()
        var picture = VideoPictureAdjustments()
        /// Drawable pixels per view point.
        var pointScale = 1.0
        /// Placement of the picture in the drawable, from the view (iOS pinch zoom).
        var framing = VideoViewFraming.fit
        var fillsBounds = false
        var audioDelay: Double = 0
        var isHDR = false
        var isDoViProfile5 = false
        var edrMinNits: Float = 0
        var edrMaxNits: Float = 0
        /// The stream's own HDR10 metadata, restored when peak detection is turned off.
        var masteringMaxNits: Float = 0
        var displayPeakNits = ToneMapping.sdrPeakNits
        var colorSpace: CGColorSpace?

        var refreshInterval: CFTimeInterval = 1.0 / 60
        var lastPresentationTime: CFTimeInterval = 0
        var lastUpdateHostTime: CFTimeInterval = 0
        var isWindowVisible = true
        var lastDisplayLinkRecoveryHostTime: CFTimeInterval = 0

        var statistics = VideoRendererStatistics()
        var renderMode = "Idle"

        /// Inserts in presentation order. Decoders emit in order; this guards the exceptions.
        mutating func insert(_ frame: VideoFrame) {
            var index = queue.endIndex
            while index > queue.startIndex,
                queue[index - 1].presentationTime > frame.presentationTime
            {
                index -= 1
            }
            queue.insert(frame, at: index)
        }

        /// Removes every frame due by `time` and makes the newest of them current.
        mutating func advance(to time: Double, countingDrops: Bool = true) -> Bool {
            var due = 0
            while due < queue.count, queue[due].presentationTime <= time {
                due += 1
            }
            guard due > 0 else { return false }
            let next = queue[due - 1]
            for frame in queue.prefix(due) { remember(frame) }
            current = next
            awaitingReconstruction = nil
            statistics.scheduledFrames += 1
            if countingDrops && !isCovered {
                statistics.droppedFrames += due - 1
            }
            queue.removeFirst(due)
            return true
        }

        func recentFrameLimit(for frame: VideoFrame) -> Int {
            let pixels = CVPixelBufferGetWidth(frame.pixelBuffer) * CVPixelBufferGetHeight(frame.pixelBuffer)
            // Keep enough history behind the native-to-Metal lead to bridge a
            // cold reverse GOP decode when a backward surface drag starts.
            return min(8, max(2, 64_000_000 / max(1, pixels)))
        }

        mutating func trimRecentFrames() {
            guard let sample = recentFrames.last else { return }
            let limit = recentFrameLimit(for: sample)
            if recentFrames.count > limit {
                recentFrames.removeFirst(recentFrames.count - limit)
            }
        }

        mutating func remember(_ frame: VideoFrame) {
            guard recentFrames.last.map({ $0.presentationTime < frame.presentationTime }) ?? true else { return }
            // Bound retained decoder surfaces, including on high-resolution sources.
            let limit = recentFrameLimit(for: frame)
            if recentFrames.count >= limit { recentFrames.removeFirst(recentFrames.count - limit + 1) }
            recentFrames.append(frame)
        }

        /// Queues `current` for the system scrub sink; returns whether the caller must
        /// schedule a delivery (an existing one picks up the newer picture).
        mutating func queueSystemScrubPicture() -> Bool {
            guard systemScrubSink != nil, isCovered, let current else { return false }
            systemScrubPending = current
            guard !systemScrubDeliveryScheduled else { return false }
            systemScrubDeliveryScheduled = true
            return true
        }

        mutating func endSystemScrub() {
            systemScrubSink = nil
            systemScrubPending = nil
            systemScrubShown = nil
        }

        mutating func advanceScrub() -> Bool {
            guard let window = surfaceWindow else { return false }
            let now = ContinuousClock.now
            // Sample for the upcoming refresh, staying within confirmed input.
            let time = window.position(at: now + .seconds(refreshInterval))
            var candidate = window.picture(at: time)
            if let turn = turnPicture, now < turn.until,
                window.backwards ? time > turn.time : time < turn.time {
                candidate = window.picture(at: turn.time) ?? candidate
            } else {
                turnPicture = nil
            }
            guard let picture = candidate, current?.presentationTime != picture.presentationTime else { return false }
            current = picture
            awaitingReconstruction = nil
            statistics.scheduledFrames += 1
            return true
        }

        /// Queued pictures: twice the decoded frames while showing fields, more while interpolating.
        var queueLimit: Int {
            if interpolationRate > 0, frameRate > 0 {
                return capacity * min(5, max(1, Int((interpolationRate / frameRate).rounded(.up))))
            }
            return deinterlacer.producesFields ? capacity * 2 : capacity
        }

        var pictureRate: Double {
            if interpolationRate > 0 { return interpolationRate }
            return deinterlacer.producesFields ? frameRate * 2 : frameRate
        }

        func enhancementRequest(for frame: VideoFrame) -> VideoEnhancementRequest {
            let processing = picture.processing
            var request = VideoEnhancementRequest()
            request.denoise = processing.denoise
            let height = Double(CVPixelBufferGetHeight(frame.pixelBuffer))
            if processing.superResolution, height > 0, drawableSize.height > 0 {
                // The height the picture is drawn at, aspect fit in the drawable.
                let aspect = geometry.aspectRatio.isFinite && geometry.aspectRatio > 0
                    ? geometry.aspectRatio : Double(CVPixelBufferGetWidth(frame.pixelBuffer)) / height
                let drawnHeight = min(drawableSize.height, drawableSize.width / aspect)
                if drawnHeight >= 1.5 * height { request.upscale = 2 }
            }
            if processing.frameInterpolation, surfaceWindow == nil, frameRate > 0 {
                let displayRate = adaptiveMaximumFPS.map(Double.init) ?? (1 / max(refreshInterval, 1 / 240))
                let target = min(displayRate.rounded(), 120)
                if target >= frameRate * 1.2 { request.interpolationRate = target }
            }
            return GPUResourceBudget.shared.limit(request)
        }

        /// Whether blending neighbouring frames helps: the refresh rate isn't a whole
        /// multiple of the picture rate, so frames would otherwise be held unevenly.
        var smoothMotionHelps: Bool {
            guard picture.processing.smoothMotion, GPUResourceBudget.shared.pressure == .normal, pictureRate > 0, refreshInterval > 0 else { return false }
            let ratio = 1 / refreshInterval / pictureRate
            return abs(ratio - ratio.rounded()) > 0.03
        }

        /// Queues the pictures of a decoded frame, linking the previous frame's to it.
        mutating func enqueue(_ frame: VideoFrame) {
            let (pictures, previous) = deinterlacer.pictures(for: frame, frameRate: frameRate)
            if let previous {
                DeinterlaceSequencer.link(&queue, previous: previous, next: frame.pixelBuffer)
                DeinterlaceSequencer.link(&current, previous: previous, next: frame.pixelBuffer)
            }
            for picture in pictures { insert(picture) }
        }

        mutating func resetDeinterlacing() {
            deinterlacer.reset()
        }

        mutating func takeSpaceWaiters() -> [CheckedContinuation<Void, Never>] {
            guard !spaceWaiters.isEmpty, queue.count < queueLimit else { return [] }
            defer { spaceWaiters.removeAll() }
            return Array(spaceWaiters.values)
        }
    }
}
