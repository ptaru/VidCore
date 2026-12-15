import Foundation
@preconcurrency import Metal
import os

/// Loggers for the engine under one subsystem for `log stream --predicate 'subsystem == "uk.tarun.vidcore"'`.
enum VidCoreLog {
    static let subsystem = "uk.tarun.vidcore"

    static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}

/// Render fallback ladder: full `PictureProcessor` chain, then chain without an unavailable optional stage
/// (recorded here once, shown in the debug overlay), then direct plane draw, Core Image for unsupported formats,
/// then keeping the previous picture. Native Dolby Vision falls back to the Metal path (1).
final class RenderFallbacks: Sendable {
    static let shared = RenderFallbacks()

    private static let logger = VidCoreLog.logger("Fallbacks")
    /// Stage name → why it is unavailable.
    private let unavailable = OSAllocatedUnfairLock(initialState: [String: String]())

    func record(_ stage: String, reason: String) {
        let isNew = unavailable.withLock { state -> Bool in
            guard state[stage] != reason else { return false }
            state[stage] = reason
            return true
        }
        if isNew {
            Self.logger.error("\(stage, privacy: .public) unavailable, falling back: \(reason, privacy: .public)")
        }
    }

    func clear(_ stage: String) {
        unavailable.withLock { _ = $0.removeValue(forKey: stage) }
    }

    /// Unavailable stages, sorted, as "stage: reason".
    var snapshot: [String] {
        unavailable.withLock { $0.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" } }
    }
}

extension MTLDevice {
    /// Compute pipeline for `function`, or nil with the failure recorded in ``RenderFallbacks``.
    func computePipeline(
        _ function: String, in library: MTLLibrary,
        constants: MTLFunctionConstantValues? = nil
    ) -> MTLComputePipelineState? {
        do {
            let fn: MTLFunction
            if let constants {
                fn = try library.makeFunction(name: function, constantValues: constants)
            } else if let plain = library.makeFunction(name: function) {
                fn = plain
            } else {
                RenderFallbacks.shared.record(function, reason: "function missing from library")
                return nil
            }
            return try makeComputePipelineState(function: fn)
        } catch {
            RenderFallbacks.shared.record(function, reason: error.localizedDescription)
            return nil
        }
    }

    /// A render pipeline for `descriptor`, or nil with the failure recorded.
    func renderPipeline(_ descriptor: MTLRenderPipelineDescriptor, stage: String) -> MTLRenderPipelineState? {
        do {
            return try makeRenderPipelineState(descriptor: descriptor)
        } catch {
            RenderFallbacks.shared.record(stage, reason: error.localizedDescription)
            return nil
        }
    }
}

extension MTLCommandBuffer {
    /// Keeps `objects` (pixel buffers, Core Video textures, intermediates) alive until GPU completion;
    /// cached textures are valid only while their `CVMetalTexture` is retained.
    func retain(untilCompleted objects: Any...) {
        let retained = RetainedGPUResources(objects: objects)
        addCompletedHandler { _ in withExtendedLifetime(retained) {} }
    }
}

/// Sendable: only held, never read, until the command buffer completes.
private struct RetainedGPUResources: @unchecked Sendable {
    let objects: [Any]
}
