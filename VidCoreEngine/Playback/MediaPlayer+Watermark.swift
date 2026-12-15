import CoreGraphics
import Foundation

extension MediaPlayer {
    /// Estimates a translucent watermark matte in `normalizedROI` (top-left origin, 0...1) for the loaded file and applies it.
    public func estimateWatermark(in normalizedROI: CGRect) {
        cancelWatermarkEstimation()
        watermarkError = nil
        guard let url = sourceURL else {
            watermarkError = "No video loaded."
            return
        }
        let id = UUID()
        watermarkEstimationID = id
        watermarkEstimationProgress = 0
        let player = self
        watermarkTask = Task {
            let result: Result<WatermarkMatte?, Error>
            do {
                result = .success(try await WatermarkMatteEstimator.estimate(
                    url: url,
                    normalizedROI: normalizedROI
                ) { progress in
                    Task { @MainActor in
                        guard player.watermarkEstimationID == id else { return }
                        player.watermarkEstimationProgress = progress
                    }
                })
            } catch {
                result = .failure(error)
            }
            // A superseded or cancelled estimation leaves the state to its successor.
            guard player.watermarkEstimationID == id, !Task.isCancelled else { return }
            player.watermarkEstimationID = nil
            player.watermarkEstimationProgress = nil
            player.watermarkTask = nil
            switch result {
            case .success(var matte?):
                // Reselecting keeps the user's strength correction.
                matte.strength = player.pictureAdjustments.watermarkMatte?.strength ?? 1
                player.pictureAdjustments.watermarkMatte = matte
                player.watermarkError = nil
            case .success(nil):
                player.watermarkError = "No static translucent watermark detected in that region."
            case .failure(is CancellationError):
                break
            case .failure(let error):
                player.watermarkError = error.localizedDescription
            }
        }
    }

    /// Cancels an in-flight estimation, keeping any matte that is already applied.
    public func cancelWatermarkEstimation() {
        watermarkTask?.cancel()
        watermarkTask = nil
        watermarkEstimationID = nil
        watermarkEstimationProgress = nil
    }

    /// Cancels any in-flight estimation and removes the active watermark matte.
    public func clearWatermark() {
        cancelWatermarkEstimation()
        isSelectingWatermarkRegion = false
        watermarkError = nil
        pictureAdjustments.watermarkMatte = nil
    }
}
