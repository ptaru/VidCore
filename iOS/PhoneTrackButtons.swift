import SwiftUI
import VidCoreEngine

/// Control-bar menus on iOS/iPadOS: unified three-tab Tracks selector and optional Disc menu.
enum PhoneMenu: Hashable, Identifiable {
    case tracks, disc
    var id: Self { self }
}

/// Trailing control group (Tracks, Disc, AirPlay, PiP), kept apart from `PhoneTransport`
/// (which re-renders every frame) so open panels aren't rebuilt.
struct PhoneTrackButtons: View {
    let session: PhoneSession
    let compact: Bool
    @Binding var menu: PhoneMenu?
    let activity: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.prefersSheets) private var prefersSheets
    private var player: MediaPlayer { session.player }
    private var buttonWidth: CGFloat {
        compact ? PlayerControlsMetrics.portraitToolButtonWidth : PlayerControlsMetrics.toolButtonSize
    }
    private var buttonSpacing: CGFloat { compact ? 0 : PlayerControlsMetrics.toolSpacing }
    private var usesSheet: Bool { horizontalSizeClass == .regular && prefersSheets }
    private var usesPopover: Bool { horizontalSizeClass == .regular && !prefersSheets }
    private var hasDisc: Bool {
        session.discMenuActive || session.supportsDiscMenu || !session.discTitles.isEmpty
    }

    var body: some View {
        HStack(spacing: buttonSpacing) {
            if session.videoInfo != nil || player.decoder != nil {
                tracksButton
            }
            if hasDisc {
                discButton
            }
            if session.file?.isFileURL != false { airPlayButton }
            pictureInPictureButton
        }
        .buttonStyle(.playerControl)
    }

    private var tracksButton: some View {
        let isOpen = menu == .tracks
        let label = isOpen ? "Hide Tracks" : "Show Tracks"
        return icon(label, symbol: "slider.horizontal.3", isActive: isOpen) {
            menu = isOpen ? nil : .tracks
        }
    }

    private var discButton: some View {
        let shown = Binding(get: { menu == .disc }, set: { if !$0, menu == .disc { menu = nil } })
        return icon(PlaybackTool.disc.accessibilityLabel, symbol: PlaybackTool.disc.symbol()) {
            menu = menu == .disc ? nil : .disc
        }
        .sheet(isPresented: usesSheet ? shown : .constant(false)) { discContent }
        .popover(
            isPresented: usesSheet ? .constant(false) : shown,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: usesPopover ? .bottom : .top
        ) {
            discContent
        }
    }

    @ViewBuilder private var discContent: some View {
        let shown = Binding(get: { menu == .disc }, set: { if !$0 { menu = nil } })
        if usesPopover {
            DiscMenuPopover(viewModel: session, isPresented: shown)
                .tint(.accentColor)
                .frame(width: 380, height: 440)
        } else {
            DiscMenuPopover(viewModel: session, isPresented: shown)
                .padding(.top, 16)
                .tint(.accentColor)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .modifier(ReportsSheetTop(session: session))
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
    }

    private var airPlayButton: some View {
        ZStack {
            PlaybackToolGlyph(symbol: PlaybackTool.airPlay.symbol())
                .foregroundStyle(session.airPlay.isRouteActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
                .opacity(session.airPlay.isRoutePickerPressed ? PlayerControlButtonStyle.pressedOpacity : 1)
                .allowsHitTesting(false)
            PhoneRoutePickerButton(controller: session.airPlay)
        }
        .frame(width: buttonWidth, height: PlayerControlsMetrics.touchMinimum)
        .contentShape(Rectangle())
        .disabled(session.file == nil)
        .opacity(session.file == nil ? 0.4 : 1)
        .accessibilityLabel(PlaybackTool.airPlay.accessibilityLabel)
    }

    private var pictureInPictureButton: some View {
        let pip = session.pictureInPicture
        let active = pip.isActive
        let canToggle = pip.canToggle && !session.airPlay.isActive && !session.airPlay.isPreparing
        return icon(active ? "Exit Picture in Picture" : "Enter Picture in Picture",
                    symbol: active ? "pip.exit" : PlaybackTool.pictureInPicture.symbol()) {
            pip.toggle()
        }
        .disabled(!canToggle)
        .opacity(canToggle ? 1 : 0.4)
    }

    private func icon(_ name: String, symbol: String, isActive: Bool = false, action: @escaping () -> Void) -> some View {
        Button { activity(); action() } label: {
            PlaybackToolGlyph(symbol: symbol)
                .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .frame(width: buttonWidth, height: PlayerControlsMetrics.touchMinimum)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(name)
    }
}
