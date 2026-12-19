import CoreMedia
import CoreVideo
import Foundation
import MediaCore
@preconcurrency import Metal
import os

extension MediaExporter {
    private struct MuxState {
        let muxer: FFmpegMuxer
        let format: FFmpegMuxerVideoFormat
        var headerWritten = false
        /// RPUs for pictures submitted but not yet written, by presentation timestamp.
        var rpus: [Int64: Data] = [:]
        /// VideoToolbox's decode times are PTS in decode order, so a reordered picture's can
        /// pass its PTS; they are moved this far earlier, past the deepest reordering used.
        let decodeShift: CMTime
        /// Generated or recognised subtitles, written alongside the video.
        var text: ExportTextSubtitleWriter?
        /// Source time of output zero.
        var origin = 0.0
    }

    /// Where an encoded export's time goes, logged on finish; per-stage wait times overlap.
    private struct StageTimes {
        let clock = ContinuousClock()
        let started = ContinuousClock.now
        var decode = Duration.zero
        /// Dolby Vision reconstruction and RPU work, and submitting GPU work.
        var submit = Duration.zero
        var gpu = Duration.zero
        /// Handing pictures to VideoToolbox, including its back-pressure.
        var encode = Duration.zero
        /// Writing packets, copied streams included.
        var mux = Duration.zero

        mutating func add(_ stage: WritableKeyPath<StageTimes, Duration>, since start: ContinuousClock.Instant) {
            self[keyPath: stage] += clock.now - start
        }

        func log(pictures: Int, file: String) {
            func ms(_ d: Duration) -> Int { Int(d / .milliseconds(1)) }
            let wall = clock.now - started
            let fps = Double(pictures) / max(wall / .seconds(1), 0.001)
            MediaExporter.logger.info("""
                Exported \(file, privacy: .public): \(pictures) pictures in \(ms(wall)) ms \
                (\(fps, format: .fixed(precision: 1)) fps); waited decode \(ms(decode)) ms, \
                submit \(ms(submit)) ms, GPU \(ms(gpu)) ms, encode \(ms(encode)) ms, mux \(ms(mux)) ms
                """)
        }
    }

    static let picturesInFlight = 3

    private struct PendingPicture {
        let presentation: CMTime
        let duration: CMTime
        /// Seconds into the range where the picture stops showing.
        let end: Double
        let sourceTime: Double
        var native: Task<Result<VideoFrame, ExportError>, Never>?
        var drawn: CVPixelBuffer?
        var rpu: Data?
        var completion: Task<Bool, Never>?

        init(presentation: CMTime, duration: CMTime, end: Double, sourceTime: Double,
             native: Task<Result<VideoFrame, ExportError>, Never>) {
            self.presentation = presentation
            self.duration = duration
            self.end = end
            self.sourceTime = sourceTime
            self.native = native
        }

        init(presentation: CMTime, duration: CMTime, end: Double, sourceTime: Double,
             drawn: CVPixelBuffer, rpu: Data?, completion: Task<Bool, Never>) {
            self.presentation = presentation
            self.duration = duration
            self.end = end
            self.sourceTime = sourceTime
            self.drawn = drawn
            self.rpu = rpu
            self.completion = completion
        }

        func result() async throws -> (CVPixelBuffer, Data?) {
            if let native {
                let frame = try await native.value.get()
                guard let rpu = frame.nativeRPU else {
                    throw ExportError.missingDolbyVisionMetadata(time: sourceTime)
                }
                return (frame.pixelBuffer, rpu)
            }
            guard let drawn, await completion?.value == true else { throw ExportError.renderFailed(time: sourceTime) }
            return (drawn, rpu)
        }

        func cancel() {
            native?.cancel()
        }
    }

    func exportEncoded(
        decoder: MediaDecoder, source: ExportSource, range: ClosedRange<Double>, text: ExportTextSubtitleWriter?,
        progress: @Sendable (ExportProgress) -> Void
    ) async throws {
        guard let formatName = settings.container.muxerName else { return }
        let plan = ExportVideoPlan(settings: settings, source: source, geometry: geometry(decoder))
        let renderer = try await makeRenderer(plan: plan, decoder: decoder, progress: progress)
        let frameRate = source.frameRate.isFinite && source.frameRate > 0 ? source.frameRate : 24
        let encoder = try ExportVideoEncoder(.init(
            codec: settings.videoCodec, plan: plan, quality: settings.quality, frameRate: frameRate,
            masteringDisplay: Self.masteringDisplay(source), contentLightLevel: Self.contentLightLevel(source),
            hardware: settings.hardware))

        let muxer = try FFmpegMuxer(url: writeURL, formatName: formatName)
        var state = MuxState(muxer: muxer, format: videoFormat(plan: plan, source: source, decoder: decoder),
            decodeShift: CMTime(
                seconds: 4 / frameRate, preferredTimescale: FFmpegMuxerVideoFormat.encodedTimescale),
            text: text, origin: range.lowerBound)
        do {
            let copied = copiedStreams(source)
            if !copied.isEmpty {
                try muxer.addCopiedStreams(
                    from: sourceURL, streamIndices: copied.map(NSNumber.init),
                    startTime: range.lowerBound, endTime: range.upperBound, alignToKeyframe: false)
            }

            let reader = await ExportFrameReader(decoder: decoder, range: range)
            let geometry = geometry(decoder)
            let orientation = geometry.pixelOrientation ?? VideoPixelOrientation(inverse: SIMD4(1, 0, 0, 1))
            let orientedSize = orientation.swapsAxes ? SIMD2(source.height, source.width) : SIMD2(source.width, source.height)
            // Dolby Vision at the source size skips the draw, whose R'G'B' range would clip
            // saturated highlights the reconstructed YCbCr and RPU carry; other processing uses the draw.
            let presentsLikeSystem = source.colorSpace != 10
                && settings.rendersDolbyVisionNatively(plan: plan, orientedSize: orientedSize)
            let reconstructor: DolbyVisionReconstructor? = (presentsLikeSystem || settings.picture.processing.neuralModel != nil)
                ? DolbyVisionReconstructor(offline: true) : nil
            let span = max(range.upperBound - range.lowerBound, 0.001)
            var times = StageTimes()
            report(.encoding, fraction: 0, progress: progress)
            // Pictures in flight: reconstruction/draw overlaps later decode and earlier encode; encode in order.
            var pending: [PendingPicture] = []
            defer { pending.forEach { $0.cancel() } }

            var readStart = times.clock.now
            while let (frame, upcoming) = try await reader.next(lookahead: Self.lookahead) {
                times.add(\.decode, since: readStart)
                try Task.checkCancellation()
                let submitStart = times.clock.now
                let (presentation, duration, end) = Self.interval(
                    of: frame.presentationTime, next: upcoming.first?.presentationTime, range: range, frameRate: frameRate)

                if presentsLikeSystem, let reconstructor,
                   !CVBufferHasAttachment(frame.pixelBuffer, ColorDescription.bt2020ConstantLuminanceKey),
                   !settings.picture.deinterlace.applies(to: frame) {
                    // The YCbCr + RPU playback gives the system Dolby Vision layer, never clipped by a draw.
                    let picture = settings.picture
                    let sourceTime = frame.presentationTime
                    pending.append(PendingPicture(
                        presentation: presentation, duration: duration, end: end, sourceTime: sourceTime,
                        native: Task {
                            if let prepared = await DolbyVisionSample.prepare(
                                frame, orientation: orientation, pictureValues: picture.shaderValues,
                                processing: picture.processing, using: reconstructor, request: VideoPictureRequest(),
                                allowBaseLayerFallback: false
                            ) {
                                return .success(prepared)
                            }
                            if let reason = await reconstructor.takeOfflineFailure() {
                                return .failure(.processingFailed(time: sourceTime, reason: reason))
                            }
                            if frame.enhancement != nil {
                                return .failure(.processingFailed(time: sourceTime, reason: "Dolby Vision FEL reconstruction failed."))
                            }
                            return .failure(.missingDolbyVisionMetadata(time: sourceTime))
                        }))
                    recordPicture(stages: Self.nativeDolbyVisionStages(for: picture))
                } else {
                    // Profile 5/FEL pictures resolve to PQ first, as in playback. Without a neural
                    // model, reconstruction shares the renderer's command buffer so it chains
                    // into the draw without a CPU-GPU sync stall.
                    let picture: VideoFrame
                    let preCommandBuffer: MTLCommandBuffer?
                    if let reconstructor {
                        let resolved = await reconstructor.picture(for: frame)
                        if frame.enhancement != nil, !resolved.reconstructedSignal {
                            throw ExportError.processingFailed(
                                time: frame.presentationTime, reason: "Dolby Vision FEL reconstruction failed.")
                        }
                        picture = resolved
                        preCommandBuffer = nil
                    } else {
                        (picture, preCommandBuffer) = try renderer.reconstruct(frame)
                    }
                    var rpu: Data?
                    if plan.color == .dolbyVision {
                        guard let output = DolbyVisionSample.profile81RPU(
                            for: frame, reconstructed: picture, allowBaseLayerFallback: false
                        )
                            .flatMap({
                                DolbyVisionExport.outputRPU(
                                    $0, orientation: geometry.pixelOrientation,
                                    sourceSize: SIMD2(source.width, source.height),
                                    outputSize: SIMD2(plan.width, plan.height))
                            })
                        else { throw ExportError.missingDolbyVisionMetadata(time: frame.presentationTime) }
                        rpu = output
                    }
                    // Draws share the renderer's canvas; the GPU runs them in submission order.
                    guard let encoded = try renderer.encode(picture, upcoming: upcoming, into: preCommandBuffer) else {
                        throw ExportError.renderFailed(time: frame.presentationTime)
                    }
                    recordPicture(stages: renderer.lastStages)
                    let completion = ExportFrameRenderer.committed(encoded.commandBuffer)
                    pending.append(PendingPicture(
                        presentation: presentation, duration: duration, end: end, sourceTime: frame.presentationTime,
                        drawn: encoded.pixelBuffer, rpu: rpu,
                        completion: completion))
                }
                times.add(\.submit, since: submitStart)
                if pending.count > Self.picturesInFlight {
                    try await encodeOldest(
                        &pending, encoder: encoder, state: &state, times: &times, span: span, progress: progress)
                }
                readStart = times.clock.now
            }
            while !pending.isEmpty {
                try await encodeOldest(
                    &pending, encoder: encoder, state: &state, times: &times, span: span, progress: progress)
            }
            guard pictures > 0 else { throw ExportError.noVideo }
            report(.finishing, fraction: 1, progress: progress)
            let finishStart = times.clock.now
            try encoder.finish()
            times.add(\.encode, since: finishStart)
            let muxStart = times.clock.now
            try write(encoder.takeSamples(), extradata: encoder.extradata, state: &state)
            guard state.headerWritten else { throw ExportError.encoderProducedNoParameterSets }
            try muxer.copyPackets(through: .infinity)
            try state.text?.finish(muxer)
            try muxer.finish()
            times.add(\.mux, since: muxStart)
            times.log(pictures: pictures, file: outputURL.lastPathComponent)
        } catch {
            muxer.abort()
            throw error
        }
    }

    private static func nativeDolbyVisionStages(for picture: VideoPictureAdjustments) -> [String] {
        var stages: [String] = []
        let processing = picture.processing
        if processing.deblock != .off {
            stages.append("Deblock \(processing.deblock.label)")
        }
        if processing.deband != .off {
            stages.append("Deband \(processing.deband.label)")
        }
        if processing.sharpen != .off {
            stages.append(processing.sharpenMode == .adaptive ? "AdaptiveSharpen" : "Sharpen")
        }
        if stages.isEmpty {
            stages.append("Dolby Vision")
        }
        return stages
    }

    /// Maps a picture shown from `start` until `next` (or source end) into `range`, clipped
    /// and in whole ticks so rounding never accumulates, keeping variable frame rates.
    /// Nominal frame duration fills missing or invalid intervals.
    static func interval(
        of start: Double, next: Double?, range: ClosedRange<Double>, frameRate: Double
    ) -> (presentation: CMTime, duration: CMTime, end: Double) {
        let timescale = FFmpegMuxerVideoFormat.encodedTimescale
        func ticks(_ seconds: Double) -> Int64 { Int64((seconds * Double(timescale)).rounded()) }
        let span = range.upperBound - range.lowerBound
        let from = min(max(start - range.lowerBound, 0), span)
        var to = min((next ?? range.upperBound) - range.lowerBound, span)
        if to <= from { to = min(from + 1 / frameRate, span) }
        let first = ticks(from)
        let last = max(ticks(to), first + 1)
        return (CMTime(value: first, timescale: timescale), CMTime(value: last - first, timescale: timescale), to)
    }

    private func encodeOldest(
        _ pending: inout [PendingPicture], encoder: ExportVideoEncoder, state: inout MuxState,
        times: inout StageTimes, span: Double, progress: @Sendable (ExportProgress) -> Void
    ) async throws {
        let next = pending.removeFirst()
        let gpuStart = times.clock.now
        let (pixels, rpu) = try await next.result()
        times.add(\.gpu, since: gpuStart)
        if let rpu { state.rpus[next.presentation.value] = rpu }
        let encodeStart = times.clock.now
        try encoder.encode(pixels, presentationTime: next.presentation, duration: next.duration)
        times.add(\.encode, since: encodeStart)
        let muxStart = times.clock.now
        try write(encoder.takeSamples(), extradata: encoder.extradata, state: &state)
        times.add(\.mux, since: muxStart)
        pictures += 1
        report(.encoding, fraction: min(next.end / span, 1), progress: progress)
    }

    /// Muxes encoded samples (with RPUs for Dolby Vision) and copied packets up to the same
    /// time; the header goes out with the first sample, which brings the parameter sets.
    private func write(_ samples: [EncodedVideoSample], extradata: Data?, state: inout MuxState) throws {
        guard !samples.isEmpty else { return }
        if !state.headerWritten {
            if settings.videoCodec != .proRes422HQ {
                guard let extradata else { throw ExportError.encoderProducedNoParameterSets }
                state.format.extradata = extradata
            }
            try state.muxer.addVideoStream(state.format)
            try state.text?.add(to: state.muxer, origin: state.origin)
            try state.muxer.writeHeader()
            state.headerWritten = true
        }
        for sample in samples {
            func ticks(_ time: CMTime) -> CMTime {
                CMTimeConvertScale(time, timescale: FFmpegMuxerVideoFormat.encodedTimescale, method: .roundHalfAwayFromZero)
            }
            let pts = ticks(sample.presentationTime)
            let dts = ticks(sample.decodeTime - state.decodeShift)
            var data = sample.data
            if state.format.dolbyVisionConfiguration != nil {
                guard let rpu = state.rpus.removeValue(forKey: pts.value) else {
                    throw ExportError.missingDolbyVisionMetadata(time: pts.seconds)
                }
                data = DolbyVisionExport.appendingRPU(rpu, to: data)
            }
            try autoreleasepool {
                try state.muxer.writeVideoPacket(
                    data, pts: pts.value, dts: dts.value, duration: max(ticks(sample.duration).value, 0),
                    keyframe: sample.isKeyframe)
                try state.text?.write(through: dts.seconds, to: state.muxer)
                try state.muxer.copyPackets(through: dts.seconds)
            }
        }
    }

    private func videoFormat(plan: ExportVideoPlan, source: ExportSource, decoder: MediaDecoder) -> FFmpegMuxerVideoFormat {
        let codec: FFmpegMuxerVideoCodec = switch settings.videoCodec {
        case .h264: .H264
        case .proRes422HQ: .proRes422HQ
        case .hevc, .copy: .HEVC
        }
        return FFmpegMuxerVideoFormat.encoded(
            codec: codec, plan: plan, source: source, frameRate: source.frameRate,
            rationalFrameDuration: decoder.rationalFrameDuration)
    }

    static func masteringDisplay(_ source: ExportSource) -> MasteringDisplayColorVolume? {
        guard source.masteringDisplayMaxLuminance > 0 else { return nil }
        // P3-D65, the usual HDR mastering display; the source's primaries aren't carried through.
        return MasteringDisplayColorVolume(
            red: .init(cieX: 0.680, cieY: 0.320), green: .init(cieX: 0.265, cieY: 0.690),
            blue: .init(cieX: 0.150, cieY: 0.060), whitePoint: .init(cieX: 0.3127, cieY: 0.3290),
            maxLuminanceNits: source.masteringDisplayMaxLuminance,
            minLuminanceNits: source.masteringDisplayMinLuminance)
    }

    static func contentLightLevel(_ source: ExportSource) -> ContentLightLevel? {
        guard source.maxContentLightLevel > 0 else { return nil }
        return ContentLightLevel(
            maxCLL: UInt16(clamping: source.maxContentLightLevel),
            maxFALL: UInt16(clamping: source.maxFrameAverageLightLevel))
    }
}
