import SwiftUI
import VidCoreEngine

/// Mac control bar popovers; popovers on regular-width iPad, sheets on iPhone.
enum PhoneMenu: Hashable, Identifiable {
    case video, audio, subtitles, disc
    var id: Self { self }
}

/// Mac bar's trailing group (Video, Audio, Subtitles, Disc, AirPlay, PiP), kept apart from
/// `PhoneTransport` (which re-renders every frame) so open popovers aren't rebuilt.
struct PhoneTrackButtons: View {
    let session: PhoneSession
    let compact: Bool
    @Binding var menu: PhoneMenu?
    @Binding var subtitleAppearanceOpen: Bool
    let activity: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var player: MediaPlayer { session.player }
    /// Hit areas stay 44 points tall; landscape uses the Mac's 28-point frames, portrait
    /// tightens width for six tools beside the volume bar.
    private var buttonWidth: CGFloat {
        compact ? PlayerControlsMetrics.portraitToolButtonWidth : PlayerControlsMetrics.toolButtonSize
    }
    private var buttonSpacing: CGFloat { compact ? 0 : PlayerControlsMetrics.toolSpacing }
    @Environment(\.prefersSheets) private var prefersSheets
    /// Regular width that is too short for the popover.
    private var usesSheet: Bool { horizontalSizeClass == .regular && prefersSheets }
    private var usesPopover: Bool { horizontalSizeClass == .regular && !prefersSheets }

    var body: some View {
        HStack(spacing: buttonSpacing) {
            ForEach(session.playbackTools, id: \.self) { tool in
                view(for: tool)
            }
        }
        .buttonStyle(.playerControl)
    }

    @ViewBuilder private func view(for tool: PlaybackTool) -> some View {
        switch tool {
        case .video:
            button(.video, tool, symbol: tool.symbol())
                .disabled(player.isSwitchingVideoTrack)
        case .audio:
            button(.audio, tool, symbol: tool.symbol())
        case .subtitles:
            button(.subtitles, tool, symbol: tool.symbol(hasSelectedSubtitle: session.hasSelectedSubtitle))
        case .disc:
            button(.disc, tool, symbol: tool.symbol())
        case .airPlay:
            airPlayButton
        case .pictureInPicture:
            pictureInPictureButton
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

    private func button(_ item: PhoneMenu, _ tool: PlaybackTool, symbol: String) -> some View {
        let shown = Binding(get: { menu == item }, set: { if !$0, menu == item { menu = nil } })
        return icon(tool.accessibilityLabel, symbol: symbol) { menu = menu == item ? nil : item }
            // A popover in regular width adapts to a sheet only in compact width, so a short player asks for one.
            .sheet(isPresented: usesSheet ? shown : .constant(false)) { menuContent(item) }
            .popover(
                isPresented: usesSheet ? .constant(false) : shown,
                attachmentAnchor: .rect(.bounds),
                arrowEdge: usesPopover ? .bottom : .top
            ) {
                menuContent(item)
            }
    }

    @ViewBuilder private func menuContent(_ item: PhoneMenu) -> some View {
        if usesPopover {
            content(item)
                // The player chrome is tinted white; switches and buttons here need the default.
                .tint(.accentColor)
                .frame(width: 380, height: item == .disc ? 440 : 520)
        } else {
            content(item)
                // The player chrome is tinted white; switches and buttons here need the default.
                .tint(.accentColor)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents(item == .subtitles && subtitleAppearanceOpen ? [.medium] : [.medium, .large])
                .presentationDragIndicator(.visible)
                // Scrolling moves the content; the grabber still resizes the sheet.
                .presentationContentInteraction(.scrolls)
                .modifier(ReportsSheetTop(session: session))
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
    }

    @ViewBuilder private func content(_ item: PhoneMenu) -> some View {
        let shown = Binding(get: { menu == item }, set: { if !$0 { menu = nil } })
        switch item {
        case .video:
            PhoneVideoPopover(session: session, isPresented: shown)
        case .audio:
            AudioTrackMenu(viewModel: session, isPresented: shown)
        case .subtitles:
            SubtitleTrackMenu(viewModel: session, isPresented: shown, isAppearanceOpen: $subtitleAppearanceOpen)
        case .disc:
            DiscMenuPopover(viewModel: session, isPresented: shown)
                .padding(.top, 16)
        }
    }

    private func icon(_ name: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button { activity(); action() } label: {
            PlaybackToolGlyph(symbol: symbol)
                .frame(width: buttonWidth, height: PlayerControlsMetrics.touchMinimum)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(name)
    }
}

/// Mac Video popover: Tracks, Adjustments and Processing.
struct PhoneVideoPopover: View {
    let session: PhoneSession
    @Binding var isPresented: Bool
    @State private var panel = Panel.tracks

    private enum Panel: Hashable {
        case tracks
        case page(VideoAdjustmentsView.Page)
    }

    var body: some View {
        let hasMultipleTracks = session.videoTracks.count > 1
        // Without other tracks to pick, the Tracks tab is hidden and Adjustments shows first.
        let shown = panel == .tracks && !hasMultipleTracks ? .page(.adjustments) : panel
        VStack(spacing: 0) {
            Picker("Video Panel", selection: Binding(get: { shown }, set: { panel = $0 })) {
                if hasMultipleTracks {
                    Text("Tracks").tag(Panel.tracks)
                }
                ForEach(VideoAdjustmentsView.Page.allCases, id: \.self) { page in
                    Text(page.rawValue).tag(Panel.page(page))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.top, 20)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            Divider()
            switch shown {
            case .tracks:
                VideoTrackMenu(viewModel: session, isPresented: $isPresented)
                Spacer(minLength: 0)
            case .page(let page):
                VideoAdjustmentsView(player: session.player, viewModel: session, page: page)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
