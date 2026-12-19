import Foundation

extension MediaExporter {
    /// GIF delays are hundredths of a second and players stretch delays under two, so faster rates can't play as written.
    static let gifFrameRates = 1.0...50.0

    func exportGIF(
        decoder: MediaDecoder, source: ExportSource, range: ClosedRange<Double>,
        progress: @Sendable (ExportProgress) -> Void
    ) async throws {
        let plan = ExportVideoPlan(settings: settings, source: source, geometry: geometry(decoder))
        let renderer = try await makeRenderer(plan: plan, decoder: decoder, progress: progress)
        let quantizer = try ExportFrameRenderer.GIFQuantizer(
            device: renderer.engine.device, library: renderer.engine.library, pixels: plan.width * plan.height)

        guard FileManager.default.createFile(atPath: writeURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: outputURL])
        }
        let file = try FileHandle(forWritingTo: writeURL)
        defer { try? file.close() }
        let writer = try GIFWriter(width: plan.width, height: plan.height, loops: settings.gif.loops) {
            try file.write(contentsOf: $0)
        }

        let rate = min(max(settings.gif.frameRate, Self.gifFrameRates.lowerBound), Self.gifFrameRates.upperBound)
        var sampler = ExportFrameSampler(frameRate: rate)
        let reader = await ExportFrameReader(decoder: decoder, range: range)
        let reconstructor = DolbyVisionReconstructor(offline: true)
        let span = max(range.upperBound - range.lowerBound, 0.001)
        report(.encoding, fraction: 0, progress: progress)
        while let (frame, upcoming) = try await reader.next(lookahead: Self.lookahead) {
            try Task.checkCancellation()
            let end = upcoming.first.map { $0.presentationTime - range.lowerBound } ?? span
            guard let ticks = sampler.ticks(until: end) else { continue }
            let resolved = await reconstructor.picture(for: frame)
            if frame.enhancement != nil, !resolved.reconstructedSignal {
                throw ExportError.processingFailed(
                    time: frame.presentationTime, reason: "Dolby Vision FEL reconstruction failed.")
            }
            let picture = try await renderer.gifPicture(
                resolved, upcoming: upcoming, dithers: settings.gif.dithers,
                quantizer: quantizer, frameIndex: UInt32(truncatingIfNeeded: pictures))
            recordPicture(stages: renderer.lastStages)
            try writer.addFrame(indices: picture.indices, palette: picture.palette, delay: sampler.delay(ticks))
            pictures += 1
            report(.encoding, fraction: min(end / span, 1), progress: progress)
        }
        guard pictures > 0 else { throw ExportError.noVideo }
        report(.finishing, fraction: 1, progress: progress)
        try writer.finish()
    }
}
