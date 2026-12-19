import Foundation
import MediaCore
import os

/// Exports a range through VidCore's renderer: encoded with VideoToolbox into MP4, QuickTime
/// or Matroska with copied audio/subtitles, stream-copied, or as animated GIF.
/// Runs playback's renderer, processing and Dolby Vision reconstruction display-free at full speed.
public actor MediaExporter {
    static let logger = Logger(subsystem: "VidCore", category: "Export")
    /// Frames decoded ahead, so neural predictions overlap the draw.
    static let lookahead = 3

    let sourceURL: URL
    /// Where the finished export goes. Nothing is written here until the export has
    /// succeeded; a file already there is replaced only then.
    let outputURL: URL
    let settings: ExportSettings
    /// The file the export writes while it runs: a new file in a staging directory on the
    /// output's volume, which only this export owns.
    private(set) var writeURL: URL
    var pictures = 0
    /// Pictures each processing stage was applied to, by the stage's name.
    private(set) var stagePictures: [String: Int] = [:]
    private(set) var currentStages: [String] = []
    private var isRunning = false
    private var started = ContinuousClock.now

    public init(source: URL, output: URL, settings: ExportSettings) {
        sourceURL = source
        outputURL = output
        writeURL = output
        self.settings = settings
    }

    /// Sequential runs start afresh. Overlapping calls throw `ExportError.alreadyRunning`.
    /// Runs the export to completion; cancellation throws `CancellationError`. Output is staged
    /// and moved over `outputURL` only on success, so failures never touch or leave a partial file.
    @discardableResult
    public func run(progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> ExportOutcome {
        // Actor isolation permits another call while rendering or encoding awaits.
        guard !isRunning else { throw ExportError.alreadyRunning }
        isRunning = true
        defer { isRunning = false }
        pictures = 0
        stagePictures.removeAll()
        currentStages.removeAll()
        // Writing opens the output for writing first, which would truncate the source.
        guard !Self.isSameFile(sourceURL, outputURL) else { throw ExportError.outputIsSource }
        let staging = try Self.makeStagingDirectory(for: outputURL)
        defer { try? FileManager.default.removeItem(at: staging) }
        writeURL = staging.appendingPathComponent(
            "\(UUID().uuidString).\(outputURL.pathExtension.isEmpty ? settings.container.fileExtension : outputURL.pathExtension)")
        started = .now
        do {
            var outcome = try await exportToWriteURL(progress: progress)
            try Task.checkCancellation()
            report(.finishing, fraction: 1, progress: progress)
            try Self.commit(writeURL, to: outputURL)
            outcome.pictures = pictures
            outcome.stagePictures = stagePictures
            return outcome
        } catch {
            throw ExportError.mapped(error)
        }
    }

    func report(_ phase: ExportProgress.Phase, fraction: Double, progress: @Sendable (ExportProgress) -> Void) {
        progress(ExportProgress(
            fraction: fraction, pictures: pictures, phase: phase, stages: currentStages,
            elapsed: (ContinuousClock.now - started) / .seconds(1)))
    }

    func recordPicture(stages: [String]) {
        currentStages = stages
        for stage in stages { stagePictures[stage, default: 0] += 1 }
    }

    private func exportToWriteURL(progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> ExportOutcome {
        report(.preparing("Opening \(sourceURL.lastPathComponent)"), fraction: 0, progress: progress)
        let decoder: MediaDecoder
        do {
            decoder = try MediaDecoder(url: sourceURL, videoStreamIndex: settings.videoStreamIndex ?? -1, hardware: settings.hardware)
        } catch {
            // The demuxer refuses a stream that isn't video; say which track, not why it couldn't open.
            if let requested = settings.videoStreamIndex, !Self.hasVideoStream(requested, in: sourceURL) {
                throw ExportError.videoStreamUnavailable(requested)
            }
            throw error
        }
        defer { decoder.close() }
        // Source properties (size, colour, frame rate, Dolby Vision) come from the exported
        // stream, which must be the one asked for.
        if let requested = settings.videoStreamIndex, decoder.selectedVideoStreamIndex != requested {
            throw ExportError.videoStreamUnavailable(requested)
        }
        let source = Self.source(decoder)
        let problems = settings.problems(for: source) { container, codec in
            guard let muxer = container.muxerName else { return true }
            return FFmpegMuxer.format(muxer, supportsCodecNamed: codec)
        }
        guard problems.isEmpty else { throw ExportError.invalidSettings(problems.map(\.message)) }

        let duration = decoder.videoInfo.duration
        let lower = min(max(settings.range?.lowerBound ?? 0, 0), duration)
        let upper = min(settings.range?.upperBound ?? duration, duration)
        let range = lower...max(lower, upper)
        Self.logger.info("Exporting \(self.sourceURL.lastPathComponent, privacy: .public) \(range.lowerBound)–\(range.upperBound) s as \(self.settings.container.rawValue, privacy: .public)/\(self.settings.videoCodec.rawValue, privacy: .public)")

        var outcome = ExportOutcome()
        let text = settings.container == .gif
            ? [] : try await prepareTextSubtitles(decoder: decoder, range: range, progress: progress)
        let textWriter = text.isEmpty ? nil : ExportTextSubtitleWriter(tracks: text, range: range)
        switch (settings.container, settings.videoCodec) {
        case (.gif, _):
            try await exportGIF(decoder: decoder, source: source, range: range, progress: progress)
        case (_, .copy):
            outcome.startMovedEarlier = try await exportCopy(
                source: source, range: range, text: textWriter, progress: progress)
        default:
            try await exportEncoded(
                decoder: decoder, source: source, range: range, text: textWriter, progress: progress)
        }
        let size = (try? writeURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0 else { throw ExportError.emptyOutput }
        return outcome
    }

    /// New staging directory for `output`, on its volume where possible so commit is a rename, else in the temporary directory.
    static func makeStagingDirectory(for output: URL) throws -> URL {
        let manager = FileManager.default
        for anchor in [output, output.deletingLastPathComponent()] {
            if let directory = try? manager.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: anchor, create: true) {
                return directory
            }
        }
        let directory = manager.temporaryDirectory.appendingPathComponent("VidCoreExport-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Moves `staged` to `output`, atomically replacing an existing file where supported.
    static func commit(_ staged: URL, to output: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: output.path) {
            _ = try manager.replaceItemAt(output, withItemAt: staged, backupItemName: nil, options: [])
        } else {
            try manager.moveItem(at: staged, to: output)
        }
    }

    /// Whether two URLs name one file, through symbolic links, hard links and case.
    static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        let a = a.standardizedFileURL.resolvingSymlinksInPath()
        let b = b.standardizedFileURL.resolvingSymlinksInPath()
        if a == b { return true }
        let key = URLResourceKey.fileResourceIdentifierKey
        guard let idA = (try? a.resourceValues(forKeys: [key]))?.fileResourceIdentifier as? NSObject,
              let idB = (try? b.resourceValues(forKeys: [key]))?.fileResourceIdentifier as? NSObject
        else { return false }
        return idA.isEqual(idB)
    }

    /// Opens `url` off the caller's actor and describes it for export planning; nil if it can't open.
    @concurrent public static func source(of url: URL, videoStreamIndex: Int? = nil) async -> ExportSource? {
        guard let decoder = try? MediaDecoder(url: url, videoStreamIndex: videoStreamIndex ?? -1, hardware: .export),
              videoStreamIndex.map({ $0 == decoder.selectedVideoStreamIndex }) ?? true
        else { return nil }
        defer { decoder.close() }
        return source(decoder)
    }

    private static func hasVideoStream(_ index: Int, in url: URL) -> Bool {
        guard let decoder = try? MediaDecoder(url: url, videoStreamIndex: -1, hardware: .export) else { return false }
        defer { decoder.close() }
        return decoder.videoInfo.videoTracks.contains { $0.streamIndex == index }
    }

    public static func source(_ decoder: MediaDecoder) -> ExportSource {
        let info = decoder.videoInfo
        let embedded = { (url: URL?) in url == nil }
        var source = ExportSource(
            width: info.width, height: info.height, frameRate: info.frameRate, duration: info.duration,
            colorPrimaries: info.colorPrimaries, colorTransfer: info.colorTransfer, colorSpace: info.colorSpace,
            bitDepth: info.bitsPerComponent > 0 ? info.bitsPerComponent : 8,
            doviProfile: info.isDolbyVision ? info.doviProfile : nil,
            doviCompatibilityID: info.isDolbyVision ? info.doviCompatibilityID : nil,
            hasHDR10Plus: info.videoTracks.first { $0.streamIndex == decoder.selectedVideoStreamIndex }?.hasHDR10Plus == true ? true : nil,
            videoStreamIndex: decoder.selectedVideoStreamIndex, videoCodecName: info.codecName)
        source.audio = info.audioTracks.filter { embedded($0.sourceURL) }
            .map { .init(streamIndex: $0.streamIndex, codecName: $0.codecName) }
        source.subtitles = info.subtitleTracks.filter { embedded($0.sourceURL) }
            .map { .init(streamIndex: $0.streamIndex, codecName: $0.codecName, isBitmapSubtitle: $0.isBitmap) }
        source.isInterlaced = info.isInterlaced
        source.chromaLocation = info.chromaLocation
        source.masteringDisplayMaxLuminance = Double(info.masteringDisplayMaxLuminance ?? 0)
        source.masteringDisplayMinLuminance = Double(info.masteringDisplayMinLuminance ?? 0)
        source.maxContentLightLevel = Int(info.maxContentLightLevel ?? 0)
        source.maxFrameAverageLightLevel = Int(info.maxFrameAverageLightLevel ?? 0)
        return source
    }

    // MARK: - Stream Copy

    /// Returns how much earlier than the range the copy starts.
    private func exportCopy(
        source: ExportSource, range: ClosedRange<Double>, text: ExportTextSubtitleWriter?,
        progress: @Sendable (ExportProgress) -> Void
    ) async throws -> Double {
        guard let format = settings.container.muxerName else { return 0 }
        let muxer = try FFmpegMuxer(url: writeURL, formatName: format)
        let streams = [source.videoStreamIndex] + copiedStreams(source)
        let orientation = settings.geometry.orientation.userTransform
        muxer.setCopiedVideoOrientation(
            a: Double(orientation.a), b: Double(orientation.b), c: Double(orientation.c), d: Double(orientation.d))
        do {
            try muxer.addCopiedStreams(
                from: sourceURL, streamIndices: streams.map(NSNumber.init),
                startTime: range.lowerBound, endTime: range.upperBound, alignToKeyframe: true)
            try text?.add(to: muxer, origin: muxer.copyOrigin)
            try muxer.writeHeader()
            let span = max(range.upperBound - muxer.copyOrigin, 0.001)
            var through = 0.0
            while !muxer.copyFinished {
                try Task.checkCancellation()
                through += 2
                try text?.write(through: through, to: muxer)
                try muxer.copyPackets(through: through)
                report(.copying, fraction: min(muxer.copiedTime / span, 1), progress: progress)
                await Task.yield()
            }
            try text?.finish(muxer)
            try muxer.finish()
        } catch {
            muxer.abort()
            throw error
        }
        return max(range.lowerBound - muxer.copyOrigin, 0)
    }

    func copiedStreams(_ source: ExportSource) -> [Int] {
        (ExportSettings.selected(settings.audio, from: source.audio)
            + ExportSettings.selected(settings.subtitles, from: source.subtitles)).map(\.streamIndex)
    }

    func geometry(_ decoder: MediaDecoder) -> VideoDisplayGeometry {
        decoder.videoInfo.displayGeometry(overrides: settings.geometry)
    }

    /// Makes the renderer and readies requested shaders, LUTs and the neural model. Unlike
    /// playback (which draws without them until ready), any failure throws here before a file is written.
    func makeRenderer(
        plan: ExportVideoPlan, decoder: MediaDecoder, progress: @Sendable (ExportProgress) -> Void
    ) async throws -> ExportFrameRenderer {
        let geometry = geometry(decoder)
        let renderer = try ExportFrameRenderer(
            plan: plan, picture: settings.picture, geometry: geometry,
            hints: VideoColorHints(decoder.videoInfo))
        let processor = renderer.engine.processor
        let processing = settings.picture.processing

        let shaders = processing.userShaders
        if !shaders.isEmpty {
            report(.preparing(shaders.count == 1 ? "Compiling \(shaders[0])" : "Compiling \(shaders.count) shaders"),
                   fraction: 0, progress: progress)
            let failures = await processor.userShaders.prepare(named: shaders)
            if let name = shaders.first(where: { failures[$0] != nil }), let reason = failures[name] {
                throw ExportError.shaderUnavailable(name: name, reason: reason)
            }
        }

        // The LUT for the signal the draw sees: SDR, or PQ (Dolby Vision is drawn as PQ).
        let source = Self.source(decoder)
        let lut = source.isPQ || source.doviProfile != nil ? processing.hdrLUT : source.isHDR ? nil : processing.sdrLUT
        if let lut, !lut.isEmpty {
            report(.preparing("Loading \(lut)"), fraction: 0, progress: progress)
            if let reason = await renderer.engine.luts.prepare(named: lut) {
                throw ExportError.lutUnavailable(name: lut, reason: reason)
            }
        }

        if let name = processing.neuralModel {
            let models = processor.neuralModels
            report(.preparing("Loading \(ExportError.displayName(name))"), fraction: 0, progress: progress)
            // A model that fails on the Neural Engine is reloaded for the GPU: the same model.
            guard await models.load(named: name), let model = models.model(named: name) else {
                throw ExportError.neuralModelUnavailable(
                    name: name, reason: models.error(named: name) ?? "It did not load.")
            }
            if let companion = models.companionShaderURL(named: name),
               let reason = await processor.userShaders.prepare(at: companion) {
                throw ExportError.shaderUnavailable(name: companion.lastPathComponent, reason: reason)
            }
            let spec = NeuralModelRunner.spec(for: model)
            let info = decoder.videoInfo
            let swaps = geometry.pixelOrientation?.swapsAxes ?? false
            let decoded = swaps ? (info.height, info.width) : (info.width, info.height)
            if spec.isUpscaler, plan.width <= decoded.0, plan.height <= decoded.1 {
                throw ExportError.neuralModelUnavailable(
                    name: name, reason: "It upscales, but the export is not larger than the source. Choose a larger size.")
            }
        }
        return renderer
    }
}
