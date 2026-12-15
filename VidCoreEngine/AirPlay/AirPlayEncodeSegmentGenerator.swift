// Re-encoded HLS video rendition: decode, Metal render, VideoToolbox encode, fragmented MP4 per segment.

import CoreMedia
import Foundation
import MediaCore
import os

/// Not Sendable: owned by one `AirPlayHLSRendition` (see `AirPlaySegmentGenerator`).
final class AirPlayEncodeSegmentGenerator: AirPlaySegmentGenerator {
    enum Failure: LocalizedError {
        case missingExtradata
        var errorDescription: String? { "The AirPlay video encoder produced no codec configuration." }
    }

    private static let logger = Logger(subsystem: "com.player", category: "AirPlayEncode")

    private let decoder: MediaDecoder
    private let renderer: ExportFrameRenderer
    private let encoder: ExportVideoEncoder
    var usesHardwareEncoder: Bool? { encoder.usesHardware }
    private let videoFormat: FFmpegMuxerVideoFormat
    private let source: ExportSource
    private let geometry: VideoDisplayGeometry
    private let rangeOrigin: Double
    private let frameRate: Double
    private let reducesFrameRate: Bool
    /// Splits interlaced frames into one deinterlaced picture per field; nil when drawn one picture each.
    private var deinterlacer: DeinterlaceSequencer?
    /// Source frame rate for frames whose duration the decoder doesn't give.
    private let sourceFrameRate: Double
    /// Every window starts after a seek and holds one picture, for an I-frame playlist.
    private let encodesStills: Bool
    /// With `encodesStills`, the start of the window being encoded, the still's time.
    private var stillTime: Double?

    private var muxer: FFmpegMuxer?
    private var lastIndex: Int?
    /// Decoded frames at or past the end of the last segment, for the next one.
    private var carryVideoFrames: [VideoFrame] = []
    /// Frames on their way from the decoder to the GPU, a segment at a time (see `VideoStage`).
    private var stage = VideoStage()
    private(set) var initSegment: Data?
    private(set) var seekCount = 0
    /// Source time minus encoder time: the encoder sees one continuous timeline across seeks, else rate control
    /// treats a time jump as unspent bit budget and overshoots advertised `BANDWIDTH` many times over.
    private var encoderTimeShift = CMTime.zero
    /// Where the encoder's timeline has reached; nil before the first picture.
    private var encoderTimelineEnd: CMTime?
    /// Set by a seek: the next picture re-anchors `encoderTimeShift`.
    private var reanchorsEncoderTime = true
    let generatesOnDemand = false

    /// Encoder settings shared by renditions and probes, so a probed level matches the stream's.
    static func encoderConfiguration(
        plan: AirPlayEncodeVideoPlan, exportPlan: ExportVideoPlan, videoBitrate: Int,
        configuration: AirPlayStreamConfiguration, source: ExportSource, keyframeInterval: Double
    ) -> ExportVideoEncoder.Configuration {
        .init(
            codec: plan.settings.videoCodec,
            plan: exportPlan,
            quality: 0.78,
            frameRate: plan.frameRate,
            masteringDisplay: exportPlan.color.isHDR ? MediaExporter.masteringDisplay(source) : nil,
            contentLightLevel: exportPlan.color.isHDR ? MediaExporter.contentLightLevel(source) : nil,
            hardware: configuration.hardware,
            realTime: true,
            maxKeyFrameIntervalDuration: keyframeInterval,
            averageBitRate: videoBitrate,
            peakBitRate: AirPlayDeliveryPlanner.encodePeakVideoBitrate(forAverage: videoBitrate)
        )
    }

    /// Sets up the pipeline for `plan` at `videoBitrate`, taking ownership of `decoder`; `keyframeInterval` is the max keyframe gap.
    init(
        plan: AirPlayEncodeVideoPlan, exportPlan: ExportVideoPlan, videoBitrate: Int,
        configuration: AirPlayStreamConfiguration, decoder: MediaDecoder, source: ExportSource,
        geometry: VideoDisplayGeometry, rangeOrigin: Double, keyframeInterval: Double, encodesStills: Bool = false
    ) async throws {
        self.decoder = decoder
        self.source = source
        self.geometry = geometry
        self.rangeOrigin = rangeOrigin
        self.frameRate = plan.frameRate
        self.reducesFrameRate = plan.reducesFrameRate
        self.encodesStills = encodesStills
        self.sourceFrameRate = source.frameRate
        if plan.deinterlacesFields, !encodesStills {
            var sequencer = DeinterlaceSequencer()
            var settings = configuration.picture.deinterlace
            settings.rate = .field
            sequencer.settings = settings
            deinterlacer = sequencer
        }

        let settings = plan.settings
        // No codec fallback: the playlist advertises this one and the client switches variants on failure.
        encoder = try ExportVideoEncoder(Self.encoderConfiguration(
            plan: plan, exportPlan: exportPlan, videoBitrate: videoBitrate, configuration: configuration,
            source: source, keyframeInterval: keyframeInterval))

        renderer = try ExportFrameRenderer(
            plan: exportPlan,
            picture: configuration.picture,
            geometry: geometry,
            hints: VideoColorHints(decoder.videoInfo),
            offline: false
        )
        await Self.prepareProcessing(renderer, picture: configuration.picture, source: source)

        let changesCadence = plan.reducesFrameRate || plan.deinterlacesFields
        videoFormat = FFmpegMuxerVideoFormat.encoded(
            codec: settings.videoCodec == .h264 ? .H264 : .HEVC,
            plan: exportPlan, source: source, frameRate: plan.frameRate,
            rationalFrameDuration: changesCadence ? nil : decoder.rationalFrameDuration)
        Self.logger.info("AirPlay re-encode: \(settings.videoCodec.rawValue), \(exportPlan.width)x\(exportPlan.height)\(encodesStills ? " stills" : "")")
    }

    /// Loads shaders, LUTs and neural models; failures are logged and the stage is skipped.
    private static func prepareProcessing(_ renderer: ExportFrameRenderer, picture: VideoPictureAdjustments, source: ExportSource) async {
        let processing = picture.processing
        if !processing.userShaders.isEmpty {
            let failures = await renderer.engine.processor.userShaders.prepare(named: processing.userShaders)
            for (name, reason) in failures {
                logger.warning("AirPlay user shader \(name, privacy: .public) failed to compile: \(reason, privacy: .public)")
            }
        }
        let lutName = source.isPQ || source.doviProfile != nil
            ? processing.hdrLUT
            : (source.isHDR ? nil : processing.sdrLUT)
        if let lutName, !lutName.isEmpty, let reason = await renderer.engine.luts.prepare(named: lutName) {
            logger.warning("AirPlay LUT \(lutName, privacy: .public) failed to load: \(reason, privacy: .public)")
        }
        if let neuralName = processing.neuralModel,
           !(await renderer.engine.processor.neuralModels.load(named: neuralName)) {
            let reason = renderer.engine.processor.neuralModels.error(named: neuralName) ?? "failed"
            logger.warning("AirPlay neural model \(neuralName, privacy: .public) did not load: \(reason, privacy: .public)")
        }
    }

    /// GPU pictures submitted but not yet encoded; draws share the renderer's canvas in submission order, so one in flight
    /// overlaps the next decode/draw. Each holds a 24 MB 4K 10-bit buffer; deeper measured no faster.
    private static let picturesInFlight = 1
    /// Frames held to restore presentation order (a seek can yield overlapping frames).
    private static let reorderDepth = 4

    private struct PendingPicture {
        let pixels: CVPixelBuffer
        let completion: Task<Bool, Never>
        let presentation: CMTime
        let duration: CMTime
    }

    /// Per-segment video path: frames reordered, deduplicated and thinned on arrival, held one frame for durations,
    /// drawn, and encoded on GPU completion, so only a handful are alive at once.
    private struct VideoStage {
        var reorder: [VideoFrame] = []
        /// The pictures of the last frame passed on, drawn once the next frame is known.
        var held: [VideoFrame] = []
        var pending: [PendingPicture] = []
        var lastEmitted = -Double.infinity
        var lastSlot: Int?
        var needsKeyframe = true
        var rpus: [Int64: Data] = [:]
    }

    func reset() {
        encoder.discardPending()
        lastIndex = nil
        carryVideoFrames.removeAll(keepingCapacity: true)
        stage = VideoStage()
        deinterlacer?.reset()
    }

    func stop() {
        muxer?.abort()
        muxer = nil
        decoder.close()
        carryVideoFrames.removeAll()
        stage = VideoStage()
        lastIndex = nil
    }

    func segment(for window: AirPlaySegmentWindow) async throws -> Data {
        let seekRequired = encodesStills || muxer == nil || lastIndex.map { $0 + 1 != window.index } ?? true
        _ = encoder.takeSamples()
        stage.needsKeyframe = true
        stage.rpus.removeAll(keepingCapacity: true)
        stillTime = encodesStills ? window.start : nil
        try await decodeAndDraw(window, seekRequired: seekRequired)

        try encoder.finish()
        let videoSamples = encoder.takeSamples()
        let rpus = stage.rpus

        if muxer == nil {
            guard let extradata = encoder.extradata else { throw Failure.missingExtradata }
            videoFormat.extradata = extradata
            let newMuxer = try FFmpegMuxer.fragmentedMP4()
            newMuxer.fragmentBaseTimeOffset = window.start - rangeOrigin
            // Dolby Vision is a supplemental codec over the HDR10 base, tagged hvc1.
            newMuxer.tagsDolbyVisionAsHEVC = true
            try newMuxer.addVideoStream(videoFormat)
            try newMuxer.writeHeader()
            let drainedInit = try newMuxer.drainInitSegment()
            if initSegment == nil {
                initSegment = drainedInit
            }
            muxer = newMuxer
        }
        guard let muxer else { throw Failure.missingExtradata }

        let timescale = FFmpegMuxerVideoFormat.encodedTimescale
        for sample in videoSamples {
            let pts = CMTimeConvertScale(
                sample.presentationTime + encoderTimeShift, timescale: timescale, method: .roundHalfAwayFromZero)
            let dts = CMTimeConvertScale(
                sample.decodeTime + encoderTimeShift, timescale: timescale, method: .roundHalfAwayFromZero)
            let dur = CMTimeConvertScale(sample.duration, timescale: timescale, method: .roundHalfAwayFromZero)
            // Pictures without metadata (a failed conversion) go out as their HDR10 base.
            let data = rpus[pts.value].map { DolbyVisionExport.appendingRPU($0, to: sample.data) } ?? sample.data
            try muxer.writeVideoPacket(data, pts: pts.value, dts: dts.value, duration: max(dur.value, 1), keyframe: sample.isKeyframe)
        }
        let fragment = try muxer.flushFragment()
        lastIndex = window.index
        return fragment
    }

    // MARK: - Decode

    /// Decodes to the window's end, drawing/encoding pictures on arrival; later frames carry to the next window.
    private func decodeAndDraw(_ window: AirPlaySegmentWindow, seekRequired: Bool) async throws {
        let dec = decoder
        let segStart = window.start
        let segEnd = window.end
        var videoReachedEnd = false
        var demuxEnded = false

        func accept(_ frame: VideoFrame) async throws {
            // A still window holds one picture; frames the seek handed back after it are dropped.
            if encodesStills, videoReachedEnd { return }
            let pts = frame.presentationTime
            if pts >= segEnd - 1e-6 {
                carryVideoFrames.append(frame)
                videoReachedEnd = true
                return
            }
            if seekRequired, pts < segStart - 0.05 { return }
            try await stageFrame(frame)
            // A still is the window's first picture however late, so late-starting video still yields a first window.
            if encodesStills { videoReachedEnd = true }
        }

        if seekRequired {
            seekCount += 1
            reanchorsEncoderTime = true
            muxer?.abort()
            muxer = nil
            carryVideoFrames.removeAll(keepingCapacity: true)
            stage = VideoStage()
            deinterlacer?.reset()
            let first = try await dec.seek(to: segStart)
            for frame in [first].compactMap({ $0 }) + dec.consumePendingSeekVideoFrames() {
                try await accept(frame)
            }
        } else {
            let carried = carryVideoFrames
            carryVideoFrames.removeAll(keepingCapacity: true)
            for frame in carried {
                try await accept(frame)
            }
        }

        while !videoReachedEnd {
            try Task.checkCancellation()
            if demuxEnded {
                while let frame = await dec.drainVideoFrame() {
                    if frame.presentationTime >= segStart - 0.1 {
                        try await accept(frame)
                    }
                }
                break
            }
            let packets = try await dec.demuxNextPackets(maxCount: 16)
            if packets.isEmpty {
                demuxEnded = true
                await dec.flushMediaDecoder()
                continue
            }
            for packet in packets where packet.isVideo {
                for case .video(let frame) in await dec.decodePacket(packet) {
                    try await accept(frame)
                }
            }
        }

        try await finishStage()
    }

    // MARK: - Draw and encode

    private func stageFrame(_ frame: VideoFrame) async throws {
        let pts = frame.presentationTime
        let position = stage.reorder.firstIndex { $0.presentationTime > pts } ?? stage.reorder.endIndex
        stage.reorder.insert(frame, at: position)
        if stage.reorder.count > Self.reorderDepth {
            try await emit(stage.reorder.removeFirst())
        }
    }

    /// Emits frames in strictly increasing presentation time, thinned by time-based slot when rate is reduced
    /// (so segments agree); draws the previous frame now its duration is known.
    private func emit(_ frame: VideoFrame) async throws {
        let pts = frame.presentationTime
        guard pts > stage.lastEmitted + 1e-5 else { return }
        if reducesFrameRate {
            let slot = Int(((pts - rangeOrigin) * frameRate + 1e-3).rounded(.down))
            guard slot != stage.lastSlot else { return }
            stage.lastSlot = slot
        }
        stage.lastEmitted = pts
        var pictures = [frame]
        if deinterlacer != nil, let sequenced = deinterlacer?.pictures(for: frame, frameRate: sourceFrameRate) {
            pictures = sequenced.pictures
            // The last frame's field pictures interpolate with this frame as their next.
            if let previous = sequenced.previous {
                DeinterlaceSequencer.link(&stage.held, previous: previous, next: frame.pixelBuffer)
            }
        }
        let held = stage.held
        stage.held = pictures
        for (index, picture) in held.enumerated() {
            try await submit(picture, next: index + 1 < held.count ? held[index + 1] : pictures[0])
        }
    }

    private func finishStage() async throws {
        while !stage.reorder.isEmpty {
            try await emit(stage.reorder.removeFirst())
        }
        let held = stage.held
        stage.held = []
        for (index, picture) in held.enumerated() {
            let next = index + 1 < held.count ? held[index + 1] : nil
            try await submit(picture, next: next)
        }
        while !stage.pending.isEmpty {
            try await encodeOldest()
        }
    }

    /// Draws `frame` shown until `next` (or one frame interval), commits GPU work, and encodes the oldest when too many are in flight.
    private func submit(_ frame: VideoFrame, next: VideoFrame?) async throws {
        try Task.checkCancellation()
        let timescale = FFmpegMuxerVideoFormat.encodedTimescale
        let (reconstructed, preCB) = try renderer.reconstruct(frame)
        let rpu = videoFormat.dolbyVisionConfiguration != nil
            ? profile81RPU(for: frame, reconstructed: reconstructed, plan: renderer.plan) : nil
        guard let encoded = try renderer.encode(reconstructed, upcoming: next.map { [$0] } ?? [], into: preCB) else {
            return
        }
        // A still is shown from its window's start, as the I-frame playlist's EXTINF says.
        let relStart = max(0, (stillTime ?? frame.presentationTime) - rangeOrigin)
        // Last picture lasts one frame interval, not to the window's end (the final window spans audio),
        // or stretching it reads as a frame rate change (validator 441010).
        let nextTime = stillTime.map { $0 + 1.0 / frameRate }
            ?? next?.presentationTime ?? (frame.presentationTime + 1.0 / frameRate)
        let nextRel = max(relStart + 1.0 / frameRate, nextTime - rangeOrigin)
        let pts = CMTime(seconds: relStart, preferredTimescale: timescale)
        var duration = max(CMTime(seconds: nextRel - relStart, preferredTimescale: timescale), CMTime(value: 1, timescale: timescale))
        if !duration.isValid { duration = CMTime(seconds: 1.0 / frameRate, preferredTimescale: timescale) }
        if let rpu {
            stage.rpus[CMTimeConvertScale(pts, timescale: timescale, method: .roundHalfAwayFromZero).value] = rpu
        }
        stage.pending.append(PendingPicture(
            pixels: encoded.pixelBuffer, completion: ExportFrameRenderer.committed(encoded.commandBuffer),
            presentation: pts, duration: duration))
        if stage.pending.count > Self.picturesInFlight {
            try await encodeOldest()
        }
    }

    /// Waits for the oldest picture's GPU work, then encodes it; a failed draw is skipped.
    private func encodeOldest() async throws {
        let picture = stage.pending.removeFirst()
        guard await picture.completion.value else { return }
        if reanchorsEncoderTime {
            reanchorsEncoderTime = false
            encoderTimeShift = encoderTimelineEnd.map { picture.presentation - $0 } ?? .zero
        }
        let encoderTime = picture.presentation - encoderTimeShift
        encoderTimelineEnd = encoderTime + picture.duration
        try encoder.encode(
            picture.pixels, presentationTime: encoderTime, duration: picture.duration,
            forceKeyframe: stage.needsKeyframe)
        stage.needsKeyframe = false
    }

    /// Profile 8.1 RPU for a re-encode fitted to the output; nil when metadata can't be converted.
    private func profile81RPU(for frame: VideoFrame, reconstructed: VideoFrame, plan: ExportVideoPlan) -> Data? {
        DolbyVisionSample.profile81RPU(for: frame, reconstructed: reconstructed)
            .flatMap {
                DolbyVisionExport.outputRPU(
                    $0, orientation: geometry.pixelOrientation,
                    sourceSize: SIMD2(source.width, source.height),
                    outputSize: SIMD2(plan.width, plan.height))
            }
    }
}
