import SwiftUI
import VidCoreEngine

extension PlayerView {
    @ViewBuilder
    var subtitleSearchOverlay: some View {
        let cardMaxHeight = min(440, max(200, overlaySize.height - max(titlebarHeight + 12, 16) - 96))

        SubtitleSearchOverlayContainer(
            viewModel: viewModel,
            overlayWidth: overlaySize.width,
            cardMaxHeight: cardMaxHeight,
            topPadding: max(titlebarHeight + 12, 16)
        )
    }
}

private struct SubtitleSearchOverlayContainer: View {
    @Bindable var viewModel: PlayerViewModel
    let overlayWidth: CGFloat
    let cardMaxHeight: CGFloat
    let topPadding: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.playerOverlayTrailingInset) private var overlayTrailingInset

    var body: some View {
        let trailingPadding = 12 + overlayTrailingInset
        let cardWidth = min(360, max(260, overlayWidth - overlayTrailingInset - 24))

        SubtitleSearchView(viewModel: viewModel, maxCardHeight: cardMaxHeight)
            .frame(width: cardWidth)
            .onHover { viewModel.subtitleSearch.isPointerOverPanel = $0 }
            .onDisappear { viewModel.subtitleSearch.isPointerOverPanel = false }
            .padding(.top, topPadding)
            .padding(.trailing, trailingPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .animation(
                reduceMotion
                    ? .easeInOut(duration: 0.15)
                    : .spring(response: 0.24, dampingFraction: 0.86),
                value: trailingPadding
            )
            .transition(
                reduceMotion
                    ? .opacity
                    : .scale(scale: 0.95, anchor: .topTrailing).combined(with: .opacity)
            )
    }
}

struct SubtitleSearchHostModifier: ViewModifier {
    @Bindable var viewModel: PlayerViewModel
    @Binding var isTrackMenuVisible: Bool
    var isPlayerFocused: FocusState<Bool>.Binding
    let onOpen: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.subtitleSearch.isPresented) { _, presented in
                if presented {
                    isTrackMenuVisible = false
                    onOpen()
                } else {
                    isPlayerFocused.wrappedValue = true
                }
            }
            .onChange(of: viewModel.player.subtitleTracks.count) { _, _ in
                if viewModel.subtitleSearch.isPresented {
                    viewModel.subtitleSearch.refreshTracksIfNeeded(
                        player: viewModel.player,
                        currentTime: viewModel.currentTime
                    )
                }
            }
            .onChange(of: viewModel.selectedTitleID) { _, _ in
                viewModel.subtitleSearch.reset()
            }
            .animation(
                reduceMotion
                    ? .easeInOut(duration: 0.15)
                    : .spring(response: 0.24, dampingFraction: 0.86),
                value: viewModel.subtitleSearch.isPresented
            )
    }
}
