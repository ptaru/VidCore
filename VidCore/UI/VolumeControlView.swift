import SwiftUI
import VidCoreEngine

/// Mute button and volume slider shared by the Mac bar and iOS layouts.
struct VolumeControlView: View {
    @Bindable var viewModel: PlayerViewModel

    var body: some View {
        HStack(spacing: PlayerControlsMetrics.volumeSpacing) {
            Button(action: {
                viewModel.toggleMute()
            }) {
                Image(systemName: volumeIcon)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: PlayerControlsMetrics.volumeIconSize, height: PlayerControlsMetrics.volumeIconSize)
                    #if os(iOS)
                    .frame(minWidth: 36, minHeight: PlayerControlsMetrics.touchMinimum)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.playerControl)
            .accessibilityLabel(viewModel.volumeSlider == 0 ? "Unmute" : "Mute")

            #if os(iOS)
            RelativeSlider(
                value: viewModel.volumeSlider, range: 0...1, scrubbing: false,
                label: "Volume",
                valueText: { $0.formatted(.percent.precision(.fractionLength(0))) },
                step: 0.1,
                change: { viewModel.volumeSlider = $0 }
            )
            .frame(minWidth: 48, maxWidth: PlayerControlsMetrics.volumeSliderWidth)
            #else
            Slider(value: $viewModel.volumeSlider, in: 0...1)
                .frame(width: PlayerControlsMetrics.volumeSliderWidth)
                .accessibilityLabel("Volume")
            #endif
        }
    }

    private var volumeIcon: String {
        let level = viewModel.volumeSlider
        if level == 0 {
            return "speaker.slash.fill"
        } else if level < 0.33 {
            return "speaker.wave.1.fill"
        } else if level < 0.67 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }
}
