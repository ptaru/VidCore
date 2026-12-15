import Foundation
import VidCoreEngine

/// Shared progress wording for the Mac and iOS export sheets.
extension ExportProgress {
    var activityText: String {
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        return switch phase {
        case .preparing(let step): "\(step)…"
        case .copying: "Copying streams · \(percent)"
        case .encoding where pictures > 0: "Encoding picture \(pictures) · \(percent)"
        case .encoding: "Drawing the first picture…"
        case .finishing: "Finishing the file…"
        }
    }

    var detailText: String? {
        var parts: [String] = []
        if phase == .encoding, picturesPerSecond > 0 {
            parts.append("\(picturesPerSecond.formatted(.number.precision(.fractionLength(1)))) pictures/s")
        }
        if let remaining {
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .short
            formatter.allowedUnits = remaining >= 3600 ? [.hour, .minute] : remaining >= 60 ? [.minute, .second] : [.second]
            formatter.maximumUnitCount = 2
            if let text = formatter.string(from: max(remaining.rounded(), 1)) { parts.append("about \(text) left") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
