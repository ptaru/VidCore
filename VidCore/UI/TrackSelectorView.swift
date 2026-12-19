import SwiftUI
import VidCoreEngine

struct TrackSelectorView<AirPlay: View, PictureInPicture: View>: View {
    private enum Tool: CaseIterable, Hashable {
        case playlist
        case airPlay
        case pictureInPicture
        case tracks
        case disc

        /// Fold order when the row is short: least used first, the disc's controls last.
        static var foldOrder: [Tool] {
            [.pictureInPicture, .airPlay, .playlist, .tracks, .disc]
        }
    }

    @Bindable var viewModel: PlayerViewModel
    @Bindable var context: PlayerWindowContext
    @Binding var isMenuPresented: Bool
    /// The width the buttons may use; those that don't fit move into More. Nil shows them all.
    var availableWidth: CGFloat?
    @ViewBuilder var airPlay: () -> AirPlay
    @ViewBuilder var pictureInPicture: () -> PictureInPicture
    @State private var isDiscPresented = false
    @State private var isMorePresented = false

    private var hasDisc: Bool {
        viewModel.discMenuActive || viewModel.supportsDiscMenu || !viewModel.discTitles.isEmpty
    }

    private var items: [Tool] {
        Tool.allCases.filter { tool in
            switch tool {
            case .playlist:
                return context.playlist.isActive
            case .tracks:
                return viewModel.videoInfo != nil || viewModel.player.decoder != nil
            case .disc:
                return hasDisc
            case .airPlay, .pictureInPicture:
                return true
            }
        }
    }

    /// Buttons that move into More so the rest plus More fit the available width.
    private var folded: Set<Tool> {
        let items = items
        guard let availableWidth, CGFloat(items.count) * PlayerControlsMetrics.toolItemWidth > availableWidth else { return [] }
        let fitting = max(0, Int(availableWidth / PlayerControlsMetrics.toolItemWidth) - 1)  // Leave room for More.
        let foldCount = items.count - fitting
        return Set(Tool.foldOrder.filter(items.contains).prefix(foldCount))
    }

    var body: some View {
        let items = items
        let folded = folded
        HStack(spacing: PlayerControlsMetrics.toolSpacing) {
            ForEach(items.filter { !folded.contains($0) }, id: \.self) { item in
                view(for: item)
            }
            if !folded.isEmpty {
                moreButton(items.filter(folded.contains))
            }
        }
        .onChange(of: isDiscPresented) { _, open in
            isMenuPresented = open || isMorePresented
        }
        .onChange(of: isMorePresented) { _, open in
            isMenuPresented = open || isDiscPresented
        }
        .onChange(of: isMenuPresented) { _, newValue in
            if !newValue {
                isDiscPresented = false
                isMorePresented = false
            }
        }
        .onChange(of: folded) { _, newValue in
            if newValue.isEmpty { isMorePresented = false }
        }
    }

    private func moreButton(_ items: [Tool]) -> some View {
        Button { isMorePresented.toggle() } label: {
            PlaybackToolGlyph(symbol: "ellipsis")
        }
        .buttonStyle(.playerControl)
        .help("More")
        .accessibilityLabel("More")
        .popover(isPresented: $isMorePresented, arrowEdge: .top) {
            HStack(spacing: PlayerControlsMetrics.toolSpacing) {
                ForEach(items, id: \.self) { item in
                    view(for: item)
                }
            }
            .padding(6)
        }
    }

    @ViewBuilder private func view(for item: Tool) -> some View {
        switch item {
        case .playlist:
            let isOpen = context.activeSidebar == .playlist
            let title = isOpen ? "Hide Playlist" : "Show Playlist"
            Button {
                isMorePresented = false
                context.toggleSidebar(.playlist)
            } label: {
                PlaybackToolGlyph(symbol: "list.bullet.rectangle")
                    .foregroundStyle(isOpen ? AnyShapeStyle(.tint) : AnyShapeStyle(.foreground))
            }
            .buttonStyle(.playerControl)
            .help(title)
            .accessibilityLabel(title)
        case .tracks:
            let isOpen = context.activeSidebar == .tracks
            let title = isOpen ? "Hide Tracks" : "Show Tracks"
            Button {
                isMorePresented = false
                context.toggleSidebar(.tracks)
            } label: {
                PlaybackToolGlyph(symbol: "slider.horizontal.3")
                    .foregroundStyle(isOpen ? AnyShapeStyle(.tint) : AnyShapeStyle(.foreground))
            }
            .buttonStyle(.playerControl)
            .help(title)
            .accessibilityLabel(title)
        case .disc:
            Button {
                isDiscPresented.toggle()
            } label: {
                PlaybackToolGlyph(symbol: PlaybackTool.disc.symbol())
            }
            .buttonStyle(.playerControl)
            .help(PlaybackTool.disc.accessibilityLabel)
            .accessibilityLabel(PlaybackTool.disc.accessibilityLabel)
            .popover(isPresented: $isDiscPresented, arrowEdge: .top) {
                DiscMenuPopover(viewModel: viewModel, isPresented: $isDiscPresented)
                    .frame(minWidth: 260, idealWidth: 300, maxWidth: 360)
            }
        case .airPlay:
            airPlay()
        case .pictureInPicture:
            pictureInPicture()
        }
    }
}
