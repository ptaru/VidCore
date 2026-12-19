import SwiftUI

public struct SubtitleView: View {
    let subtitle: SubtitleFrame?
    let appearance: SubtitleAppearance
    let allowsTextSelection: Bool

    public init(subtitle: SubtitleFrame?, allowsTextSelection: Bool = false) {
        self.init(subtitle: subtitle, appearance: SubtitleAppearance(), allowsTextSelection: allowsTextSelection)
    }

    public init(subtitle: SubtitleFrame?, appearance: SubtitleAppearance, allowsTextSelection: Bool = false) {
        self.subtitle = subtitle
        self.appearance = appearance
        self.allowsTextSelection = allowsTextSelection
    }

    public var body: some View {
        if let subtitle = subtitle {
            Group {
                switch subtitle.content {
                case .text(let text):
                    if !text.isEmpty {
                        GeometryReader { geometry in
                            let fontSize = appearance.textSize(for: geometry.size.height)
                            SubtitleTextLayout(appearance: appearance) {
                                SubtitleStyledText(
                                    text: text,
                                    fontSize: fontSize,
                                    appearance: appearance,
                                    allowsTextSelection: allowsTextSelection
                                )
                            }
                        }
                    }

                case .bitmaps(let bitmaps):
                    GeometryReader { geometry in
                        let rects = appearance.bitmapRects(for: bitmaps)
                        ForEach(rects.indices, id: \.self) { index in
                            let bitmap = bitmaps[index]
                            if let cgImage = createCGImage(
                                from: bitmap.data, width: bitmap.width, height: bitmap.height)
                            {
                                let rect = rects[index]
                                Image(decorative: cgImage, scale: 1)
                                    .resizable()
                                    .interpolation(.medium)
                                    .frame(width: rect.width * geometry.size.width,
                                           height: rect.height * geometry.size.height)
                                    .position(x: rect.midX * geometry.size.width,
                                              y: rect.midY * geometry.size.height)
                            }
                        }
                    }
                    .allowsHitTesting(false)

                case .image(let imageBox):
                    Image(decorative: imageBox.image, scale: 1.0)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fit)
                        .allowsHitTesting(false)
                }
            }
            .transition(.opacity)
        }
    }

    private func createCGImage(from data: Data, width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

        guard let provider = CGDataProvider(data: data as CFData) else { return nil }

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

private struct SubtitleStyledText: View {
    let text: String
    let fontSize: CGFloat
    let appearance: SubtitleAppearance
    let allowsTextSelection: Bool

    var body: some View {
        let base = Text(text)
            .font(appearance.swiftUIFont(size: fontSize))
            .multilineTextAlignment(.center)
            .foregroundStyle(appearance.textColor.swiftUIColor.opacity(appearance.textOpacity))
            .modifier(SubtitleEdgeModifier(style: appearance.edgeStyle, fontSize: fontSize, opacity: appearance.textOpacity))

        if allowsTextSelection {
            styled(base.textSelection(.enabled))
        } else {
            styled(base)
        }
    }

    @ViewBuilder
    private func styled<Content: View>(_ content: Content) -> some View {
        if appearance.backgroundOpacity > 0.001 {
            content
                .padding(.horizontal, fontSize * 0.6)
                .padding(.vertical, fontSize * 0.3)
                .background(
                    appearance.backgroundColor.swiftUIColor.opacity(appearance.backgroundOpacity),
                    in: .rect(cornerRadius: 8)
                )
        } else {
            content
                .padding(.horizontal, fontSize * 0.15)
                .padding(.vertical, fontSize * 0.1)
        }
    }
}

private struct SubtitleEdgeModifier: ViewModifier {
    let style: SubtitleEdgeStyle
    let fontSize: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        switch style {
        case .none:
            content
        case .shadow:
            content
                .shadow(color: .black.opacity(0.8 * opacity), radius: 2, x: 0, y: 1)
        case .outline:
            let d = max(1, fontSize * 0.04)
            let strokeColor = Color.black.opacity(0.95 * opacity)
            content
                .shadow(color: strokeColor, radius: 0.6, x: d, y: d)
                .shadow(color: strokeColor, radius: 0.6, x: -d, y: -d)
                .shadow(color: strokeColor, radius: 0.6, x: d, y: -d)
                .shadow(color: strokeColor, radius: 0.6, x: -d, y: d)
        }
    }
}

private struct SubtitleTextLayout: Layout {
    let appearance: SubtitleAppearance

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let text = subviews.first else { return }
        let proposal = ProposedViewSize(width: bounds.width * 0.82, height: nil)
        let height = text.sizeThatFits(proposal).height
        let inset = appearance.bottomInset(height: bounds.height, contentHeight: height)
        text.place(at: CGPoint(x: bounds.midX, y: bounds.maxY - inset),
                   anchor: .bottom, proposal: proposal)
    }
}

#Preview {
    ZStack {
        Color.blue.opacity(0.3)
        SubtitleView(
            subtitle: SubtitleFrame(
                content: .text("This is a centred subtitle\nraised slightly higher"), startTime: 0,
                endTime: 5))
    }
    .frame(width: 800, height: 450)
}

public struct PlaybackSubtitleOverlay: View {
    let player: MediaPlayer
    let allowsTextSelection: Bool
    @Environment(\.displayScale) private var displayScale

    public init(player: MediaPlayer, allowsTextSelection: Bool = false) {
        self.player = player
        self.allowsTextSelection = allowsTextSelection
    }

    public var body: some View {
        Group {
            if player.videoInfo != nil {
                GeometryReader { geometry in
                    subtitles
                        .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                            updateSize(size)
                        }
                        .onChange(of: displayScale) { _, _ in updateSize(geometry.size) }
                }
                .aspectRatio(player.effectiveDisplayAspectRatio, contentMode: .fit)
            } else {
                subtitles
            }
        }
        .allowsHitTesting(allowsTextSelection)
    }

    private var subtitles: some View {
        ZStack {
            SubtitleView(
                subtitle: player.currentSubtitle,
                appearance: player.subtitleAppearance,
                allowsTextSelection: allowsTextSelection
            )
            SubtitleView(
                subtitle: player.currentSecondarySubtitle,
                appearance: player.secondarySubtitleAppearance,
                allowsTextSelection: allowsTextSelection
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func updateSize(_ size: CGSize) {
        player.contentScale = displayScale
        player.viewSize = size
    }
}
