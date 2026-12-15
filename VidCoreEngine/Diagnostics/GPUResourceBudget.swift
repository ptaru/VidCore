import Dispatch
import Foundation
@preconcurrency import Metal
import os

/// Shared memory pressure for all optional picture stages, from system memory-pressure events and Metal
/// allocations against `recommendedMaxWorkingSetSize`. Elevated drops frame interpolation, smooth motion's
/// blend and neural upscaling; critical also drops super resolution, noise reduction and one quality step.
/// Raising pressure bumps ``trimGeneration`` (engines release cached textures); stages query ``limit(_:)``.
final class GPUResourceBudget: Sendable {
    enum Pressure: Int, Comparable, Sendable, CustomStringConvertible {
        case normal, elevated, critical

        static func < (lhs: Pressure, rhs: Pressure) -> Bool { lhs.rawValue < rhs.rawValue }

        var description: String {
            switch self {
            case .normal: "normal"
            case .elevated: "elevated"
            case .critical: "critical"
            }
        }
    }

    static let shared = GPUResourceBudget(device: MTLCreateSystemDefaultDevice())

    private static let logger = VidCoreLog.logger("ResourceBudget")
    /// Shares of the recommended working set at which GPU pressure rises, and the share it must fall below to ease.
    static let elevatedShare = 0.85
    static let criticalShare = 0.95
    static let easeShare = 0.75

    private struct State {
        var system = Pressure.normal
        var gpu = Pressure.normal
        var trimGeneration = 0
        var lastLogged = Pressure.normal
    }

    private let device: MTLDevice?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let source: DispatchSourceMemoryPressure

    init(device: MTLDevice?) {
        self.device = device
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        self.source = source
        source.setEventHandler { [weak self, unowned source] in
            guard let self else { return }
            let event = source.data
            let level: Pressure = event.contains(.critical) ? .critical : event.contains(.warning) ? .elevated : .normal
            self.update { $0.system = level }
        }
        source.activate()
    }

    deinit { source.cancel() }

    var pressure: Pressure { state.withLock { max($0.system, $0.gpu) } }

    /// Increases each time pressure rises; engines release caches when it changes.
    var trimGeneration: Int { state.withLock { $0.trimGeneration } }

    /// Bytes the device has allocated, and the working set it recommends, for diagnostics.
    var usage: (allocated: Int, recommended: Int)? {
        guard let device else { return nil }
        return (device.currentAllocatedSize, Int(device.recommendedMaxWorkingSetSize))
    }

    /// Re-reads the device's allocations. Called once per drawn frame.
    func sample() {
        guard let usage, usage.recommended > 0 else { return }
        let share = Double(usage.allocated) / Double(usage.recommended)
        update { state in
            state.gpu = Self.gpuPressure(share: share, current: state.gpu)
        }
    }

    /// For tests: sets the system pressure as an event would.
    func simulateSystemPressure(_ level: Pressure) {
        update { $0.system = level }
    }

    static func gpuPressure(share: Double, current: Pressure) -> Pressure {
        if share >= criticalShare { return .critical }
        if share >= elevatedShare { return current == .critical ? .critical : .elevated }
        if share < easeShare { return .normal }
        return min(current, .elevated)
    }

    private func update(_ body: (inout State) -> Void) {
        let change = state.withLockUnchecked { state -> (Pressure, Pressure)? in
            let before = max(state.system, state.gpu)
            body(&state)
            let after = max(state.system, state.gpu)
            if after > before { state.trimGeneration += 1 }
            guard after != state.lastLogged else { return nil }
            state.lastLogged = after
            return (before, after)
        }
        if let (before, after) = change {
            Self.logger.notice("Memory pressure \(before.description, privacy: .public) → \(after.description, privacy: .public)")
            if after > .normal {
                RenderFallbacks.shared.record("Memory", reason: "\(after) pressure: optional stages reduced")
            } else {
                RenderFallbacks.shared.clear("Memory")
            }
        }
    }

    // MARK: - Limits

    func limit(_ settings: VideoProcessingSettings) -> VideoProcessingSettings {
        Self.limit(settings, at: pressure)
    }

    func limit(_ request: VideoEnhancementRequest) -> VideoEnhancementRequest {
        Self.limit(request, at: pressure)
    }

    static func limit(_ settings: VideoProcessingSettings, at pressure: Pressure) -> VideoProcessingSettings {
        guard pressure > .normal else { return settings }
        var settings = settings
        settings.neuralModel = nil
        settings.smoothMotion = false
        if pressure == .critical {
            settings.superResolution = false
            settings.denoise = .off
            settings = settings.reduced(by: 1)
        }
        return settings
    }

    static func limit(_ request: VideoEnhancementRequest, at pressure: Pressure) -> VideoEnhancementRequest {
        guard pressure > .normal else { return request }
        var request = request
        request.interpolationRate = 0
        if pressure == .critical {
            request.upscale = 1
            request.denoise = .off
        }
        return request
    }
}
