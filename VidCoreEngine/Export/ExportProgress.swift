import Foundation

public struct ExportProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case preparing(String)
        case copying
        case encoding
        case finishing
    }

    /// 0 to 1 through the exported range.
    public var fraction: Double
    /// Pictures written so far; zero for stream copy.
    public var pictures: Int
    public var phase: Phase = .preparing("Preparing")
    /// The processing stages the latest picture went through, in order.
    public var stages: [String] = []
    /// Seconds since the export started.
    public var elapsed: Double = 0

    public init(
        fraction: Double,
        pictures: Int,
        phase: Phase = .preparing("Preparing"),
        stages: [String] = [],
        elapsed: Double = 0
    ) {
        self.fraction = fraction
        self.pictures = pictures
        self.phase = phase
        self.stages = stages
        self.elapsed = elapsed
    }

    /// Seconds left at the rate so far; nil until there is a rate to go by.
    public var remaining: Double? {
        guard phase == .encoding || phase == .copying, fraction > 0.02, elapsed > 2 else { return nil }
        return elapsed * (1 - fraction) / fraction
    }

    public var picturesPerSecond: Double {
        pictures > 0 && elapsed > 0 ? Double(pictures) / elapsed : 0
    }
}

public struct ExportOutcome: Sendable, Equatable {
    /// How much earlier than asked a stream copy starts, at the keyframe before the range.
    public var startMovedEarlier: Double = 0
    /// Pictures written; zero for stream copy.
    public var pictures = 0
    /// How many pictures each processing stage was applied to, by the stage's name as the
    /// processing chain labels it (a shader's name, a neural model's file name).
    public var stagePictures: [String: Int] = [:]
}

public enum ExportError: LocalizedError, Equatable {
    case invalidSettings([String])
    case alreadyRunning
    case outputIsSource
    case emptyOutput
    case noVideo
    case videoStreamUnavailable(Int)
    case missingDolbyVisionMetadata(time: Double)
    case renderFailed(time: Double)
    case encoderProducedNoParameterSets
    case processingFailed(time: Double, reason: String)
    case neuralModelUnavailable(name: String, reason: String)
    /// A requested shader, or a neural model's companion shader, didn't compile.
    case shaderUnavailable(name: String, reason: String)
    case lutUnavailable(name: String, reason: String)
    case cannotReadSource(String)
    case cannotWriteOutput(String)
    case encoderFailed(String)
    case renderingUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSettings(let messages): messages.joined(separator: "\n")
        case .alreadyRunning: "This exporter is already running."
        case .outputIsSource: "The export can't replace the file it's exported from. Choose another name."
        case .emptyOutput: "The export finished but wrote nothing."
        case .noVideo: "The file has no video to export."
        case .videoStreamUnavailable(let index): "The file's video track \(index) can't be exported."
        case .missingDolbyVisionMetadata(let time):
            String(format: "The picture at %.2f s has no Dolby Vision metadata.", time)
        case .renderFailed(let time): String(format: "The picture at %.2f s could not be drawn.", time)
        case .encoderProducedNoParameterSets: "The video encoder produced no parameter sets."
        case .processingFailed(let time, let reason):
            String(format: "The picture at %.2f s could not be processed: ", time) + reason
        case .neuralModelUnavailable(let name, let reason):
            "The neural model \(Self.displayName(name)) can't be used: \(reason)"
        case .shaderUnavailable(let name, let reason):
            "The shader \(Self.displayName(name)) can't be used: \(reason)"
        case .lutUnavailable(let name, let reason):
            "The LUT \(Self.displayName(name)) can't be used: \(reason)"
        case .cannotReadSource(let reason): "The file could not be read: \(reason)"
        case .cannotWriteOutput(let reason): "The export could not be written: \(reason)"
        case .encoderFailed(let reason): "The video encoder failed: \(reason)"
        case .renderingUnavailable(let reason): "The export could not be drawn: \(reason)"
        }
    }

    static func displayName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// The single mapping of part errors to user-facing ones, so the message doesn't depend
    /// on which part failed; ExportError, cancellation and Cocoa errors pass through.
    static func mapped(_ error: Error) -> Error {
        switch error {
        case is ExportError, is CancellationError, is CocoaError: return error
        case let failure as ExportFrameRenderer.Failure:
            return ExportError.renderingUnavailable(failure.localizedDescription)
        default: break
        }
        let error = error as NSError
        switch error.domain {
        case "FFmpegDemuxer": return ExportError.cannotReadSource(error.localizedDescription)
        case "FFmpegMuxer": return ExportError.cannotWriteOutput(error.localizedDescription)
        case NSOSStatusErrorDomain: return ExportError.encoderFailed(error.localizedDescription)
        default: return error
        }
    }
}
