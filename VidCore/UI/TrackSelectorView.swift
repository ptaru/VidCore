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
        PlayerToolButton(help: "More", symbol: "ellipsis") {
            isMorePresented.toggle()
        }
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
            PlayerToolButton(
                help: title,
                symbol: "list.bullet.rectangle",
                isOn: isOpen
            ) {
                isMorePresented = false
                context.toggleSidebar(.playlist)
            }
        case .tracks:
            let isOpen = context.activeSidebar == .tracks
            let title = isOpen ? "Hide Tracks" : "Show Tracks"
            PlayerToolButton(
                help: title,
                symbol: "slider.horizontal.3",
                isOn: isOpen
            ) {
                isMorePresented = false
                context.toggleSidebar(.tracks)
            }
        case .disc:
            PlayerToolButton(
                help: PlaybackTool.disc.accessibilityLabel,
                symbol: PlaybackTool.disc.symbol()
            ) {
                isDiscPresented.toggle()
            }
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
