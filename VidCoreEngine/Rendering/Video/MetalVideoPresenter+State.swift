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
    /// Shared by `enqueue`, main actor and display-link `draw`; `MetalVideoPresenter.state` guards it all.
    /// No GPU work, waits or callbacks under the lock; re-check `queueGeneration` after awaits.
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
        /// The HDR signal the layer is set up for, to switch between native output and VidCore tone mapping.
        var hdrOutput: HDROutput?
        var drawn: VideoFrame?
        var isScrubbing = false
        var displayGeneration = 0
        /// Bumped only when the picture is cleared; a scrub's newer `display` calls must not stop a presented
        /// drawable from becoming `drawn`.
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

        /// Keeps the current and next queued picture during playback.
        mutating func updatePictureRequests(using reconstructor: DolbyVisionReconstructor) {
            guard !isCovered else { return }
            guard !pictureRequests.isEmpty || current?.reconstruction != nil || queue.first?.reconstruction != nil
            else { return }
            var retained: [ObjectIdentifier: VideoPictureRequest] = [:]
            let candidates = [current, queue.first].compactMap { $0 }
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
        /// Start waiters resolved at the next refresh's presentation time, keeping the link at playback cadence.
        var startWaiters: [UUID: CheckedContinuation<CFTimeInterval?, Never>] = [:]
        /// Start waiters past `startSettleTimeout`, answered on the next refresh regardless of link settling.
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
            current = next
            awaitingReconstruction = nil
            statistics.scheduledFrames += 1
            if countingDrops && !isCovered {
                statistics.droppedFrames += due - 1
            }
            queue.removeFirst(due)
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
            if processing.frameInterpolation, frameRate > 0 {
                let displayRate = adaptiveMaximumFPS.map(Double.init) ?? (1 / max(refreshInterval, 1 / 240))
                let target = min(displayRate.rounded(), 120)
                if target >= frameRate * 1.2 { request.interpolationRate = target }
            }
            return GPUResourceBudget.shared.limit(request)
        }

        /// Whether blending neighbouring frames helps: refresh rate isn't a whole multiple of picture rate,
        /// so frames would be held unevenly.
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
