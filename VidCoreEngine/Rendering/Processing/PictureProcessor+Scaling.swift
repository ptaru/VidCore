import CoreVideo
import Foundation
@preconcurrency import Metal
#if canImport(MetalFX)
@preconcurrency import MetalFX
#endif
import QuartzCore
import os



extension PictureProcessor {
    // MARK: - Scaling

    struct ScalingPlan: Equatable {
        let size: SIMD2<Int>
        let horizontal: VideoScaler?
        let vertical: VideoScaler?
        let linearLight: Bool
        let metalFX: Bool
    }

    /// How to bring `sourceSize` to the drawn size, or `nil` when the draw's own bilinear
    /// sampling is what the settings ask for.
    func scalingPlan(
        from sourceSize: SIMD2<Int>, input: Input, settings: VideoProcessingSettings,
        hooks: [UserShaderCache.Shader]
    ) -> ScalingPlan? {
        let size = input.drawnSize
        // Zoomed far past the window, scale only what the draw can show: leave it to the draw.
        guard size.x > 0, size.y > 0, size.x <= 16384, size.y <= 16384,
              size.x * size.y <= 4 * max(1, input.targetSize.x * input.targetSize.y),
              size != sourceSize
        else { return nil }

        func scaler(_ source: Int, _ destination: Int) -> VideoScaler? {
            if source == destination { return nil }
            return destination > source ? settings.upscaler : settings.downscaler
        }
        let horizontal = scaler(sourceSize.x, size.x)
        let vertical = scaler(sourceSize.y, size.y)
        let filters = [horizontal, vertical].compactMap { $0 }
        // Drawn-size hooks and sharpening need the picture scaled even with bilinear filters.
        let scaledHooks = hooks.contains { $0.info.hook == .scaled }
        guard filters.contains(where: { $0 != .bilinear }) || scaledHooks || settings.sharpen != .off
        else { return nil }

        let upscalesBoth = size.x >= sourceSize.x && size.y >= sourceSize.y
        let downscalesBoth = size.x <= sourceSize.x && size.y <= sourceSize.y
        let metalFX = settings.upscaler == .metalFX && upscalesBoth && supportsMetalFX
        return ScalingPlan(
            size: size, horizontal: horizontal, vertical: vertical,
            linearLight: settings.linearLightDownscaling && downscalesBoth, metalFX: metalFX)
    }

    func encodeScaling(
        _ plan: ScalingPlan, source: MTLTexture, transfer: UInt32, settings: VideoProcessingSettings,
        frameTimer: PassTimer.Frame?, into commandBuffer: MTLCommandBuffer
    ) -> (texture: MTLTexture, label: String)? {
        let ratio = Double(plan.size.x) / Double(source.width)
        let ratioLabel = String(format: "%.2f×", ratio)
        if plan.metalFX, let scaled = encodeMetalFX(source: source, size: plan.size, into: commandBuffer) {
            return (scaled, "MetalFX ↑ \(ratioLabel)")
        }
        if settings.upscaler == .jinc,
           plan.size.x >= source.width && plan.size.y >= source.height,
           let jincPipeline,
           let output = texture("scaleV", size: plan.size),
           let encoder = frameTimer.makeEncoder(commandBuffer, name: "Scale Jinc") {
            encoder.label = "Scale Jinc"
            encoder.setComputePipelineState(jincPipeline)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(output, index: 1)
            var parameters = VideoScaleParameters(
                taps: 6, vertical: 0, antiRinging: settings.antiRinging ? 1 : 0, padding: 0)
            encoder.setBytes(&parameters, length: MemoryLayout<VideoScaleParameters>.stride, index: 0)
            dispatch(encoder, jincPipeline, size: plan.size)
            encoder.endEncoding()
            return (output, "Jinc ↑ \(ratioLabel)")
        }

        var current = source
        let passes = [(false, plan.horizontal), (true, plan.vertical)].filter { $0.1 != nil }
        for (index, (vertical, scaler)) in passes.enumerated() {
            guard let scaler else { continue }
            let length = vertical ? plan.size.y : plan.size.x
            let sourceLength = vertical ? current.height : current.width
            let outputSize = vertical ? SIMD2(current.width, length) : SIMD2(length, current.height)
            let linearIn = plan.linearLight && index == 0
            let linearOut = plan.linearLight && index == passes.count - 1
            guard let table = weightTable(source: sourceLength, destination: length, scaler: scaler),
                  let pipeline = scalePipeline(transfer: transfer, linearIn: linearIn, linearOut: linearOut),
                  let output = texture(vertical ? "scaleV" : "scaleH", size: outputSize),
                  let encoder = frameTimer.makeEncoder(commandBuffer, name: vertical ? "Scale V" : "Scale H")
            else { return nil }
            encoder.label = vertical ? "Scale V" : "Scale H"
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(current, index: 0)
            encoder.setTexture(output, index: 1)
            var parameters = VideoScaleParameters(
                taps: UInt32(table.taps), vertical: vertical ? 1 : 0,
                antiRinging: settings.antiRinging && length > sourceLength && scaler.rings ? 1 : 0, padding: 0)
            encoder.setBytes(&parameters, length: MemoryLayout<VideoScaleParameters>.stride, index: 0)
            encoder.setBuffer(table.positions, offset: 0, index: 1)
            encoder.setBuffer(table.weights, offset: 0, index: 2)
            dispatch(encoder, pipeline, size: outputSize)
            encoder.endEncoding()
            current = output
        }
        guard current !== source else { return nil }
        let up = plan.size.x * plan.size.y > source.width * source.height
        let names = Set([plan.horizontal, plan.vertical].compactMap { $0?.label })
        let name = names.count == 1 ? names.first! : names.sorted().joined(separator: "/")
        return (current, "\(name) \(up ? "↑" : "↓") \(ratioLabel)\(plan.linearLight ? " linear" : "")")
    }

    func encodeMetalFX(
        source: MTLTexture, size: SIMD2<Int>, into commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        #if canImport(MetalFX)
        let key = SIMD4(source.width, source.height, size.x, size.y)
        if spatialScaler?.key != key {
            let descriptor = MTLFXSpatialScalerDescriptor()
            descriptor.colorTextureFormat = .rgba16Float
            descriptor.outputTextureFormat = .rgba16Float
            descriptor.inputWidth = source.width
            descriptor.inputHeight = source.height
            descriptor.outputWidth = size.x
            descriptor.outputHeight = size.y
            descriptor.colorProcessingMode = .perceptual
            guard let scaler = descriptor.makeSpatialScaler(device: device) else {
                spatialScaler = nil
                return nil
            }
            spatialScaler = (key, scaler)
        }
        guard let scaler = spatialScaler?.scaler,
              let output = texture("metalFX", size: size, usage: scaler.outputTextureUsage.union(.shaderRead))
        else { return nil }
        scaler.colorTexture = source
        scaler.inputContentWidth = source.width
        scaler.inputContentHeight = source.height
        scaler.outputTexture = output
        scaler.encode(commandBuffer: commandBuffer)
        return output
        #else
        return nil
        #endif
    }

    struct WeightKey: Hashable {
        let source: Int
        let destination: Int
        let scaler: VideoScaler
    }

    struct WeightTable {
        let taps: Int
        let positions: MTLBuffer
        let weights: MTLBuffer
    }

    /// Per-output-sample taps and weights for one axis, built once per size and filter.
    func weightTable(source: Int, destination: Int, scaler: VideoScaler) -> WeightTable? {
        let key = WeightKey(source: source, destination: destination, scaler: scaler)
        if let table = weightTables[key] { return table }
        if weightTables.count > 16 { weightTables.removeAll() }

        let maximumTaps = 64
        let scale = Double(source) / Double(destination)
        // Widen the filter when downscaling so every source sample contributes.
        var stretch = max(scale, 1)
        if 2 * scaler.radius * stretch + 1 > Double(maximumTaps) {
            stretch = (Double(maximumTaps) - 1) / (2 * scaler.radius)
        }
        let support = scaler.radius * stretch
        let taps = min(maximumTaps, Int((2 * support).rounded(.up)) + 1)

        var positions = [SIMD2<Int32>](repeating: .zero, count: destination)
        var weights = [Float](repeating: 0, count: destination * taps)
        for index in 0..<destination {
            let centre = (Double(index) + 0.5) * scale - 0.5
            let first = Int((centre - support).rounded(.down)) + 1
            var sum = 0.0
            for tap in 0..<taps {
                let weight = scaler.weight((Double(first + tap) - centre) / stretch)
                weights[index * taps + tap] = Float(weight)
                sum += weight
            }
            if abs(sum) > 1e-8 {
                for tap in 0..<taps { weights[index * taps + tap] /= Float(sum) }
            } else {
                weights[index * taps + min(taps - 1, Int(centre.rounded()) - first)] = 1
            }
            positions[index] = SIMD2(Int32(first), Int32(centre.rounded(.down)))
        }
        guard let positionBuffer = device.makeBuffer(
                bytes: positions, length: positions.count * MemoryLayout<SIMD2<Int32>>.stride),
              let weightBuffer = device.makeBuffer(bytes: weights, length: weights.count * MemoryLayout<Float>.stride)
        else { return nil }
        let table = WeightTable(taps: taps, positions: positionBuffer, weights: weightBuffer)
        weightTables[key] = table
        return table
    }
}
