import Foundation

/// Active video and display context so `VideoProcessingControls` shows only effective options; Settings and Profiles use `.all`.
public struct VideoProcessingContext: Equatable, Sendable {
    public var isAllOptions = true
    public var isExport = false
    public var isNativeDolbyVision = false
    public var isHDR = true
    public var isPQ = true
    public var isDoViProfile5 = false
    public var isExportingToSDR = false
    public var isGIF = false
    public var isUpscaling = true
    public var isDownscaling = true
    public var sourceWidth = 0
    public var isExternalDisplay = true

    public init(
        isAllOptions: Bool = true,
        isExport: Bool = false,
        isNativeDolbyVision: Bool = false,
        isHDR: Bool = true,
        isPQ: Bool = true,
        isDoViProfile5: Bool = false,
        isExportingToSDR: Bool = false,
        isGIF: Bool = false,
        isUpscaling: Bool = true,
        isDownscaling: Bool = true,
        sourceWidth: Int = 0,
        isExternalDisplay: Bool = true
    ) {
        self.isAllOptions = isAllOptions
        self.isExport = isExport
        self.isNativeDolbyVision = isNativeDolbyVision
        self.isHDR = isHDR
        self.isPQ = isPQ
        self.isDoViProfile5 = isDoViProfile5
        self.isExportingToSDR = isExportingToSDR
        self.isGIF = isGIF
        self.isUpscaling = isUpscaling
        self.isDownscaling = isDownscaling
        self.sourceWidth = sourceWidth
        self.isExternalDisplay = isExternalDisplay
    }

    public static let all = VideoProcessingContext()

    public var showMetalScaling: Bool { isAllOptions || !isNativeDolbyVision }
    public var showUpscaling: Bool { showMetalScaling && (!isExport || isUpscaling) }
    public var showDownscaling: Bool { showMetalScaling && (!isExport || isDownscaling) }
    public var showSuperResolution: Bool { !isExport && (isAllOptions || sourceWidth == 0 || sourceWidth <= 1280) }
    public var showDenoise: Bool { !isExport }
    public var showHDRControls: Bool {
        if isExport { return isHDR && isExportingToSDR }
        return isAllOptions || (!isNativeDolbyVision && isHDR)
    }
    public var showHDRTargetPeak: Bool { !isExport }
    public var showDynamicPeak: Bool {
        if isExport { return isPQ && isExportingToSDR }
        return isAllOptions || (!isNativeDolbyVision && isPQ)
    }
    public var showSDRLUT: Bool { isAllOptions || (!isNativeDolbyVision && !isHDR) }
    public var showHDRLUT: Bool { isAllOptions || (!isNativeDolbyVision && isPQ) }
    public var showHDRAndColorSection: Bool { showHDRControls || showSDRLUT || showHDRLUT }
    public var showSmoothMotion: Bool { !isExport && (isAllOptions || !isNativeDolbyVision) }
    public var showFrameInterpolation: Bool { !isExport }
    public var showMatchRefreshRate: Bool { !isExport && (isAllOptions || isExternalDisplay) }
    public var showDithering: Bool {
        if isExport && isGIF { return false }
        return isAllOptions || !isNativeDolbyVision
    }
    public var showAdaptiveQuality: Bool { !isExport }
    public var showNeuralModels: Bool { isAllOptions || !isNativeDolbyVision }
}
