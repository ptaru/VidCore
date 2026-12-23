import SwiftUI

enum PlayerControlsMetrics {
    /// Mac's default panel width; also the iPad and landscape-phone cap.
    static let defaultWidth: CGFloat = 500
    static let cornerRadius: CGFloat = 12
    static let horizontalPadding: CGFloat = 14
    static let topPadding: CGFloat = 10
    static let bottomPadding: CGFloat = 14
    static let rowSpacing: CGFloat = 8
    static let rowGap: CGFloat = 12
    /// Layout heights of the two Mac-style rows. Touch areas may extend beyond them.
    static let transportRowHeight: CGFloat = 36
    static let timelineRowHeight: CGFloat = 16
    static let timelineSpacing: CGFloat = 10

    static let volumeIconSize: CGFloat = 24
    static let volumeSpacing: CGFloat = 6
    static let volumeSliderWidth: CGFloat = 88

    static let toolGlyphSize: CGFloat = 14
    static let toolButtonSize: CGFloat = 28
    static let toolSpacing: CGFloat = 2
    static var toolItemWidth: CGFloat { toolButtonSize + toolSpacing }

    static let touchMinimum: CGFloat = 44
    /// Clearance below the top edge for on-player notices, compare labels and debug overlays.
    static let topOverlayInset: CGFloat = 54

    static let portraitCornerRadius: CGFloat = 26
    static let portraitHorizontalPadding: CGFloat = 16
    static let portraitTopPadding: CGFloat = 6
    static let portraitBottomPadding: CGFloat = 8
    static let portraitRowSpacing: CGFloat = 4
    static let portraitToolButtonWidth: CGFloat = 38
}

/// Geometry of the transport cluster; touch forms keep a 44-point hit area.
struct PlaybackTransportStyle {
    let spacing: CGFloat
    let sideGlyphSize: CGFloat
    let playGlyphSize: CGFloat
    let sideFrame: CGFloat
    let playFrame: CGFloat
    let minimumHitSize: CGFloat?

    static let bar = PlaybackTransportStyle(
        spacing: 14, sideGlyphSize: 18, playGlyphSize: 26,
        sideFrame: 28, playFrame: 36, minimumHitSize: nil)

    static let touchBar = PlaybackTransportStyle(
        spacing: 2, sideGlyphSize: 18, playGlyphSize: 26,
        sideFrame: 28, playFrame: 36, minimumHitSize: PlayerControlsMetrics.touchMinimum)

    static let portrait = PlaybackTransportStyle(
        spacing: 32, sideGlyphSize: 26, playGlyphSize: 36,
        sideFrame: 44, playFrame: 44, minimumHitSize: PlayerControlsMetrics.touchMinimum)
}
