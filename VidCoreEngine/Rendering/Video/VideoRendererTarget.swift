import Foundation
import QuartzCore

public protocol VideoPresentationClock: AnyObject, Sendable {
    /// The media time that will be current at `hostTime` (`CACurrentMediaTime()` base),
    /// and the clock's rate.
    func mediaTime(atHostTime hostTime: CFTimeInterval) -> (seconds: Double, rate: Double)
}

public struct VideoRendererStatistics: Sendable {
    public var queuedFrames = 0
    public var queueCapacity = 0
    public var decodedFrames = 0
    /// Software pictures supplied by the direct IOSurface allocator.
    public var directSoftwareFrames = 0
    /// Subset of direct pictures with AV1 grain synthesised on Metal.
    public var metalAV1GrainFrames = 0
    /// Fallback reasons, CPU bytes and pool use for software pictures.
    public var softwareDecode = SoftwareDecodeSummary()
    public var scheduledFrames = 0
    public var felCount = 0
    public var reconstructedFrames = 0
    public var reconstructionFailures = 0
    public var obsoleteReconstructionRequests = 0
    public var reconstructionMetrics = DolbyVisionReconstructionMetrics()
    public var metalSubmittedFrames = 0
    /// Video drawables confirmed presented by Metal.
    public var presentedFrames = 0
    /// Presented frames whose drawable reported no presentation time.
    public var presentedWithoutTimestamp = 0
    public var nativeSubmittedFrames = 0
    public var nativeInferredPresentedFrames = 0
    public var nativeBackpressureSkips = 0
    public var reconstructionMisses = 0
    public var droppedFrames = 0
    /// Presentation time of the picture on screen (last presented Metal drawable or native
    /// frame); nil before the first. Fed frames run ahead by the queue depth.
    public var displayedPresentationTime: Double?
    public var renderMode = ""
    public var displayPeakNits: Float = 0
    /// Scan and deinterlacing state of the last queued frame, for diagnostics.
    public var fieldOrder = VideoFieldOrder.progressive
    public var isInterlaced = false
    public var isSoftTelecine = false
    public var isHardTelecine = false
    public var deinterlaceMode = VideoDeinterlaceMode.automatic
    /// Combed fraction averaged over recently measured frames, if any were.
    public var combingAverage: Float?
    /// Passes of the picture-processing chain, empty when the draw samples the planes directly.
    public var processingChain = ""
    /// VideoToolbox stages applied before queueing (denoise, super resolution, interpolation).
    public var enhancement = ""
    /// GPU time of the last drawn frame's command buffer.
    public var renderGPUMilliseconds = 0.0
    public var passTimings: [VideoPassTiming] = []
    /// Tone-mapping peak from dynamic peak detection.
    public var measuredPeakNits: Float?
    /// Steps adaptive quality has lowered processing by.
    public var processingQualityReduction = 0
    /// Enabled user shaders that did not compile.
    public var failedShaders: [String] = []
    public var neuralModelError: String?
    public var neuralMilliseconds: Double = 0
    /// Render stages that could not be built, as "stage: reason" (see `RenderFallbacks`).
    public var unavailableStages: [String] = []
    /// GPU memory in use against the recommended working set, and the budget's pressure.
    public var gpuMemory = ""
}

/// Presents decoded frames: playback frames in time with a clock, and seek/scrub frames immediately.
public protocol VideoRendererTarget: AnyObject, Sendable {
    /// Prepares the output for a stream (colour, aspect ratio, queue depth); `nil` when no stream is loaded.
    @MainActor func configure(for videoInfo: VideoInfo?, frameQueueCapacity: Int)

    @MainActor func configure(for videoInfo: VideoInfo?, frameQueueCapacity: Int, usesBaseLayer: Bool)

    /// Switches presentation variants while keeping a picture on screen.
    @MainActor func switchPresentation(for videoInfo: VideoInfo, frameQueueCapacity: Int, usesBaseLayer: Bool)

    /// Updates the display geometry (rotation, flip, aspect ratio) without reconfiguring the layer.
    @MainActor func setGeometry(_ geometry: VideoDisplayGeometry)

    /// Applies deinterlacing and picture adjustments to the current and queued frames.
    @MainActor func setPictureAdjustments(_ picture: VideoPictureAdjustments)

    /// Sets the audio delay in seconds (positive shifts video later to match delayed audio).
    @MainActor func setAudioDelay(_ delay: Double)
    @MainActor func setCropAspectCallback(_ callback: (@MainActor @Sendable (Double) -> Void)?)
    @MainActor func setFillsBounds(_ fill: Bool)
    /// Scales and positions the picture in the view; `.fit` letterboxes.
    @MainActor func setViewFraming(_ framing: VideoViewFraming)

    @MainActor func setClock(_ clock: (any VideoPresentationClock)?)

    /// Queues a frame to be shown at its presentation time, waiting while the queue is full.
    @MainActor func enqueueWhenReady(_ frame: VideoFrame) async

    /// Shows a frame on the next refresh regardless of the clock, discarding queued frames.
    @MainActor func display(_ frame: VideoFrame)

    /// Discards queued frames. The displayed image stays on screen.
    @MainActor func flush()

    /// Discards queued frames and blanks the output.
    @MainActor func clear()

    func captureCurrentFrame() async -> CapturedScreenshot?

    /// The frame most recently selected for presentation.
    @MainActor var presentedFrame: VideoFrame? { get }

    /// The display-ready frame to reuse for a live thumbnail.
    @MainActor var thumbnailFrame: VideoFrame? { get }

    @MainActor var statistics: VideoRendererStatistics { get }
}

public extension VideoRendererTarget {
    @MainActor
    func configure(for videoInfo: VideoInfo?, frameQueueCapacity: Int, usesBaseLayer: Bool) {
        configure(for: videoInfo, frameQueueCapacity: frameQueueCapacity)
    }

    @MainActor
    func switchPresentation(for videoInfo: VideoInfo, frameQueueCapacity: Int, usesBaseLayer: Bool) {
        flush()
        configure(for: videoInfo, frameQueueCapacity: frameQueueCapacity, usesBaseLayer: usesBaseLayer)
    }

    @MainActor var presentedFrame: VideoFrame? { nil }
    @MainActor var thumbnailFrame: VideoFrame? { presentedFrame }
    func setGeometry(_ geometry: VideoDisplayGeometry) {}
    func setPictureAdjustments(_ picture: VideoPictureAdjustments) {}
    func setAudioDelay(_ delay: Double) {}
    func setCropAspectCallback(_ callback: (@MainActor @Sendable (Double) -> Void)?) {}
    func setFillsBounds(_ fill: Bool) {}
    func setViewFraming(_ framing: VideoViewFraming) {}
    func captureCurrentFrame() async -> CapturedScreenshot? { nil }
}
