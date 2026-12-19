import Foundation
import os
import VidCoreEngine

/// `export`: the export sheet's export from flags. Settings start neutral; flags, a
/// processing JSON file or an app processing profile add to them.
enum ExportCommand {
    static let usage = """
        vidcore-cli export <file> -o <output> [options]

        Output
          -o, --output <path>        Where to write. The container follows its extension
                                     (mp4, m4v, mov, mkv, gif) unless --container says otherwise.
          --container <c>            mp4, mov, mkv or gif.
          --codec <c>                hevc (default), h264, prores or copy (no re-encode).
          --dynamic-range <r>        automatic (default), sdr, hdr10 or dolby-vision.
          --quality <0-1>            Encoder quality. Default 0.75.
          --height <px> | --width <px> | --scale <x>
                                     Output size; the displayed aspect ratio is kept.
          --overwrite                Replace an existing output file.

        Range and tracks
          --start <time>, --end <time>
                                     Seconds or [h:]m:s. Copies start at the keyframe before --start.
          --video-stream <n>         The video stream to export (a stream index).
          --audio <all|none|n,n>     Audio streams to copy. Default all.
          --subtitles <all|none|n,n> Subtitle streams to copy. Default none.
          --speech-subtitles <n,n>   Add text subtitles generated from these audio streams' speech
                                     (macOS 26+). Only the exported range is transcribed.
          --recognise-subtitles <n,n>
                                     Add text tracks recognised from these bitmap (PGS, VobSub)
                                     subtitle streams.
          --speech-jobs <n>          Parallel speech recognisers. Default suits this Mac.
          --speech-mix               Transcribe the whole mix, not the centre channel of surround.

        Picture
          --processing <file.json>   Processing settings as JSON (see `vidcore-cli processing-template`).
          --profile <name>           One of the app's processing profiles.
          --neural-model <name>      A neural 2x model, e.g. ArtCNN/ArtCNN_C4F32.mlmodelc.
          --shader <name>            A user shader; repeat for several, in order.
          --upscaler <s>, --downscaler <s>, --chroma-upscaler <s>
          --sharpen <strength>, --deband <strength>, --deblock <strength>, --denoise <strength>
          --dither <mode>, --tone-mapping <mode>, --black-bars <off|mask|crop>
          --sdr-lut <name>, --hdr-lut <name>
          --deinterlace <automatic|off|forced>
          --brightness <-1…1>, --contrast <0…2>, --saturation <0…2>, --gamma <0.5…2>
          --rotate <0|90|180|270>, --flip-horizontal, --flip-vertical
          --crop <ratio>, --aspect <ratio>
                                     ratio16x9, ratio16x10, ratio4x3, ratio235x100, ratio21x9, ratio1x1.

        GIF
          --gif-fps <n>              Default 15. --gif-no-loop, --gif-no-dither.

        Engine
          --software-decode          Decode without VideoToolbox.
          --software-encode          Encode without the hardware encoder.
          --ignore-app-settings      Don't take hardware decoding and encoding choices from the app's Settings.

        Reporting
          --dry-run                  Check the settings and print the plan without exporting.
          --progress <text|json|none>
                                     Progress on standard error (text, the default when it is a
                                     terminal) or as JSON lines on standard output.
          --json                     Print the result as JSON.
        """

    static let flags: Set<String> = [
        "overwrite", "flip-horizontal", "flip-vertical", "gif-no-loop", "gif-no-dither",
        "software-decode", "software-encode", "ignore-app-settings", "dry-run", "json",
    ]

    enum ProgressStyle: String, CaseIterable {
        case text, json, none
    }

    static func run(_ arguments: inout Arguments) async throws -> Int32 {
        guard let outputPath = try arguments.value("o", "output") else { throw UsageError("export needs -o <output>.") }
        let output = URL(fileURLWithPath: outputPath).standardizedFileURL
        let overwrite = arguments.flag("overwrite")
        let dryRun = arguments.flag("dry-run")
        let json = arguments.flag("json")
        let progressStyle = try arguments.choice("progress", ProgressStyle.self)
            ?? (isatty(STDERR_FILENO) != 0 ? .text : .none)
        var settings = try settings(from: &arguments, output: output)
        try arguments.finish()
        guard arguments.positional.count == 1 else { throw UsageError("export takes one source file.") }
        let sourceURL = URL(fileURLWithPath: arguments.positional[0]).standardizedFileURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw CLIError.failed("No file at \(sourceURL.path).")
        }

        // What the export sheet knows after playback, learned from the first pictures.
        guard var source = await MediaExporter.source(of: sourceURL, videoStreamIndex: settings.videoStreamIndex) else {
            throw CLIError.failed("Can't read \(sourceURL.lastPathComponent)"
                + (settings.videoStreamIndex.map { ", or it has no video stream \($0)" } ?? "") + ".")
        }
        let traits = Self.needsPictureInspection(settings: settings, source: source)
            ? try await MediaExporter.inspectPictures(
                of: sourceURL, videoStreamIndex: settings.videoStreamIndex, hardware: settings.hardware)
            : nil
        if let traits { source.hasHDR10Plus = traits.hasHDR10Plus }
        if let range = settings.range {
            let clamped = range.lowerBound...min(range.upperBound, max(range.lowerBound, source.duration))
            settings.range = ExportSettings.effectiveTrimSelection(clamped, duration: source.duration)
        }
        // Unlike window adjustments a copy omits, explicitly requested settings that a copy
        // can't apply make it refuse.
        let problems = settings.problemMessages(for: source)
        settings = settings.effective(range: settings.range)
        let plan = Plan(settings: settings, source: source, output: output, traits: traits)
        if dryRun || !problems.isEmpty {
            if json {
                try printJSON(PlanReport(plan: plan, problems: problems))
            } else {
                print(plan.text, terminator: "")
                for problem in problems { printError("error: \(problem)") }
            }
            return problems.isEmpty ? 0 : ExitCode.invalidSettings
        }
        if FileManager.default.fileExists(atPath: output.path), !overwrite {
            throw CLIError.failed("\(output.path) exists. Pass --overwrite to replace it.")
        }
        if !json, progressStyle != .json { printError(plan.text, terminator: "") }

        let reporter = ProgressReporter(style: progressStyle)
        let exporter = MediaExporter(source: sourceURL, output: output, settings: settings)
        let task = Task { try await exporter.run { reporter.report($0) } }
        let interrupt = Interrupt { task.cancel() }
        defer { interrupt.stop() }
        do {
            let outcome = try await task.value
            reporter.finish()
            if json {
                try printJSON(ResultReport(output: output.path, outcome: outcome))
            } else if progressStyle != .json {
                var summary = "Wrote \(output.path)"
                if outcome.pictures > 0 { summary += " (\(outcome.pictures) pictures)" }
                printError(summary + ".")
                if let note = outcome.note { printError(note) }
            }
            return 0
        } catch is CancellationError {
            reporter.finish()
            printError("Cancelled; nothing was written.")
            return ExitCode.cancelled
        } catch {
            reporter.finish()
            throw CLIError.failed(error.localizedDescription)
        }
    }

    static func needsPictureInspection(settings: ExportSettings, source: ExportSource) -> Bool {
        guard settings.videoCodec != .copy else { return false }
        return source.doviProfile == 7 || (source.colorTransfer == 16 && !source.isDolbyVision)
    }

    // MARK: - Settings

    static func settings(from arguments: inout Arguments, output: URL) throws -> ExportSettings {
        var settings = ExportSettings()
        if let container = try arguments.choice("container", ExportContainer.self) {
            settings.container = container
        } else {
            switch output.pathExtension.lowercased() {
            case "mp4", "m4v": settings.container = .mp4
            case "mov", "qt": settings.container = .mov
            case "mkv": settings.container = .mkv
            case "gif": settings.container = .gif
            default: throw UsageError("Can't tell the container from \"\(output.lastPathComponent)\"; pass --container.")
            }
        }
        if let codec = try arguments.value("codec") {
            settings.videoCodec = switch codec.lowercased() {
            case "copy": .copy
            case "hevc", "h265": .hevc
            case "h264", "avc": .h264
            case "prores", "prores422hq": .proRes422HQ
            default: throw UsageError("--codec is one of hevc, h264, prores, copy; not \"\(codec)\".")
            }
        }
        if let range = try arguments.value("dynamic-range") {
            settings.dynamicRange = switch range.lowercased() {
            case "automatic", "auto", "source": .automatic
            case "sdr": .sdr
            case "hdr10", "pq": .hdr10
            case "dolby-vision", "dolbyvision", "dv": .dolbyVision
            default: throw UsageError("--dynamic-range is one of automatic, sdr, hdr10, dolby-vision; not \"\(range)\".")
            }
        }
        try arguments.set(&settings.quality, "quality", range: 0...1)

        let sizes = try [
            arguments.value("height", as: { Int($0).flatMap { $0 > 0 ? ExportSize.height($0) : nil } }, expected: "pixels"),
            arguments.value("width", as: { Int($0).flatMap { $0 > 0 ? ExportSize.width($0) : nil } }, expected: "pixels"),
            arguments.value("scale", as: { Double($0).flatMap { $0 > 0 ? ExportSize.scale($0) : nil } }, expected: "a factor"),
        ].compactMap { $0 }
        if sizes.count > 1 { throw UsageError("Give one of --height, --width and --scale.") }
        if let size = sizes.first { settings.size = size }

        let start = try arguments.value("start", as: parseTime, expected: "a time")
        let end = try arguments.value("end", as: parseTime, expected: "a time")
        if start != nil || end != nil {
            let lower = start ?? 0, upper = end ?? .greatestFiniteMagnitude
            guard upper > lower else { throw UsageError("--end must be after --start.") }
            settings.range = lower...upper
        }
        settings.videoStreamIndex = try arguments.value("video-stream", as: { Int($0) }, expected: "a stream index")
        if let audio = try arguments.value("audio") { settings.audio = try trackSelection(audio, "audio") }
        if let subtitles = try arguments.value("subtitles") { settings.subtitles = try trackSelection(subtitles, "subtitles") }
        if let speech = try arguments.value("speech-subtitles") {
            settings.textSubtitles += try streamIndices(speech, "speech-subtitles").map { .init(.speech(audioStreamIndex: $0)) }
        }
        if let recognise = try arguments.value("recognise-subtitles") {
            settings.textSubtitles += try streamIndices(recognise, "recognise-subtitles")
                .map { .init(.recognised(subtitleStreamIndex: $0)) }
        }
        if let jobs = try arguments.value("speech-jobs", as: { Int($0) }, expected: "a number of jobs") {
            guard jobs > 0 else { throw UsageError("--speech-jobs must be at least 1.") }
            settings.speech.jobs = jobs
        }
        if arguments.flag("speech-mix") { settings.speech.preferCentreChannel = false }

        // The app's hardware choices unless ignored, overridden by flags.
        let appSettings = arguments.flag("ignore-app-settings") ? nil : AppEnvironment.settings()
        settings.hardware = appSettings.map { .preferences(forExport: true, in: $0) } ?? .export
        if arguments.flag("software-decode") {
            settings.hardware.decodeH264 = false
            settings.hardware.decodeHEVC = false
            settings.hardware.decodeVP9 = false
            settings.hardware.decodeAV1 = false
            settings.hardware.decodeProRes = false
            settings.hardware.decodeMPEG2 = false
        }
        if arguments.flag("software-encode") {
            settings.hardware.encodeH264 = false
            settings.hardware.encodeHEVC = false
            settings.hardware.encodeProRes = false
        }

        settings.picture.processing = try processing(from: &arguments, appSettings: appSettings)
        try pictureControls(from: &arguments, into: &settings.picture)
        try geometry(from: &arguments, into: &settings.geometry)

        if let fps = try arguments.value("gif-fps", as: { Double($0).flatMap { $0 > 0 && $0 <= 50 ? $0 : nil } },
                                         expected: "pictures per second up to 50") {
            settings.gif.frameRate = fps
        }
        if arguments.flag("gif-no-loop") { settings.gif.loops = false }
        if arguments.flag("gif-no-dither") { settings.gif.dithers = false }
        return settings
    }

    private static func processing(
        from arguments: inout Arguments, appSettings: UserDefaults?
    ) throws -> VideoProcessingSettings {
        var processing = VideoProcessingSettings()
        if let path = try arguments.value("processing") {
            let url = URL(fileURLWithPath: path)
            do {
                processing = try JSONDecoder().decode(VideoProcessingSettings.self, from: Data(contentsOf: url))
            } catch {
                throw CLIError.failed("Can't read processing settings from \(path): \(error.localizedDescription)")
            }
        }
        if let name = try arguments.value("profile") {
            let profiles = (appSettings?.data(forKey: "processingProfiles"))
                .flatMap { try? JSONDecoder().decode([VideoProcessingProfile].self, from: $0) } ?? []
            guard let profile = profiles.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                let names = profiles.map(\.name).joined(separator: ", ")
                let known = names.isEmpty ? "." : ". Profiles: " + names + "."
                throw CLIError.failed("The app has no processing profile \"\(name)\"" + known)
            }
            processing = profile.settings
        }
        try arguments.set(&processing.upscaler, "upscaler")
        try arguments.set(&processing.downscaler, "downscaler")
        try arguments.set(&processing.chromaUpscaler, "chroma-upscaler")
        try arguments.set(&processing.sharpen, "sharpen")
        try arguments.set(&processing.deband, "deband")
        try arguments.set(&processing.deblock, "deblock")
        try arguments.set(&processing.denoise, "denoise")
        try arguments.set(&processing.dither, "dither")
        try arguments.set(&processing.toneMapping, "tone-mapping")
        try arguments.set(&processing.blackBars, "black-bars")
        if let lut = try arguments.value("sdr-lut") { processing.sdrLUT = lut.isEmpty ? nil : lut }
        if let lut = try arguments.value("hdr-lut") { processing.hdrLUT = lut.isEmpty ? nil : lut }
        if let model = try arguments.value("neural-model") { processing.neuralModel = model.isEmpty ? nil : model }
        let shaders = try arguments.values("shader")
        if !shaders.isEmpty { processing.userShaders = shaders }
        return processing
    }

    private static func pictureControls(from arguments: inout Arguments, into picture: inout VideoPictureAdjustments) throws {
        try arguments.set(&picture.deinterlace.mode, "deinterlace")
        try arguments.set(&picture.brightness, "brightness", range: -1...1)
        try arguments.set(&picture.contrast, "contrast", range: 0...2)
        try arguments.set(&picture.saturation, "saturation", range: 0...2)
        try arguments.set(&picture.gamma, "gamma", range: 0.5...2)
    }

    private static func geometry(from arguments: inout Arguments, into geometry: inout VideoGeometryOverrides) throws {
        if let degrees = try arguments.value("rotate", as: { Int($0) }, expected: "0, 90, 180 or 270") {
            guard degrees % 90 == 0 else { throw UsageError("--rotate is a multiple of 90.") }
            geometry.rotationQuarterTurns = degrees / 90
        }
        if arguments.flag("flip-horizontal") { geometry.flipHorizontal = true }
        if arguments.flag("flip-vertical") { geometry.flipVertical = true }
        try arguments.set(&geometry.crop, "crop")
        try arguments.set(&geometry.aspectRatio, "aspect")
    }

    private static func streamIndices(_ text: String, _ name: String) throws -> [Int] {
        let indices = text.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !indices.isEmpty, indices.allSatisfy({ $0 != nil }) else {
            throw UsageError("--\(name) takes stream indices like 1,3.")
        }
        return indices.compactMap { $0 }
    }

    private static func trackSelection(_ text: String, _ name: String) throws -> ExportTrackSelection {
        switch text.lowercased() {
        case "all": return .all
        case "none", "": return .none
        default:
            let indices = text.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard !indices.isEmpty, indices.allSatisfy({ $0 != nil }) else {
                throw UsageError("--\(name) is all, none or stream indices like 1,3.")
            }
            return .streams(indices.compactMap { $0 })
        }
    }

    /// Seconds, or `[h:]m:s` with a fractional second.
    static func parseTime(_ text: String) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), let seconds = Double(parts[parts.count - 1]), seconds >= 0 else { return nil }
        if parts.count == 1 { return seconds }
        guard seconds < 60 else { return nil }
        var total = seconds
        var unit = 60.0
        for (offset, part) in parts.dropLast().reversed().enumerated() {
            guard let value = Int(part), value >= 0, offset == parts.count - 2 || value < 60 else { return nil }
            total += Double(value) * unit
            unit *= 60
        }
        return total
    }
}

// MARK: - Plan

extension ExportCommand {
    /// What the export will do, in the export sheet's terms.
    struct Plan {
        let settings: ExportSettings
        let source: ExportSource
        let output: URL
        let traits: PictureTraits?

        var colorName: String {
            switch settings.color(for: source) {
            case .sdr: "SDR"
            case .pq: "HDR10 (PQ)"
            case .hlg: "HLG"
            case .dolbyVision: "Dolby Vision 8.1"
            }
        }

        var text: String {
            var lines = ["Export to \(output.path)"]
            let codec = settings.container == .gif ? "GIF" : settings.videoCodec.label
            lines.append("  \(settings.container.label), \(codec)"
                + (settings.videoCodec == .copy ? "" : ", \(colorName)"))
            if let range = settings.range {
                let end = range.upperBound >= source.duration ? Format.duration(source.duration) : Format.duration(range.upperBound)
                lines.append("  From \(Format.duration(range.lowerBound)) to \(end)")
            }
            if settings.videoCodec != .copy, settings.container != .gif {
                lines.append("  Quality \(settings.quality)")
            }
            let processing = settings.picture.processing
            var stages: [String] = []
            if let model = processing.neuralModel { stages.append("neural \(model)") }
            stages += processing.userShaders.map { "shader \($0)" }
            if let lut = processing.sdrLUT { stages.append("SDR LUT \(lut)") }
            if let lut = processing.hdrLUT { stages.append("HDR LUT \(lut)") }
            if !stages.isEmpty { lines.append("  Processing: \(stages.joined(separator: ", "))") }
            for text in settings.textSubtitles {
                switch text.source {
                case .speech(let index): lines.append("  Subtitles generated from the speech of stream \(index)")
                case .recognised(let index): lines.append("  Subtitles recognised from stream \(index)")
                }
            }
            if settings.videoCodec != .copy, let note = source.reconstructionNote(
                color: settings.color(for: source), hasFullEnhancementLayer: traits?.dolbyVisionFEL) {
                lines.append("  \(note)")
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    struct PlanReport: Encodable {
        var output: String
        var container: String
        var codec: String
        var color: String?
        var range: [Double]?
        var problems: [String]

        init(plan: Plan, problems: [String]) {
            output = plan.output.path
            container = plan.settings.container.rawValue
            codec = plan.settings.videoCodec.rawValue
            color = plan.settings.videoCodec == .copy ? nil : plan.colorName
            range = plan.settings.range.map { [$0.lowerBound, $0.upperBound] }
            self.problems = problems
        }
    }

    struct ResultReport: Encodable {
        var output: String
        var pictures: Int
        var startMovedEarlier: Double
        var stagePictures: [String: Int]
        var note: String?

        init(output: String, outcome: ExportOutcome) {
            self.output = output
            pictures = outcome.pictures
            startMovedEarlier = outcome.startMovedEarlier
            stagePictures = outcome.stagePictures
            note = outcome.note
        }
    }
}

// MARK: - Progress

/// Prints export progress. Called from the exporter's actor; state is guarded by `state`.
final class ProgressReporter: Sendable {
    private struct State {
        var lastPrinted = ContinuousClock.now - .seconds(10)
        var lastPhase: String?
        var lineOpen = false
    }

    private let style: ExportCommand.ProgressStyle
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(style: ExportCommand.ProgressStyle) {
        self.style = style
    }

    func report(_ progress: ExportProgress) {
        let phase: String = switch progress.phase {
        case .preparing(let what): what
        case .copying: "Copying"
        case .encoding: "Encoding"
        case .finishing: "Finishing"
        }
        state.withLock { state in
            let now = ContinuousClock.now
            let phaseChanged = phase != state.lastPhase
            guard phaseChanged || now - state.lastPrinted >= .milliseconds(style == .json ? 500 : 200) else { return }
            state.lastPrinted = now
            state.lastPhase = phase
            switch style {
            case .none:
                return
            case .json:
                let line = ProgressLine(
                    phase: phase, fraction: progress.fraction, pictures: progress.pictures,
                    picturesPerSecond: progress.picturesPerSecond, elapsed: progress.elapsed,
                    remaining: progress.remaining, stages: progress.stages)
                if let data = try? JSONEncoder().encode(line) {
                    FileHandle.standardOutput.write(data + Data("\n".utf8))
                }
            case .text:
                var text = String(format: "%@ %5.1f%%", phase, progress.fraction * 100)
                if progress.pictures > 0 {
                    text += String(format: "  %d pictures, %.1f/s", progress.pictures, progress.picturesPerSecond)
                }
                if let remaining = progress.remaining { text += "  \(Format.duration(remaining).dropLast(4)) left" }
                FileHandle.standardError.write(Data("\r\u{1B}[K\(text)".utf8))
                state.lineOpen = true
            }
        }
    }

    func finish() {
        state.withLock { state in
            if state.lineOpen { FileHandle.standardError.write(Data("\n".utf8)) }
            state.lineOpen = false
        }
    }

    private struct ProgressLine: Encodable {
        var phase: String
        var fraction: Double
        var pictures: Int
        var picturesPerSecond: Double
        var elapsed: Double
        var remaining: Double?
        var stages: [String]
    }
}

/// Runs `handler` on Control-C instead of terminating, until stopped.
final class Interrupt: Sendable {
    private let source: any DispatchSourceSignal

    init(_ handler: @escaping @Sendable () -> Void) {
        signal(SIGINT, SIG_IGN)
        source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler(handler: handler)
        source.resume()
    }

    func stop() {
        source.cancel()
        signal(SIGINT, SIG_DFL)
    }
}
