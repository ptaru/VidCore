#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreVideo
import MediaCore
@preconcurrency import Metal
import OSLog

extension MetalVideoPresenter {
    /// In-band RPUs may identify an HDR signal after stream configuration.
    @MainActor
    func enableInBandHDR(profile: Int, hlg: Bool = false) {
        let output = HDROutput(isHLG: hlg, minNits: hlg ? 0 : 0.0001, maxNits: hlg ? 0 : 1_000)
        let toneMapping = state.withLockUnchecked { $0.picture.processing.toneMapping }
        let (_, colorSpace) = applyHDROutput(output, toneMapping: toneMapping)
        state.withLockUnchecked {
            $0.hdrOutput = output
            $0.isHDR = true
            $0.isDoViProfile5 = profile == 5
            $0.colorSpace = colorSpace
            $0.displayGeneration += 1
            $0.needsRedraw = true
        }
        updateHeadroom()
        updateHeadroomMonitoring()
        scheduleDisplayLinkUpdate()
    }

    struct HDROutput: Equatable {
        let isHLG: Bool
        let minNits: Float
        let maxNits: Float
    }

    /// Sets the layer up for HDR: native PQ/HLG with metadata that macOS maps to the display,
    /// or extended linear Display P3 tone mapped into the display's headroom. Returns pixel format and colour space.
    @MainActor
    @discardableResult
    func applyHDROutput(
        _ output: HDROutput, toneMapping: VideoHDRToneMapping
    ) -> (MTLPixelFormat, CGColorSpace?) {
        let pixelFormat: MTLPixelFormat
        let colorSpace: CGColorSpace?
        if toneMapping == .vidcore {
            pixelFormat = .rgba16Float
            colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            layer.edrMetadata = nil
        } else {
            pixelFormat = .bgr10a2Unorm
            if output.isHLG {
                colorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
                layer.edrMetadata = .hlg
            } else {
                colorSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
                layer.edrMetadata = .hdr10(
                    minLuminance: output.minNits, maxLuminance: output.maxNits, opticalOutputScale: 10000)
            }
        }
        if layer.pixelFormat != pixelFormat { layer.pixelFormat = pixelFormat }
        if !layer.wantsExtendedDynamicRangeContent { layer.wantsExtendedDynamicRangeContent = true }
        if layer.colorspace != colorSpace { layer.colorspace = colorSpace }
        return (pixelFormat, colorSpace)
    }

    @MainActor
    func updateHDROutput(toneMapping: VideoHDRToneMapping) {
        guard let output = state.withLockUnchecked({ $0.hdrOutput }) else { return }
        let (_, colorSpace) = applyHDROutput(output, toneMapping: toneMapping)
        state.withLockUnchecked {
            $0.colorSpace = colorSpace
            // Native output restores the stream's metadata on the next draw.
            $0.edrMinNits = 0
            $0.edrMaxNits = 0
            $0.needsRedraw = true
        }
        updateHeadroom()
        scheduleDisplayLinkUpdate()
    }

    /// Updates the layer's HDR10 EDR metadata when the peak moves by more than `tolerance` nits.
    func updateEDRMetadata(minNits: Float, maxNits: Float, tolerance: Float) {
        let changed = state.withLockUnchecked { state -> Bool in
            guard abs(minNits - state.edrMinNits) > 0.001
                || abs(maxNits - state.edrMaxNits) > tolerance
            else { return false }
            state.edrMinNits = minNits
            state.edrMaxNits = maxNits
            return true
        }
        guard changed else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let shouldApply = self.state.withLockUnchecked { state in
                state.colorSpace?.name == CGColorSpace.itur_2100_PQ
                    && state.edrMinNits == minNits
                    && state.edrMaxNits == maxNits
            }
            guard shouldApply else { return }
            self.layer.edrMetadata = .hdr10(
                minLuminance: minNits, maxLuminance: maxNits, opticalOutputScale: 10000
            )
        }
    }

    // MARK: - EDR Headroom

    /// Sets the screen for refresh-rate selection and display peak estimation.
    @MainActor
    func setScreen(_ screen: NSScreen?) {
        self.screen = screen
        let adaptiveMaximumFPS: Float?
        if let screen, screen.minimumRefreshInterval < screen.maximumRefreshInterval,
            screen.maximumFramesPerSecond > 0
        {
            adaptiveMaximumFPS = Float(screen.maximumFramesPerSecond)
        } else {
            adaptiveMaximumFPS = nil
        }
        state.withLockUnchecked { $0.adaptiveMaximumFPS = adaptiveMaximumFPS }
        scheduleDisplayLinkUpdate()
        updateHeadroom()
        updateHeadroomMonitoring()
    }

    /// Headroom rises while the system ramps up EDR, and follows brightness changes.
    @MainActor
    func updateHeadroomMonitoring() {
        let shouldMonitor = layer.wantsExtendedDynamicRangeContent && screen != nil
        if shouldMonitor, headroomTimer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateHeadroom() }
            }
            RunLoop.main.add(timer, forMode: .common)
            headroomTimer = timer
        } else if !shouldMonitor {
            headroomTimer?.invalidate()
            headroomTimer = nil
        }
    }

    @MainActor
    func updateHeadroom() {
        let headroom = layer.wantsExtendedDynamicRangeContent
            ? Float(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1) : 1
        let peak = max(1, headroom) * ToneMapping.sdrPeakNits
        let shouldRedraw = state.withLockUnchecked { state -> Bool in
            guard abs(state.displayPeakNits - peak) >= 1 else { return false }
            state.displayPeakNits = peak
            let isNativeEDR = state.colorSpace?.name == CGColorSpace.itur_2100_PQ
                || state.colorSpace?.name == CGColorSpace.itur_2100_HLG
            guard !isNativeEDR || state.isDoViProfile5 else { return false }
            state.needsRedraw = true
            return true
        }
        if shouldRedraw { scheduleDisplayLinkUpdate() }
    }

    // MARK: - Color Spaces

    /// The content's color space, so the system color-manages SDR output.
    static func sdrColorSpace(for info: VideoInfo) -> CGColorSpace? {
        let isSD = info.height > 0 && info.height <= 576
        // Unspecified SD primaries follow the frame height: 576 lines is PAL, else NTSC.
        let primaries = ColorDescription.colorPrimaries(info.colorPrimaries)
            ?? (isSD
                ? (info.height == 576 ? kCVImageBufferColorPrimaries_EBU_3213 : kCVImageBufferColorPrimaries_SMPTE_C)
                : kCVImageBufferColorPrimaries_ITU_R_709_2)
        let attachments: [String: CFString] = [
            kCVImageBufferColorPrimariesKey as String: primaries,
            kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey as String: isSD
                ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        return CVImageBufferCreateColorSpaceFromAttachments(attachments as CFDictionary)?
            .takeRetainedValue()
    }
}
