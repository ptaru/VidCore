@preconcurrency import CoreML
import Foundation
import os

/// Model instances and sizes `warmUp` has run, so the runner knows which first predictions are
/// not cold. Keys hold no references; a stale key only costs one cold prediction.
private let warmedUpLock = OSAllocatedUnfairLock(initialState: Set<String>())

extension NeuralModelRunner {
    /// Load-time warmup size: enumerated models pick their nearest shape at or above it;
    /// fixed-size models use their own.
    static let warmupSize = SIMD2(1920, 1080)

    static func warmKey(_ model: MLModel, _ modelSize: SIMD2<Int>) -> String {
        "\(ObjectIdentifier(model).hashValue)|\(modelSize.x)x\(modelSize.y)"
    }

    /// Whether `warmUp` already ran `model` at this size.
    static func isWarmedUp(_ model: MLModel, size modelSize: SIMD2<Int>) -> Bool {
        warmedUpLock.withLock { $0.contains(warmKey(model, modelSize)) }
    }

    /// Runs one throwaway prediction on zeroed inputs so CoreML loads the program on the
    /// caller's background thread rather than on the first played frame; stateful models use a
    /// discarded fresh state. Returns whether it ran; failure only leaves the model cold.
    @discardableResult
    static func warmUp(_ model: MLModel, name: String, size: SIMD2<Int> = warmupSize) -> Bool {
        guard let shape = shape(for: model, size: size),
              let input = model.modelDescription.inputDescriptionsByName[shape.inputName]?.multiArrayConstraint
        else { return false }
        let (w, h) = (shape.modelSize.x, shape.modelSize.y)
        let trailing = shape.channels == .rgb ? [3, h, w] : [h, w]
        let dims = (Array(repeating: 1, count: max(0, shape.inputRank - trailing.count)) + trailing)
            .map { NSNumber(value: $0) }
        let start = DispatchTime.now().uptimeNanoseconds
        do {
            try autoreleasepool {
                let array = try MLMultiArray(shape: dims, dataType: input.dataType)
                array.withUnsafeMutableBytes { bytes, _ in _ = bytes.initializeMemory(as: UInt8.self, repeating: 0) }
                let provider = try MLDictionaryFeatureProvider(
                    dictionary: [shape.inputName: MLFeatureValue(multiArray: array)])
                if #available(macOS 15.0, *), !model.modelDescription.stateDescriptionsByName.isEmpty {
                    _ = try model.prediction(from: provider, using: model.makeState())
                } else {
                    _ = try model.prediction(from: provider)
                }
            }
        } catch {
            logger.warning("CoreML warmup of \(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        warmedUpLock.withLock { set in
            if set.count > 64 { set.removeAll() }
            set.insert(warmKey(model, shape.modelSize))
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        logger.info("CoreML warmup of \(name, privacy: .public) at \(w)×\(h): \(Int(ms)) ms")
        return true
    }
}
