import Accelerate
@preconcurrency import CoreML
import Foundation
import MediaCore

/// Loaded model whose `encode`/`predictor`/`decode` steps overlap chunks; not `Sendable`, owned by its `StemSeparator`.
final class StemSeparationModel {
    let geometry: StemModelGeometry
    let computeUnits: MLComputeUnits
    let predictor: StemPredictor
    private let codec: StemTensorCodec

    var manifest: StemModelManifest { geometry.manifest }

    static func computeUnits(_ preference: StemComputePreference, manifest: StemModelManifest) -> MLComputeUnits {
        let requested: StemComputeUnits? = switch preference {
        case .automatic: manifest.computeUnits
        case .neuralEngine: .neuralEngine
        case .gpu: .gpu
        case .cpu: .cpu
        }
        return switch requested {
        case .neuralEngine: .cpuAndNeuralEngine
        case .gpu: .cpuAndGPU
        case .cpu: .cpuOnly
        case .all, nil: .all
        }
    }

    /// A load longer than this has probably compiled the model for the device again.
    private static let slowLoad = Duration.seconds(3)

    static func load(_ info: StemModelInfo, preference: StemComputePreference) async throws -> StemSeparationModel {
        guard let manifest = info.manifest else {
            throw StemManifestError.invalid(info.problem ?? "No manifest.")
        }
        let name = info.name, began = ContinuousClock.now
        StemSeparator.logger.notice("Loading \(name, privacy: .public)")
        let compiled = info.url.pathExtension.lowercased() == "mlmodelc"
            ? info.url : try await NeuralModelCompilationCache.compiled(info.url)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits(preference, manifest: manifest)
        let prepared = ContinuousClock.now
        let model = try await MLModel.load(contentsOf: compiled, configuration: configuration)
        let loaded = ContinuousClock.now
        // Core ML doesn't say when it compiles for the device, but a cached load takes well under a second.
        let recompiled = loaded - prepared > slowLoad
        StemSeparator.logger.notice("""
            Loaded \(name, privacy: .public) for \(StemSeparator.describe(configuration.computeUnits), privacy: .public) \
            in \((loaded - prepared).seconds, format: .fixed(precision: 2)) s \
            (\(recompiled ? "probably recompiled" : "cached", privacy: .public)), \
            after \((prepared - began).seconds, format: .fixed(precision: 2)) s preparing the file
            """)
        return try StemSeparationModel(model: model, manifest: manifest, computeUnits: configuration.computeUnits)
    }

    private init(model: MLModel, manifest: StemModelManifest, computeUnits: MLComputeUnits) throws {
        let description = model.modelDescription
        func shape(_ feature: MLFeatureDescription?) -> [Int]? {
            guard let constraint = feature?.multiArrayConstraint else { return nil }
            return constraint.shape.map(\.intValue)
        }
        guard let inputFeature = description.inputDescriptionsByName[manifest.input.name],
            let inputShape = shape(inputFeature), let inputConstraint = inputFeature.multiArrayConstraint
        else { throw StemManifestError.mismatch("The model has no array input \(manifest.input.name).") }
        var outputShapes: [String: [Int]] = [:]
        for output in manifest.outputs {
            guard let outputShape = shape(description.outputDescriptionsByName[output.name]) else {
                throw StemManifestError.mismatch("The model has no array output \(output.name).")
            }
            outputShapes[output.name] = outputShape
        }
        guard inputConstraint.dataType == .float16 || inputConstraint.dataType == .float32 else {
            throw StemManifestError.mismatch("Input \(manifest.input.name) must be float16 or float32.")
        }
        geometry = try StemModelGeometry(manifest: manifest, inputShape: inputShape, outputShapes: outputShapes)
        predictor = StemPredictor(
            model: model, inputName: manifest.input.name, outputNames: manifest.outputs.map(\.name),
            input: try MLMultiArray(shape: inputShape.map { NSNumber(value: $0) }, dataType: inputConstraint.dataType))
        self.computeUnits = computeUnits
        codec = StemTensorCodec(geometry: geometry)
    }

    /// Turns `channels` (`manifest.channels` arrays of `chunk.samples`, at the model's rate) into the input.
    func encode(_ channels: [[Float]]) -> StemTensorCodec.Encoded { codec.encode(channels) }

    /// Turns the prediction for `encoded` into stem → channel → samples.
    func decode(_ outputs: [String: [Float]], encoded: StemTensorCodec.Encoded) throws -> [String: [[Float]]] {
        try codec.decode(outputs, encoded: encoded)
    }
}

/// Core ML actor so prediction overlaps the `StemSeparator`'s CPU work on neighbouring chunks.
actor StemPredictor {
    private let model: MLModel
    private let inputName: String
    private let outputNames: [String]
    /// Reused between predictions, so only one call may run at a time: the separator awaits each before the next.
    private let input: MLMultiArray

    init(model: sending MLModel, inputName: String, outputNames: [String], input: sending MLMultiArray) {
        self.model = model
        self.inputName = inputName
        self.outputNames = outputNames
        self.input = input
    }

    func predict(_ inputs: [[Float]]) async throws -> (outputs: [[String: [Float]]], seconds: Double) {
        let began = ContinuousClock.now
        var results: [[String: [Float]]] = []
        for values in inputs {
            Self.store(values, into: input)
            let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: input)])
            let result = try await model.prediction(from: provider)
            var outputs: [String: [Float]] = [:]
            for name in outputNames {
                guard let array = result.featureValue(for: name)?.multiArrayValue else {
                    throw StemManifestError.mismatch("The model returned no \(name).")
                }
                outputs[name] = try Self.load(array)
            }
            results.append(outputs)
        }
        return (results, (ContinuousClock.now - began).seconds)
    }

    // MARK: Tensor copies

    /// Copies contiguous values into an array this model created (so contiguous too).
    private static func store(_ values: [Float], into array: MLMultiArray) {
        array.withUnsafeMutableBytes { bytes, _ in
            values.withUnsafeBufferPointer { src in
                switch array.dataType {
                case .float16:
                    var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress!), height: 1,
                                             width: vImagePixelCount(values.count), rowBytes: values.count * 4)
                    var to = vImage_Buffer(data: bytes.baseAddress!, height: 1, width: vImagePixelCount(values.count),
                                           rowBytes: values.count * 2)
                    vImageConvert_PlanarFtoPlanar16F(&from, &to, 0)
                default:
                    bytes.baseAddress!.copyMemory(from: src.baseAddress!, byteCount: values.count * 4)
                }
            }
        }
    }

    /// An output array as contiguous values, following its strides (Core ML may pad rows).
    private static func load(_ array: MLMultiArray) throws -> [Float] {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let count = shape.reduce(1, *)
        guard let rowLength = shape.last, rowLength > 0 else { return [] }
        guard strides.last == 1 else {
            throw StemManifestError.mismatch("Unsupported output layout (last stride \(strides.last ?? 0)).")
        }
        let rows = count / rowLength
        var values = [Float](repeating: 0, count: count)
        let isHalf: Bool
        switch array.dataType {
        case .float16: isHalf = true
        case .float32: isHalf = false
        default: throw StemManifestError.mismatch("Outputs must be float16 or float32.")
        }
        array.withUnsafeBytes { bytes in
            values.withUnsafeMutableBufferPointer { out in
                for row in 0..<rows {
                    // Element offset of this row from its index along the leading axes.
                    var remainder = row, offset = 0
                    for axis in stride(from: shape.count - 2, through: 0, by: -1) {
                        offset += (remainder % shape[axis]) * strides[axis]
                        remainder /= shape[axis]
                    }
                    let dst = out.baseAddress! + row * rowLength
                    if isHalf {
                        var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes.baseAddress! + offset * 2),
                                                 height: 1, width: vImagePixelCount(rowLength), rowBytes: rowLength * 2)
                        var to = vImage_Buffer(data: dst, height: 1, width: vImagePixelCount(rowLength), rowBytes: rowLength * 4)
                        vImageConvert_Planar16FtoPlanarF(&from, &to, 0)
                    } else {
                        dst.update(from: (bytes.baseAddress! + offset * 4).assumingMemoryBound(to: Float.self), count: rowLength)
                    }
                }
            }
        }
        return values
    }
}
