import SwiftUI
import VidCoreEngine

/// On-picture A/B comparison mirroring Mac `PlayerView.splitCompareOverlay`: a white divider
/// mapped to the aspect-fitted picture. Only the handle accepts touches.
struct PhoneCompareOverlay: View {
    let player: MediaPlayer
    /// Clearance below the player's top chrome, in the overlay's coordinate space.
    var topInset: CGFloat = 54

    private static let space = "phoneCompareSpace"
    private static let minimumPosition = 0.02
    private static let maximumPosition = 0.98

    var body: some View {
        if case .split(let position) = player.pictureAdjustments.comparison {
            GeometryReader { geometry in
                let size = geometry.size
                if size.width > 0, size.height > 0 {
                    let videoRect = fittedVideoRect(in: size)
                    let clamped = min(max(position, Self.minimumPosition), Self.maximumPosition)
                    let x = videoRect.minX + videoRect.width * CGFloat(clamped)
                    let labelY = labelCenterY(for: videoRect)
                    let leftSpace = max(x - videoRect.minX, 0)
                    let rightSpace = max(videoRect.maxX - x, 0)

                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(.white.opacity(0.85))
                            .frame(width: 2, height: videoRect.height)
                            .shadow(color: .black.opacity(0.6), radius: 2)
                            .position(x: x, y: videoRect.midY)
                            .allowsHitTesting(false)

                        // Each label sits beside the divider on its own side, hidden when that side is too narrow.
                        compareLabel("Original")
                            .frame(width: max(leftSpace - 8, 0), alignment: .trailing)
                            .opacity(leftSpace > 90 ? 1 : 0)
                            .position(x: videoRect.minX + max(leftSpace - 8, 0) / 2, y: labelY)
                            .allowsHitTesting(false)
                        compareLabel("Processed")
                            .frame(width: max(rightSpace - 8, 0), alignment: .leading)
                            .opacity(rightSpace > 100 ? 1 : 0)
                            .position(x: x + 8 + max(rightSpace - 8, 0) / 2, y: labelY)
                            .allowsHitTesting(false)

                        handle(position: clamped, videoRect: videoRect)
                            .position(x: x, y: videoRect.midY)
                    }
                    .coordinateSpace(name: Self.space)
                }
            }
        }
    }

    private func compareLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
    }

    private func handle(position: Double, videoRect: CGRect) -> some View {
        ZStack {
            Circle()
                .fill(.regularMaterial)
                .frame(width: 40, height: 40)
                .overlay(Circle().strokeBorder(.white.opacity(0.4), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 5)
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .frame(width: 52, height: 52)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
                .onChanged { value in
                    guard videoRect.width > 0 else { return }
                    let fraction = (value.location.x - videoRect.minX) / videoRect.width
                    let next = min(max(Double(fraction), Self.minimumPosition), Self.maximumPosition)
                    player.pictureAdjustments.comparison = .split(next)
                }
        )
        .accessibilityElement()
        .accessibilityLabel("Comparison divider")
        .accessibilityValue("\(Int((position * 100).rounded())) percent")
        .accessibilityHint("Drag left or right to compare the original and processed picture")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                moveDivider(from: position, by: 0.05)
            case .decrement:
                moveDivider(from: position, by: -0.05)
            @unknown default:
                break
            }
        }
    }

    private func moveDivider(from position: Double, by delta: Double) {
        let next = min(max(position + delta, Self.minimumPosition), Self.maximumPosition)
        player.pictureAdjustments.comparison = .split(next)
    }

    private func fittedVideoRect(in size: CGSize) -> CGRect {
        let containerAspect = Double(size.width / size.height)
        let displayAspect = player.videoInfo == nil ? 0 : player.effectiveDisplayAspectRatio
        let aspect = displayAspect.isFinite && displayAspect > 0 ? displayAspect : containerAspect
        if containerAspect > aspect {
            let width = size.height * CGFloat(aspect)
            return CGRect(x: (size.width - width) / 2, y: 0, width: width, height: size.height)
        } else {
            let height = size.width / CGFloat(aspect)
            return CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height)
        }
    }

    private func labelCenterY(for videoRect: CGRect) -> CGFloat {
        let inset = min(24, videoRect.height / 2)
        let preferred = max(videoRect.minY, topInset) + 20
        return min(max(preferred, videoRect.minY + inset), videoRect.maxY - inset)
    }
}

/// The Mac player's "Original (Bypassed)" capsule shown while processing is bypassed.
struct PhoneBypassBadge: View {
    private let player: MediaPlayer?
    private let fixedBypassed: Bool

    init(player: MediaPlayer) {
        self.player = player
        fixedBypassed = false
    }

    init(isBypassed: Bool) {
        player = nil
        fixedBypassed = isBypassed
    }

    private var isBypassed: Bool {
        if let player {
            return player.pictureAdjustments.comparison == .bypass
        }
        return fixedBypassed
    }

    var body: some View {
        if isBypassed {
            Text("Original (Bypassed)")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}
