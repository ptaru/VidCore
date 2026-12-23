import SwiftUI

/// macOS 26 draws ticks for stepped sliders (round manually instead); on iOS the row shows the hidden slider label.
struct SteppedSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 0.01
    let label: String
    var labelWidth: CGFloat = 100
    var accessibilityValue: String? = nil

    private var roundedValue: Binding<Double> {
        Binding(
            get: { value },
            set: { newValue in
                let steps = ((newValue - range.lowerBound) / step).rounded()
                value = min(range.upperBound, range.lowerBound + steps * step)
            }
        )
    }

    var body: some View {
        HStack {
            #if os(iOS)
            Text(label)
                .frame(width: labelWidth - 10, alignment: .leading)
                .accessibilityHidden(true)
            #endif
            slider
        }
    }

    private var sliderLabel: some View {
        Text(label).frame(width: labelWidth, alignment: .leading)
    }

    @ViewBuilder
    private var slider: some View {
        let control = Group {
            if #available(macOS 26, *) {
                Slider(value: roundedValue, in: range) { sliderLabel }
            } else {
                Slider(value: $value, in: range, step: step) { sliderLabel }
            }
        }
        if let accessibilityValue {
            control.accessibilityValue(accessibilityValue)
        } else {
            control
        }
    }
}
