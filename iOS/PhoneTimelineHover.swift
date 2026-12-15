import Foundation
import SwiftUI
import VidCoreEngine

/// Pointer preview card for the phone timeline, placed as a top-aligned overlay above the
/// timeline. It never handles touches; without a pointer the hover stays nil.
struct PhoneTimelineHover: View {
    let session: PhoneSession
    let range: ClosedRange<Double>
    let hover: TimelineHover?

    @State private var cardSize = CGSize.zero

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            if let hover, session.file != nil, !session.isTrimming,
               session.discMenuOverlay == nil,
               session.player.duration.isFinite, session.player.duration > 0,
               session.player.decoder != nil {
                let span = max(range.upperBound - range.lowerBound, 0.001)
                let fraction = hover.chapterTime.map {
                    min(max(($0 - range.lowerBound) / span, 0), 1)
                } ?? min(max(hover.fraction, 0), 1)
                let time = hover.chapterTime ?? range.lowerBound + fraction * span
                let x = width * CGFloat(fraction)
                let center = cardCenterX(at: x, width: width, cardWidth: cardSize.width)
                TimelinePreview(
                    viewModel: session,
                    time: time,
                    accurate: hover.chapterTime != nil,
                    label: formattedTime(time - range.lowerBound, span: span),
                    x: x
                )
                .id(session.player.decoder.map(ObjectIdentifier.init))
                .fixedSize()
                .onGeometryChange(for: CGSize.self) { geometry in
                    geometry.size
                } action: { size in
                    cardSize = size
                }
                .position(x: center, y: 0)
                .offset(y: -cardSize.height / 2 - 10)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func cardCenterX(at x: CGFloat, width: CGFloat, cardWidth: CGFloat) -> CGFloat {
        let half = max(cardWidth / 2, 0)
        guard width > half * 2 else { return width / 2 }
        return min(max(x, half), width - half)
    }

    private func formattedTime(_ value: Double, span: Double) -> String {
        let seconds = Int(max(0, value.isFinite ? value : 0))
        let hours = span.isFinite && span >= 3600
        let tail = String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60)
        return seconds >= 3600 || hours ? "\(seconds / 3600):" + tail : tail
    }
}
