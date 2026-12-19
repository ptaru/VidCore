import SwiftUI
import VidCoreEngine

extension PlayerView {
    func watermarkProgressNotice(_ progress: Double) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: progress)
                .progressViewStyle(.circular)
                .controlSize(.small)
            Text("Removing watermark… \(Int((progress * 100).rounded()))%")
                .font(.caption.weight(.medium))
                .monospacedDigit()
            Button {
                viewModel.player.cancelWatermarkEstimation()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help("Cancel watermark estimation")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .playbackControlBackground(in: Capsule())
    }

    func watermarkErrorNotice(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 1) {
                Text("Couldn't remove the watermark")
                    .font(.caption.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Button("Try Again") {
                viewModel.player.watermarkError = nil
                viewModel.player.isSelectingWatermarkRegion = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button {
                viewModel.player.watermarkError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .playbackControlBackground(in: Capsule())
        .frame(maxWidth: 420)
    }

    var watermarkSelectionOverlay: some View {
        GeometryReader { geo in
            let containerSize = geo.size
            let videoRect = fittedVideoRect(in: containerSize)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.2)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .local)
                            .onChanged { value in
                                watermarkDragStart = value.startLocation
                                watermarkDragCurrent = value.location
                            }
                            .onEnded { value in
                                let start = value.startLocation
                                let end = value.location
                                watermarkDragStart = nil
                                watermarkDragCurrent = nil
                                viewModel.player.isSelectingWatermarkRegion = false

                                let rect = CGRect(
                                    x: min(start.x, end.x),
                                    y: min(start.y, end.y),
                                    width: abs(end.x - start.x),
                                    height: abs(end.y - start.y)
                                ).intersection(videoRect)
                                guard rect.width >= 8, rect.height >= 8,
                                      videoRect.width > 0, videoRect.height > 0 else { return }
                                let normalized = CGRect(
                                    x: (rect.minX - videoRect.minX) / videoRect.width,
                                    y: (rect.minY - videoRect.minY) / videoRect.height,
                                    width: rect.width / videoRect.width,
                                    height: rect.height / videoRect.height
                                )
                                viewModel.player.estimateWatermark(in: normalized)
                            }
                    )

                if let start = watermarkDragStart, let current = watermarkDragCurrent {
                    let box = CGRect(
                        x: min(start.x, current.x),
                        y: min(start.y, current.y),
                        width: abs(current.x - start.x),
                        height: abs(current.y - start.y)
                    )
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.18))
                        .overlay(Rectangle().strokeBorder(Color.accentColor, lineWidth: 2))
                        .frame(width: box.width, height: box.height)
                        .position(x: box.midX, y: box.midY)
                        .allowsHitTesting(false)
                }

                HStack(spacing: 10) {
                    Text("Drag a box around the translucent watermark")
                        .font(.caption.weight(.medium))
                    Button("Cancel") {
                        watermarkDragStart = nil
                        watermarkDragCurrent = nil
                        viewModel.player.isSelectingWatermarkRegion = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, max(titlebarHeight + 8, 16))
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .onExitCommand {
            watermarkDragStart = nil
            watermarkDragCurrent = nil
            viewModel.player.isSelectingWatermarkRegion = false
        }
    }

    func fittedVideoRect(in container: CGSize) -> CGRect {
        let videoAspect = viewModel.player.effectiveDisplayAspectRatio
        guard viewModel.player.videoInfo != nil,
              videoAspect.isFinite, videoAspect > 0,
              container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let viewAspect = container.width / container.height
        if viewAspect > videoAspect {
            let h = container.height
            let w = h * videoAspect
            return CGRect(x: (container.width - w) * 0.5, y: 0, width: w, height: h)
        } else {
            let w = container.width
            let h = w / videoAspect
            return CGRect(x: 0, y: (container.height - h) * 0.5, width: w, height: h)
        }
    }
}
