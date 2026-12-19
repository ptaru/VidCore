// UserDefaults keys and typed accessors for Settings. These are defaults for player windows;
// open windows follow changes except options changed in that window.

import AppKit
import VidCoreEngine

enum Preferences {
    enum Key {
        static let resumePlayback = "resumePlayback"
        static let rememberVolume = "rememberVolume"
        static let doubleClickToFullScreen = "doubleClickToFullScreen"
        static let singleClickToPause = "singleClickToPause"
        static let pinchAction = "pinchAction"
        static let showTimelinePreviews = "showTimelinePreviews"
        static let volume = "playbackVolume"
        static let newWindowSize = "newWindowSize"
        static let lockAspectRatio = "lockWindowAspectRatio"
        static let warnAboutUnsavedEdits = "warnAboutUnsavedEdits"
        static let windowWidth = "playerWindowWidth"
        static let windowHeight = "playerWindowHeight"
        static let playlistEndAction = "playlistEndAction"
        static let showUpNext = "playlistShowUpNext"
        static let openFilesAsPlaylist = "openFilesAsPlaylist"
        static let playlistNavigationButtons = "playlistNavigationButtons"
        static let playlistSidebarWidth = "playlistSidebarWidth"
        /// The playlist sits beside the video, widening the window, instead of floating over it.
        static let playlistSidebarPinned = "playlistSidebarPinned"
        /// Last selected tab in the trailing Tracks sidebar.
        static let trackSidebarTab = "trackSidebarTab"

        static let deinterlaceMode = "defaultDeinterlaceMode"
        static let deinterlaceRate = "defaultDeinterlaceRate"
        static let deinterlaceInterpolation = "defaultDeinterlaceInterpolation"
        static let deinterlaceDominance = "defaultFieldDominance"
        static let hardwareDecodeH264 = "hardwareDecodeH264"
        static let hardwareDecodeHEVC = "hardwareDecodeHEVC"
        static let hardwareDecodeVP9 = "hardwareDecodeVP9"
        static let hardwareDecodeAV1 = "hardwareDecodeAV1"
        static let hardwareDecodeProRes = "hardwareDecodeProRes"
        static let hardwareDecodeMPEG2 = "hardwareDecodeMPEG2"
        static let hardwareDecodeExportH264 = "hardwareDecodeExportH264"
        static let hardwareDecodeExportHEVC = "hardwareDecodeExportHEVC"
        static let hardwareDecodeExportVP9 = "hardwareDecodeExportVP9"
        static let hardwareDecodeExportAV1 = "hardwareDecodeExportAV1"
        static let hardwareDecodeExportProRes = "hardwareDecodeExportProRes"
        static let hardwareDecodeExportMPEG2 = "hardwareDecodeExportMPEG2"
        static let hardwareEncodeH264 = "hardwareEncodeH264"
        static let hardwareEncodeHEVC = "hardwareEncodeHEVC"
        static let hardwareEncodeProRes = "hardwareEncodeProRes"
        static let nativeMatroskaDemuxing = NativeMatroskaDemuxing.preferenceKey

        static let chromaUpscaler = "defaultChromaUpscaler"
        static let upscaler = "defaultUpscaler"
        static let downscaler = "defaultDownscaler"
        static let linearLightDownscaling = "defaultLinearLightDownscaling"
        static let antiRinging = "defaultAntiRinging"
        static let deband = "defaultDeband"
        static let dither = "defaultDither"
        static let dynamicPeakDetection = "defaultDynamicPeakDetection"
        static let adaptiveQuality = "defaultAdaptiveProcessingQuality"
        static let userShaders = "defaultUserShaders"
        static let superResolution = "defaultSuperResolution"
        static let sharpen = "defaultSharpen"
        static let deblock = "defaultDeblock"
        static let denoise = "defaultDenoise"
        static let toneMapping = "defaultHDRToneMapping"
        static let gamutCompression = "defaultGamutCompression"
        static let sdrLUT = "defaultSDRLUT"
        static let hdrLUT = "defaultHDRLUT"
        static let smoothMotion = "defaultSmoothMotion"
        static let frameInterpolation = "defaultFrameInterpolation"
        static let cropBlackBars = "defaultCropBlackBars"
        static let blackBars = "defaultBlackBars"
        static let processing = "defaultProcessing"
        /// One key per option, from before processing settings were stored whole.
        static let legacyProcessing = [
            chromaUpscaler, upscaler, downscaler, linearLightDownscaling, antiRinging, deband, dither,
            dynamicPeakDetection, adaptiveQuality, userShaders, superResolution, sharpen, deblock,
            denoise, toneMapping, gamutCompression, sdrLUT, hdrLUT, smoothMotion, frameInterpolation,
            cropBlackBars, blackBars,
        ]
        static let processingProfiles = "processingProfiles"
        static let displayCalibrations = "displayCalibrations"

        static func subtitleScale(secondary: Bool) -> String { secondary ? "secondarySubtitleScale" : "subtitleScale" }
        static func subtitlePosition(secondary: Bool) -> String { secondary ? "secondarySubtitlePosition" : "subtitlePosition" }
        static func subtitleFont(secondary: Bool) -> String { secondary ? "secondarySubtitleFont" : "subtitleFont" }
        static func subtitleFontWeight(secondary: Bool) -> String { secondary ? "secondarySubtitleFontWeight" : "subtitleFontWeight" }
        static func subtitleTextColor(secondary: Bool) -> String { secondary ? "secondarySubtitleTextColor" : "subtitleTextColor" }
        static func subtitleTextOpacity(secondary: Bool) -> String { secondary ? "secondarySubtitleTextOpacity" : "subtitleTextOpacity" }
        static func subtitleBackgroundColor(secondary: Bool) -> String { secondary ? "secondarySubtitleBackgroundColor" : "subtitleBackgroundColor" }
        static func subtitleBackgroundOpacity(secondary: Bool) -> String { secondary ? "secondarySubtitleBackgroundOpacity" : "subtitleBackgroundOpacity" }
        static func subtitleEdgeStyle(secondary: Bool) -> String { secondary ? "secondarySubtitleEdgeStyle" : "subtitleEdgeStyle" }

        static let includeSubtitlesInScreenshots = "includeSubtitlesInScreenshots"
        static let subtitleOCRAccuracy = SubtitleOCRAccuracy.preferenceKey

        /// AirPlay options removed when HLS began offering every variant, plus the delivery
        /// choice; cleared from stored settings at launch.
        static let retiredAirPlayOptions = [
            "airPlayStreamCopy", "airPlayMaximumBitRate", "airPlayVideoCodec", "airPlayConvertHDRToSDR",
            "airPlayDelivery", airPlayEncodedFallbacks,
        ]
        /// Off offered the original alone; folded into the ladder by `migrateAirPlayFallbacks`.
        static let airPlayEncodedFallbacks = "airPlayEncodedFallbacks"
        static let airPlayWarmFallback = "airPlayWarmFallback"
        /// The re-encoded variant ladder as JSON; absent for the standard ladder.
        static let airPlayLadder = "airPlayLadder"
        static let airPlay = [airPlayWarmFallback, airPlayLadder]

        /// Keys each Settings pane's Restore Defaults clears.
        static let general = [
            resumePlayback, rememberVolume, doubleClickToFullScreen, singleClickToPause,
            pinchAction, showTimelinePreviews, newWindowSize, lockAspectRatio, warnAboutUnsavedEdits,
            playlistEndAction, showUpNext, openFilesAsPlaylist, playlistNavigationButtons,
        ]
        static let video = [
            hardwareDecodeH264, hardwareDecodeHEVC, hardwareDecodeVP9, hardwareDecodeAV1,
            hardwareDecodeProRes, hardwareDecodeMPEG2,
            hardwareDecodeExportH264, hardwareDecodeExportHEVC, hardwareDecodeExportVP9,
            hardwareDecodeExportAV1, hardwareDecodeExportProRes, hardwareDecodeExportMPEG2,
            hardwareEncodeH264, hardwareEncodeHEVC, hardwareEncodeProRes,
            deinterlaceMode, deinterlaceRate, deinterlaceInterpolation, deinterlaceDominance,
            nativeMatroskaDemuxing,
        ]
        static func subtitles(secondary: Bool) -> [String] {
            [
                subtitleScale(secondary: secondary), subtitlePosition(secondary: secondary),
                subtitleFont(secondary: secondary), subtitleFontWeight(secondary: secondary),
                subtitleTextColor(secondary: secondary), subtitleTextOpacity(secondary: secondary),
                subtitleBackgroundColor(secondary: secondary), subtitleBackgroundOpacity(secondary: secondary),
                subtitleEdgeStyle(secondary: secondary),
            ]
        }
    }

    /// Removes `keys`, so each reads as its registered default again.
    static func reset(_ keys: [String]) {
        for key in keys { defaults.removeObject(forKey: key) }
    }

    private static var defaults: UserDefaults { .standard }

    static var airPlayWarmsEncodedFallback: Bool {
        defaults.bool(forKey: Key.airPlayWarmFallback)
    }

    /// The ladder the user set; the standard one when none is stored or it can't be read.
    static var airPlayLadder: AirPlayLadder {
        get {
            defaults.data(forKey: Key.airPlayLadder)
                .flatMap { try? JSONDecoder().decode(AirPlayLadder.self, from: $0) } ?? .standard
        }
        set {
            if newValue.isStandard {
                defaults.removeObject(forKey: Key.airPlayLadder)
            } else if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Key.airPlayLadder)
            }
        }
    }

    /// A ladder of just the original for those who had turned re-encoded versions off.
    private static func migrateAirPlayFallbacks() {
        guard defaults.object(forKey: Key.airPlayEncodedFallbacks) as? Bool == false,
              defaults.object(forKey: Key.airPlayLadder) == nil else { return }
        airPlayLadder = AirPlayLadder(rungs: [AirPlayLadderRung(codec: .original)])
    }

    static func register() {
        migrateAirPlayFallbacks()
        reset(Key.retiredAirPlayOptions)
        defaults.removeObject(forKey: "recentFilePaths")
        defaults.register(defaults: [
            Key.resumePlayback: true,
            Key.airPlayWarmFallback: true,
            Key.rememberVolume: true,
            Key.doubleClickToFullScreen: true,
            Key.singleClickToPause: false,
            Key.pinchAction: PinchAction.resizeWindow.rawValue,
            Key.showTimelinePreviews: true,
            Key.lockAspectRatio: true,
            Key.warnAboutUnsavedEdits: false,
            Key.newWindowSize: NewWindowSize.standard.rawValue,
            Key.playlistEndAction: PlaylistEndAction.playNextInFolder.rawValue,
            Key.showUpNext: true,
            Key.openFilesAsPlaylist: true,
            Key.playlistNavigationButtons: PlaylistNavigationButtons.hidden.rawValue,
            Key.volume: 1.0,
            Key.deinterlaceMode: VideoDeinterlaceMode.automatic.rawValue,
            Key.deinterlaceRate: VideoDeinterlaceRate.field.rawValue,
            Key.deinterlaceInterpolation: VideoDeinterlaceInterpolation.sharp.rawValue,
            Key.deinterlaceDominance: VideoFieldDominance.automatic.rawValue,
            Key.hardwareDecodeH264: true,
            Key.hardwareDecodeHEVC: true,
            Key.hardwareDecodeVP9: true,
            Key.hardwareDecodeAV1: true,
            Key.hardwareDecodeProRes: true,
            Key.hardwareDecodeMPEG2: false,
            Key.hardwareDecodeExportH264: true,
            Key.hardwareDecodeExportHEVC: true,
            Key.hardwareDecodeExportVP9: false,
            Key.hardwareDecodeExportAV1: true,
            Key.hardwareDecodeExportProRes: true,
            Key.hardwareDecodeExportMPEG2: false,
            Key.hardwareEncodeH264: true,
            Key.hardwareEncodeHEVC: true,
            Key.hardwareEncodeProRes: true,
            Key.nativeMatroskaDemuxing: true,
            Key.subtitleScale(secondary: false): 1.0,
            Key.subtitlePosition(secondary: false): 0.0,
            Key.subtitleTextOpacity(secondary: false): 1.0,
            Key.subtitleBackgroundOpacity(secondary: false): 0.6,
            Key.subtitleScale(secondary: true): 1.0,
            Key.subtitlePosition(secondary: true): 1.0,
            Key.subtitleTextOpacity(secondary: true): 1.0,
            Key.subtitleBackgroundOpacity(secondary: true): 0.6,
            Key.includeSubtitlesInScreenshots: true,
            Key.subtitleOCRAccuracy: SubtitleOCRAccuracy.fast.rawValue,
        ])
    }

    static var resumePlayback: Bool { defaults.bool(forKey: Key.resumePlayback) }

    static var playlistEndAction: PlaylistEndAction {
        defaults.string(forKey: Key.playlistEndAction).flatMap(PlaylistEndAction.init(rawValue:)) ?? .playNextInFolder
    }
    static var showsUpNext: Bool { defaults.bool(forKey: Key.showUpNext) }
    static var opensFilesAsPlaylist: Bool { defaults.bool(forKey: Key.openFilesAsPlaylist) }

    static var lockAspectRatio: Bool { defaults.bool(forKey: Key.lockAspectRatio) }
    /// Off makes windows behave as a player: edits never mark a window edited or ask to be saved.
    static var warnAboutUnsavedEdits: Bool { defaults.bool(forKey: Key.warnAboutUnsavedEdits) }

    static var newWindowSize: NewWindowSize {
        defaults.string(forKey: Key.newWindowSize).flatMap(NewWindowSize.init(rawValue:)) ?? .standard
    }

    /// Content size new player windows fit the video into, when window size is remembered.
    static var rememberedWindowSize: NSSize? {
        let width = defaults.double(forKey: Key.windowWidth)
        let height = defaults.double(forKey: Key.windowHeight)
        guard newWindowSize == .last, width > 0, height > 0 else { return nil }
        return NSSize(width: width, height: height)
    }

    static func recordWindowSize(_ size: NSSize) {
        guard newWindowSize == .last, size.width > 0, size.height > 0 else { return }
        defaults.set(Double(size.width), forKey: Key.windowWidth)
        defaults.set(Double(size.height), forKey: Key.windowHeight)
    }

    /// Volume gain for new windows, or nil when volume is not remembered.
    static var initialVolume: Double? {
        defaults.bool(forKey: Key.rememberVolume) ? defaults.double(forKey: Key.volume) : nil
    }

    static func recordVolume(_ volume: Double) {
        guard defaults.bool(forKey: Key.rememberVolume) else { return }
        defaults.set(volume, forKey: Key.volume)
    }

    static var deinterlace: VideoDeinterlaceSettings {
        var settings = VideoDeinterlaceSettings()
        func value<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
            defaults.string(forKey: key).flatMap(T.init(rawValue:)) ?? fallback
        }
        settings.mode = value(Key.deinterlaceMode, settings.mode)
        settings.rate = value(Key.deinterlaceRate, settings.rate)
        settings.interpolation = value(Key.deinterlaceInterpolation, settings.interpolation)
        settings.dominance = value(Key.deinterlaceDominance, settings.dominance)
        return settings
    }

    /// Default processing settings stored whole so every option is kept. Legacy one-key-per-option
    /// settings are read once and replaced on write.
    static var processing: VideoProcessingSettings {
        if let data = defaults.data(forKey: Key.processing),
           let settings = try? JSONDecoder().decode(VideoProcessingSettings.self, from: data) {
            return settings
        }
        return legacyProcessing
    }

    static func setProcessing(_ settings: VideoProcessingSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Key.processing)
        for key in Key.legacyProcessing { defaults.removeObject(forKey: key) }
    }

    private static var legacyProcessing: VideoProcessingSettings {
        var settings = VideoProcessingSettings()
        func value<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
            defaults.string(forKey: key).flatMap(T.init(rawValue:)) ?? fallback
        }
        func flag(_ key: String, _ fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }
        settings.chromaUpscaler = value(Key.chromaUpscaler, settings.chromaUpscaler)
        settings.upscaler = value(Key.upscaler, settings.upscaler)
        settings.downscaler = value(Key.downscaler, settings.downscaler)
        settings.linearLightDownscaling = flag(Key.linearLightDownscaling, settings.linearLightDownscaling)
        settings.antiRinging = flag(Key.antiRinging, settings.antiRinging)
        settings.deband = value(Key.deband, settings.deband)
        settings.dither = value(Key.dither, settings.dither)
        settings.dynamicPeakDetection = flag(Key.dynamicPeakDetection, settings.dynamicPeakDetection)
        settings.adaptiveQuality = flag(Key.adaptiveQuality, settings.adaptiveQuality)
        settings.userShaders = defaults.stringArray(forKey: Key.userShaders) ?? []
        settings.superResolution = flag(Key.superResolution, settings.superResolution)
        settings.sharpen = value(Key.sharpen, settings.sharpen)
        settings.deblock = value(Key.deblock, settings.deblock)
        settings.denoise = value(Key.denoise, settings.denoise)
        settings.toneMapping = value(Key.toneMapping, settings.toneMapping)
        settings.gamutCompression = flag(Key.gamutCompression, settings.gamutCompression)
        settings.sdrLUT = defaults.string(forKey: Key.sdrLUT).flatMap { $0.isEmpty ? nil : $0 }
        settings.hdrLUT = defaults.string(forKey: Key.hdrLUT).flatMap { $0.isEmpty ? nil : $0 }
        settings.smoothMotion = flag(Key.smoothMotion, settings.smoothMotion)
        settings.frameInterpolation = flag(Key.frameInterpolation, settings.frameInterpolation)
        settings.blackBars = defaults.string(forKey: Key.blackBars).flatMap(BlackBarMode.init(rawValue:))
            ?? (flag(Key.cropBlackBars, false) ? .crop : settings.blackBars)
        return settings
    }

    /// Processing profiles, in the order their rules are checked.
    static var processingProfiles: [VideoProcessingProfile] {
        guard let data = defaults.data(forKey: Key.processingProfiles) else { return [] }
        return (try? JSONDecoder().decode([VideoProcessingProfile].self, from: data)) ?? []
    }

    static func setProcessingProfiles(_ profiles: [VideoProcessingProfile]) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: Key.processingProfiles)
    }

    static var displayCalibrations: [DisplayCalibration] {
        guard let data = defaults.data(forKey: Key.displayCalibrations) else { return [] }
        return (try? JSONDecoder().decode([DisplayCalibration].self, from: data)) ?? []
    }

    static func setDisplayCalibrations(_ calibrations: [DisplayCalibration]) {
        let nonEmpty = calibrations.filter { !$0.isEmpty }
        guard let data = try? JSONEncoder().encode(nonEmpty) else { return }
        defaults.set(data, forKey: Key.displayCalibrations)
    }

    static func calibration(forDisplayID id: String) -> DisplayCalibration? {
        displayCalibrations.first { $0.displayID == id }
    }

    static func subtitleAppearance(secondary: Bool) -> SubtitleAppearance {
        var appearance = SubtitleAppearance(
            scale: defaults.double(forKey: Key.subtitleScale(secondary: secondary)),
            position: defaults.double(forKey: Key.subtitlePosition(secondary: secondary)),
            font: defaults.string(forKey: Key.subtitleFont(secondary: secondary))
        )
        if let rawWeight = defaults.string(forKey: Key.subtitleFontWeight(secondary: secondary)),
           let weight = SubtitleFontWeight(rawValue: rawWeight) {
            appearance.fontWeight = weight
        }
        if let data = defaults.data(forKey: Key.subtitleTextColor(secondary: secondary)),
           let color = try? JSONDecoder().decode(SubtitleColor.self, from: data) {
            appearance.textColor = color
        }
        if defaults.object(forKey: Key.subtitleTextOpacity(secondary: secondary)) != nil {
            appearance.textOpacity = defaults.double(forKey: Key.subtitleTextOpacity(secondary: secondary))
        }
        if let data = defaults.data(forKey: Key.subtitleBackgroundColor(secondary: secondary)),
           let color = try? JSONDecoder().decode(SubtitleColor.self, from: data) {
            appearance.backgroundColor = color
        }
        if defaults.object(forKey: Key.subtitleBackgroundOpacity(secondary: secondary)) != nil {
            appearance.backgroundOpacity = defaults.double(forKey: Key.subtitleBackgroundOpacity(secondary: secondary))
        }
        if let rawEdge = defaults.string(forKey: Key.subtitleEdgeStyle(secondary: secondary)),
           let edge = SubtitleEdgeStyle(rawValue: rawEdge) {
            appearance.edgeStyle = edge
        }
        return appearance
    }

    static func setSubtitleAppearance(_ appearance: SubtitleAppearance, secondary: Bool) {
        defaults.set(appearance.scale, forKey: Key.subtitleScale(secondary: secondary))
        defaults.set(appearance.position, forKey: Key.subtitlePosition(secondary: secondary))
        defaults.set(appearance.font, forKey: Key.subtitleFont(secondary: secondary))
        defaults.set(appearance.fontWeight.rawValue, forKey: Key.subtitleFontWeight(secondary: secondary))
        if let data = try? JSONEncoder().encode(appearance.textColor) {
            defaults.set(data, forKey: Key.subtitleTextColor(secondary: secondary))
        }
        defaults.set(appearance.textOpacity, forKey: Key.subtitleTextOpacity(secondary: secondary))
        if let data = try? JSONEncoder().encode(appearance.backgroundColor) {
            defaults.set(data, forKey: Key.subtitleBackgroundColor(secondary: secondary))
        }
        defaults.set(appearance.backgroundOpacity, forKey: Key.subtitleBackgroundOpacity(secondary: secondary))
        defaults.set(appearance.edgeStyle.rawValue, forKey: Key.subtitleEdgeStyle(secondary: secondary))
    }
}

/// What a two-finger pinch on the trackpad does over the player.
enum PinchAction: String, CaseIterable {
    case resizeWindow
    case fullScreen
    case none

    var label: String {
        switch self {
        case .resizeWindow: "Resize window"
        case .fullScreen: "Toggle full screen"
        case .none: "Nothing"
        }
    }
}

enum NewWindowSize: String, CaseIterable {
    /// The default window size, reshaped to the video's aspect ratio.
    case standard
    /// One video pixel per point, scaled down to fit the screen.
    case video
    /// The size the user last resized a player window to.
    case last

    var label: String {
        switch self {
        case .standard: "Default size"
        case .video: "Video size"
        case .last: "Last window size"
        }
    }
}

/// What a window does when its last playlist item, or a lone file, ends.
enum PlaylistEndAction: String, CaseIterable, Identifiable {
    case stop
    case playNextInFolder

    var id: Self { self }

    var title: String {
        switch self {
        case .stop: "Stop"
        case .playNextInFolder: "Play next file in folder"
        }
    }
}

/// How Previous and Next buttons appear in the playback controls during a playlist.
enum PlaylistNavigationButtons: String, CaseIterable, Identifiable {
    case hidden
    case besideSkip
    case replaceSkip

    var id: Self { self }

    var title: String {
        switch self {
        case .hidden: "Don’t show"
        case .besideSkip: "Show beside skip buttons"
        case .replaceSkip: "Replace skip buttons"
        }
    }
}
