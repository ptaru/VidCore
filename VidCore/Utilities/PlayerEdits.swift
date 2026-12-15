import Foundation
import VidCoreEngine

/// Everything Undo covers: trim, picture and geometry edits, video track and sync delays.
/// Viewing aids (A/B), display calibration and playback-only stages are excluded.
struct PlayerEdits: Equatable, Sendable {
    /// Sync offsets are undoable but not saved/exported, so they never make the file edited.
    struct Delays: Equatable, Sendable {
        var audio = 0.0
        var subtitle = 0.0
        var secondarySubtitle = 0.0
    }

    var editRange: ClosedRange<Double>?
    var geometry = VideoGeometryOverrides()
    var picture = VideoPictureAdjustments()
    /// The video stream shown, which saves and exports write.
    var videoTrackID: Int?
    var delays = Delays()

    func changesSameOutput(as other: PlayerEdits) -> Bool {
        editRange == other.editRange && geometry == other.geometry && picture == other.picture
            && videoTrackID == other.videoTrackID
    }

    /// Whether an export run with `exported` actually wrote these edits (relative to `baseline`).
    func matches(exported: ExportSettings, baseline: PlayerEdits, duration: Double) -> Bool {
        guard exported.container != .gif else { return false }
        guard exported.range == ExportSettings.effectiveTrimSelection(editRange, duration: duration) else { return false }
        if exported.videoCodec == .copy {
            return picture == baseline.picture
                && geometry == geometry.orientation
                && exported.geometry == geometry
        }
        return exported.geometry == geometry
            && PlayerEdits.editable(exported.picture) == picture
    }

    static func editable(_ adjustments: VideoPictureAdjustments) -> VideoPictureAdjustments {
        var picture = adjustments
        let neutral = VideoProcessingSettings()
        picture.comparison = .off
        picture.processing.sdrLUT = neutral.sdrLUT
        picture.processing.hdrLUT = neutral.hdrLUT
        picture.processing.toneMapping = neutral.toneMapping
        picture.processing.hdrTargetPeakNits = neutral.hdrTargetPeakNits
        // Playback-only stages: exports never run them.
        picture.processing.superResolution = neutral.superResolution
        picture.processing.smoothMotion = neutral.smoothMotion
        picture.processing.frameInterpolation = neutral.frameInterpolation
        picture.processing.matchDisplayRefreshRate = neutral.matchDisplayRefreshRate
        picture.processing.adaptiveQuality = neutral.adaptiveQuality
        return picture
    }

    /// These edits' picture, keeping `current`'s comparison and display calibration.
    func applying(to current: VideoPictureAdjustments) -> VideoPictureAdjustments {
        var adjusted = picture
        adjusted.comparison = current.comparison
        adjusted.processing.sdrLUT = current.processing.sdrLUT
        adjusted.processing.hdrLUT = current.processing.hdrLUT
        adjusted.processing.toneMapping = current.processing.toneMapping
        adjusted.processing.hdrTargetPeakNits = current.processing.hdrTargetPeakNits
        adjusted.processing.superResolution = current.processing.superResolution
        adjusted.processing.smoothMotion = current.processing.smoothMotion
        adjusted.processing.frameInterpolation = current.processing.frameInterpolation
        adjusted.processing.matchDisplayRefreshRate = current.processing.matchDisplayRefreshRate
        adjusted.processing.adaptiveQuality = current.processing.adaptiveQuality
        return adjusted
    }

    static func actionName(from old: PlayerEdits, to new: PlayerEdits) -> String {
        if old.editRange != new.editRange { return new.editRange == nil ? "Remove Trim" : "Trim" }
        if old.geometry.rotationQuarterTurns != new.geometry.rotationQuarterTurns { return "Rotate" }
        if old.geometry.flipHorizontal != new.geometry.flipHorizontal
            || old.geometry.flipVertical != new.geometry.flipVertical { return "Flip" }
        if old.geometry != new.geometry { return "Framing" }
        if old.videoTrackID != new.videoTrackID { return "Video Track" }
        if old.delays.audio != new.delays.audio { return "Audio Delay" }
        if old.delays != new.delays { return "Subtitle Delay" }
        if old.picture.processing != new.picture.processing { return "Processing" }
        return "Picture Adjustment"
    }
}
