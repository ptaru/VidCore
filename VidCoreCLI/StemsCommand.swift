@preconcurrency import AVFoundation
import Foundation
import MediaCore
import VidCoreEngine

enum StemsCommand {
    static let usage = """
        vidcore-cli stems <file> -o <folder> [options]

        Separates the audio into stems with a separation model (a Core ML model with a .stems.json
        manifest) and writes one 32-bit float WAV per stem, named after it. The residual stem (for
        example instrumental) is the mix less the separated stems.

          -o, --output <folder>      Where the stem files go (created if missing).
          --model <name|path>        A model in the Models folder by name, or a .mlpackage /
                                     .mlmodelc path with its manifest beside it. Default: the only model.
          --compute-units <units>    automatic, neural-engine, gpu or cpu. Default: automatic.
          --audio-stream <n>         Audio stream index. Default: the file's default audio stream.
          --start <seconds>          Start here. Default 0.
          --duration <seconds>       Separate this much. Default: to the end.
          --json                     Print a JSON summary.
        """

    static let flags: Set<String> = ["json"]

    struct Summary: Encodable {
        var model: String
        var computeUnits: String
        var realtimeFactor: Double?
        var seconds: Double
        var stems: [String: String]
    }

    static func run(_ arguments: inout Arguments) async throws -> Int32 {
        let json = arguments.flag("json")
        guard let output = try arguments.value("output", "o") else { throw UsageError("stems needs -o <folder>.") }
        let modelArgument = try arguments.value("model")
        let units: StemComputePreference = try arguments.value("compute-units", as: { value in
            switch value {
            case "automatic", "auto": .automatic
            case "neural-engine", "ane", "neuralEngine": .neuralEngine
            case "gpu": .gpu
            case "cpu": .cpu
            default: nil
            }
        }, expected: "automatic, neural-engine, gpu or cpu") ?? .automatic
        let streamArgument = try arguments.value("audio-stream", as: { Int($0) }, expected: "a stream index")
        let start = try arguments.value("start", as: { Double($0).flatMap { $0 >= 0 ? $0 : nil } }, expected: "seconds") ?? 0
        let length = try arguments.value("duration", as: { Double($0).flatMap { $0 > 0 ? $0 : nil } }, expected: "seconds")
        try arguments.finish()
        guard arguments.positional.count == 1 else { throw UsageError("stems takes one file.") }
        let url = URL(fileURLWithPath: arguments.positional[0]).standardizedFileURL
        let folder = URL(fileURLWithPath: output, isDirectory: true).standardizedFileURL

        let model = try resolveModel(modelArgument)
        guard let manifest = model.manifest else { throw CLIError.failed(model.problem ?? "The model has no manifest.") }
        let stream: Int
        if let streamArgument {
            stream = streamArgument
        } else {
            let decoder = try MediaDecoder(url: url, videoStreamIndex: -1, hardware: nil)
            defer { decoder.close() }
            let index = Int(await decoder.selectedAudioStreamIndex())
            guard index >= 0 else { throw CLIError.failed("The file has no audio.") }
            stream = index
        }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let separator = try StemSeparator(model: model, url: url, audioStreamIndex: stream, preference: units)
        var files: [String: AVAudioFile] = [:]
        let names = manifest.stemNames
        let began = ContinuousClock.now
        let result = try await separator.separateFile(from: start, to: length.map { start + $0 }) {
            format, residualChannels, _, mix, stems in
            let frames = mix.first?.count ?? 0
            guard frames > 0 else { return }
            for name in names {
                let file = try files[name] ?? makeFile(folder.appendingPathComponent("\(name).wav"), format: format)
                files[name] = file
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames))
                else { continue }
                buffer.frameLength = AVAudioFrameCount(frames)
                for channel in 0..<Int(format.channelCount) {
                    let out = buffer.floatChannelData![channel]
                    if name == manifest.residual {
                        // Mix less every separated stem; channels no stem covers are all residual.
                        for i in 0..<frames {
                            var value = mix[channel][i]
                            if !residualChannels.contains(channel) {
                                for stem in stems.values { value -= stem[channel]?[i] ?? 0 }
                            }
                            out[i] = value
                        }
                    } else if let samples = stems[name]?[channel] {
                        samples.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: frames) }
                    } else {
                        out.update(repeating: 0, count: frames)
                    }
                }
                try file.write(from: buffer)
            }
        }
        let elapsed = began.duration(to: .now)
        let summary = Summary(
            model: manifest.title, computeUnits: result.computeUnits, realtimeFactor: result.realtimeFactor,
            seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18,
            stems: Dictionary(uniqueKeysWithValues: names.map { ($0, folder.appendingPathComponent("\($0).wav").path) }))
        if json {
            try printJSON(summary)
        } else {
            let speed = summary.realtimeFactor.map { String(format: "%.1f× real time", $0) } ?? "unknown speed"
            print("\(summary.model) on \(summary.computeUnits), \(speed), \(String(format: "%.1f", summary.seconds)) s")
            for name in names { print("  \(name): \(summary.stems[name] ?? "")") }
        }
        return 0
    }

    private static func makeFile(_ url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        var settings = format.settings
        settings[AVFormatIDKey] = kAudioFormatLinearPCM
        settings[AVLinearPCMBitDepthKey] = 32
        settings[AVLinearPCMIsFloatKey] = true
        settings[AVLinearPCMIsNonInterleaved] = false
        return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    private static func resolveModel(_ argument: String?) throws -> StemModelInfo {
        if let argument, argument.contains("/") || argument.hasSuffix(".mlpackage") || argument.hasSuffix(".mlmodelc") {
            let url = URL(fileURLWithPath: argument).standardizedFileURL
            let folder = url.deletingLastPathComponent()
            guard let info = StemModelLibrary.availableModels(in: folder).first(where: { $0.url.lastPathComponent == url.lastPathComponent })
            else { throw CLIError.failed("No model at \(argument).") }
            return info
        }
        let models = StemModelLibrary.availableModels()
        if let argument {
            guard let info = models.first(where: { $0.name == argument || $0.displayName == argument }) else {
                throw CLIError.failed("No model named \(argument) in \(StemModelLibrary.directory.path).")
            }
            return info
        }
        let usable = models.filter(\.isUsable)
        guard usable.count == 1 else {
            throw CLIError.failed(usable.isEmpty
                ? "No separation models in \(StemModelLibrary.directory.path). Pass --model <path>."
                : "Several separation models; pick one with --model.")
        }
        return usable[0]
    }
}
