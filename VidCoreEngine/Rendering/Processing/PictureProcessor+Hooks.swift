import CoreVideo
import Foundation
@preconcurrency import Metal
import QuartzCore
import os



extension PictureProcessor {
    // MARK: - Hooks

    enum HookResult {
        /// Every pass that writes the output was skipped by its `//!WHEN`: keep the input picture.
        case skipped
        case encoded, failed
    }

    func encodeHook(
        _ hook: UserShaderCache.Shader, input: MTLTexture, output: MTLTexture, luma: MTLTexture? = nil,
        drawnSize: SIMD2<Int>, transfer: UInt32, frameTimer: PassTimer.Frame?, into commandBuffer: MTLCommandBuffer
    ) -> HookResult {
        let inputSize = SIMD2(input.width, input.height)
        let lumaSize = luma.map { SIMD2($0.width, $0.height) } ?? inputSize
        let vars = UserShaderExpression.Variables(hooked: inputSize, output: drawnSize, luma: lumaSize)
        var saved: [String: MTLTexture] = [:]
        var wroteOutput = false
        for (passIndex, pass) in hook.info.passes.enumerated() {
            guard passIndex < hook.pipelines.count else { break }
            if let condition = pass.condition, !condition.matches(with: vars) {
                continue
            }
            let pipeline = hook.pipelines[passIndex]
            let passOutput: MTLTexture
            var extraOutputs: [MTLTexture] = []
            if !pass.saves.isEmpty {
                let passSize = pass.outputSize(for: vars)
                guard let first = texture(
                    "pass:\(hook.info.name):\(pass.saves[0])", size: passSize, format: pass.pixelFormat)
                else {
                    failOffline("The shader \(hook.info.name) could not allocate its \(passSize.x)×\(passSize.y) pass texture.")
                    return .failed
                }
                passOutput = first
                saved[pass.saves[0]] = first
                for extraName in pass.saves.dropFirst() {
                    guard let extra = texture(
                        "pass:\(hook.info.name):\(extraName)", size: passSize, format: pass.pixelFormat)
                    else {
                        failOffline("The shader \(hook.info.name) could not allocate its \(passSize.x)×\(passSize.y) pass texture.")
                        return .failed
                    }
                    extraOutputs.append(extra)
                    saved[extraName] = extra
                }
            } else {
                passOutput = output
            }

            let passLabel = hook.info.isMultiPass
                ? "\(hook.info.name) [\(pass.functionName)]"
                : hook.info.name
            guard let encoder = frameTimer.makeEncoder(commandBuffer, name: passLabel) else {
                failOffline("The shader \(hook.info.name) could not be encoded.")
                return .failed
            }
            encoder.label = passLabel
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(input, index: 0)
            encoder.setTexture(passOutput, index: 1)
            encoder.setTexture(luma ?? input, index: 2)
            for (bindIndex, bindName) in pass.binds.enumerated() {
                let bound = saved[bindName] ?? (bindName == "LUMA" ? (luma ?? input) : input)
                encoder.setTexture(bound, index: 3 + bindIndex)
            }
            for (extraIndex, extraTex) in extraOutputs.enumerated() {
                encoder.setTexture(extraTex, index: 3 + pass.binds.count + extraIndex)
            }
            var context = VideoHookContext(
                inputSize: SIMD2(Float(input.width), Float(input.height)),
                outputSize: SIMD2(Float(passOutput.width), Float(passOutput.height)),
                frameIndex: frameIndex, transfer: transfer, padding: .zero)
            encoder.setBytes(&context, length: MemoryLayout<VideoHookContext>.stride, index: 0)
            for (bufIndex, bufSpec) in pass.buffers.enumerated() {
                let byteCount = max(64, input.width * input.height * bufSpec.channels * MemoryLayout<Float16>.stride)
                let key = "buf:\(hook.info.name):\(bufSpec.name)"
                let mtlBuf: MTLBuffer
                if let existing = shaderBuffers[key], existing.length >= byteCount {
                    mtlBuf = existing
                } else if let created = device.makeBuffer(length: byteCount, options: .storageModePrivate) {
                    shaderBuffers[key] = created
                    mtlBuf = created
                } else {
                    failOffline("The shader \(hook.info.name) could not allocate its working buffer.")
                    encoder.endEncoding()
                    return .failed
                }
                encoder.setBuffer(mtlBuf, offset: 0, index: 1 + bufIndex)
            }
            if let compute = pass.compute {
                let requestedThreads = compute.threadsWidth * compute.threadsHeight
                guard requestedThreads <= pipeline.maxTotalThreadsPerThreadgroup else {
                    failOffline("The shader \(hook.info.name) requested \(requestedThreads) threads per threadgroup (maximum \(pipeline.maxTotalThreadsPerThreadgroup)).")
                    encoder.endEncoding()
                    return .failed
                }
                let groups = MTLSize(
                    width: (passOutput.width + compute.blockWidth - 1) / compute.blockWidth,
                    height: (passOutput.height + compute.blockHeight - 1) / compute.blockHeight,
                    depth: 1)
                let threads = MTLSize(width: compute.threadsWidth, height: compute.threadsHeight, depth: 1)
                encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
            } else {
                dispatch(encoder, pipeline, size: SIMD2(passOutput.width, passOutput.height))
            }
            encoder.endEncoding()
            if pass.saves.isEmpty { wroteOutput = true }
        }
        return wroteOutput ? .encoded : .skipped
    }

    /// Runs LUMA/CHROMA hooks; Cb/Cr merge first so hooked planes return biplanar. `sampleScale`
    /// > 1 GPU-scales to MSB-aligned floats; `scaled` tells the caller to divide conversion by it.
    func encodePlaneHooks(
        _ hooks: [UserShaderCache.Shader], planes: [MTLTexture], layout: UInt32, sampleScale: Float = 1,
        drawnSize: SIMD2<Int>, transfer: UInt32, frameTimer: PassTimer.Frame?, into commandBuffer: MTLCommandBuffer
    ) -> ([MTLTexture], UInt32, [String], Bool) {
        var luma = planes[0]
        var chroma: MTLTexture? = planes.count > 1 ? planes[1] : nil
        var layout = layout
        var lumaPing = false
        var chromaPing = false
        var applied: [String] = []
        let hooksChroma = hooks.contains { $0.info.hook == .chroma }
        let scales = sampleScale != 1 && layout == UInt32(VIDEO_LAYOUT_TRIPLANAR) && planes.count == 3
        var scale = scales ? sampleScale : 1
        if scales {
            guard let scalePlanePipeline,
                  let scaled = texture("lumaScaled", size: SIMD2(luma.width, luma.height), format: .r16Float),
                  let encoder = commandBuffer.makeComputeCommandEncoder() else {
                failOffline("The plane scaling stage could not be encoded.")
                return (planes, layout, applied, false)
            }
            encoder.label = "Scale Luma"
            encoder.setComputePipelineState(scalePlanePipeline)
            encoder.setTexture(luma, index: 0)
            encoder.setTexture(scaled, index: 1)
            encoder.setBytes(&scale, length: MemoryLayout<Float>.size, index: 0)
            dispatch(encoder, scalePlanePipeline, size: SIMD2(scaled.width, scaled.height))
            encoder.endEncoding()
            luma = scaled
        }
        if (hooksChroma || scales), layout == UInt32(VIDEO_LAYOUT_TRIPLANAR), planes.count == 3 {
            if let mergeChromaPipeline,
               let merged = texture("chromaMerged", size: SIMD2(planes[1].width, planes[1].height), format: .rg16Float),
               let encoder = commandBuffer.makeComputeCommandEncoder() {
                encoder.label = "Merge Chroma"
                encoder.setComputePipelineState(mergeChromaPipeline)
                encoder.setTexture(planes[1], index: 0)
                encoder.setTexture(planes[2], index: 1)
                encoder.setTexture(merged, index: 2)
                encoder.setBytes(&scale, length: MemoryLayout<Float>.size, index: 0)
                dispatch(encoder, mergeChromaPipeline, size: SIMD2(merged.width, merged.height))
                encoder.endEncoding()
                chroma = merged
                layout = UInt32(VIDEO_LAYOUT_BIPLANAR)
            } else {
                failOffline("The chroma merge stage could not be encoded.")
                // Unscaled luma must not meet scaled chroma: keep the planes as decoded.
                if scales { return (planes, UInt32(VIDEO_LAYOUT_TRIPLANAR), applied, false) }
            }
        }
        for hook in hooks {
            let isLuma = hook.info.hook == .luma
            guard let input = isLuma ? luma : chroma, !(hook.info.hook == .chroma && layout != UInt32(VIDEO_LAYOUT_BIPLANAR))
            else { continue }
            let inputSize = SIMD2(input.width, input.height)
            let lumaSize = SIMD2(luma.width, luma.height)
            let vars = UserShaderExpression.Variables(hooked: inputSize, output: drawnSize, luma: lumaSize)
            if let condition = hook.info.condition, !condition.matches(with: vars) {
                continue
            }
            let size = hook.info.outputSize(for: vars)
            let role = isLuma ? (lumaPing ? "lumaA" : "lumaB") : (chromaPing ? "chromaA" : "chromaB")
            guard let output = texture(role, size: size, format: isLuma ? .r16Float : .rg16Float) else {
                failOffline("The shader \(hook.info.name) could not allocate its \(size.x)×\(size.y) picture.")
                continue
            }
            switch encodeHook(hook, input: input, output: output, luma: luma, drawnSize: drawnSize,
                              transfer: transfer, frameTimer: frameTimer, into: commandBuffer) {
            case .encoded: break
            case .skipped: continue
            case .failed:
                failOffline("The shader \(hook.info.name) could not be encoded.")
                continue
            }
            applied.append(hook.info.name)
            if isLuma {
                luma = output
                lumaPing.toggle()
            } else {
                chroma = output
                chromaPing.toggle()
            }
        }
        if layout == UInt32(VIDEO_LAYOUT_TRIPLANAR) {
            return ([luma, planes[1], planes[2]], layout, applied, false)
        }
        return ([luma] + (chroma.map { [$0] } ?? []), layout, applied, scales)
    }
}
