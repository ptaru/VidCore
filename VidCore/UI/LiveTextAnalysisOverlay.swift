import OSLog
import SwiftUI
import VidCoreEngine
import VisionKit

struct LiveTextFrameAnalysis {
    let analysis: ImageAnalysis
    let image: CGImage
}

private enum LiveTextAnalysis {
    static let analyzer = ImageAnalyzer()
    static let logger = Logger(subsystem: "com.vidcore.app", category: "LiveText")
}

/// Analyses the paused frame for the Live Text overlays; any change restarts analysis and a cancelled one
/// never publishes.
struct LiveTextAnalysisOverlay<Content: View>: View {
    let player: MediaPlayer
    var onDisappear: (() -> Void)?
    @ViewBuilder let content: (LiveTextFrameAnalysis?) -> Content

    @State private var frameAnalysis: LiveTextFrameAnalysis?

    private struct AnalysisKey: Equatable {
        let sourceURL: URL?
        let currentTime: Double
        let geometry: VideoGeometryOverrides
        let aspectRatio: Double
        let videoTrackID: Int?
        let cropBlackBars: Bool
        let subtitleTrackIndex: Int
        let secondarySubtitleTrackIndex: Int
        let subtitleDelay: Double
        let secondarySubtitleDelay: Double
        let subtitleAppearance: SubtitleAppearance
        let secondarySubtitleAppearance: SubtitleAppearance
    }

    private var analysisKey: AnalysisKey {
        AnalysisKey(
            sourceURL: player.sourceURL,
            currentTime: player.currentTime,
            geometry: player.geometryOverrides,
            aspectRatio: player.effectiveDisplayAspectRatio,
            videoTrackID: player.selectedVideoTrackID,
            cropBlackBars: player.pictureAdjustments.processing.cropBlackBars,
            subtitleTrackIndex: player.selectedSubtitleTrackIndex,
            secondarySubtitleTrackIndex: player.selectedSecondarySubtitleTrackIndex,
            subtitleDelay: player.subtitleDelay,
            secondarySubtitleDelay: player.secondarySubtitleDelay,
            subtitleAppearance: player.subtitleAppearance,
            secondarySubtitleAppearance: player.secondarySubtitleAppearance
        )
    }

    var body: some View {
        let aspect = player.effectiveDisplayAspectRatio
        if ImageAnalyzer.isSupported, aspect.isFinite, aspect > 0 {
            content(frameAnalysis)
                .aspectRatio(aspect, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: analysisKey) {
                    frameAnalysis = nil
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    guard let screenshot = await player.captureScreenshot(
                        includeSubtitles: true,
                        includeTextSubtitles: false
                    ) else {
                        LiveTextAnalysis.logger.debug("Live Text capture returned nil at \(player.currentTime, format: .fixed(precision: 3))s")
                        return
                    }
                    guard !Task.isCancelled else { return }

                    let cgImage = screenshot.sdrImage ?? screenshot.image
                    let config = ImageAnalyzer.Configuration([.text, .machineReadableCode, .visualLookUp])
                    do {
                        let result = try await LiveTextAnalysis.analyzer.analyze(cgImage, orientation: .up, configuration: config)
                        guard !Task.isCancelled else { return }
                        let hasResults = result.hasResults(for: [.text, .machineReadableCode, .visualLookUp])
                        LiveTextAnalysis.logger.debug("Live Text analyzed \(cgImage.width)x\(cgImage.height) at \(player.currentTime, format: .fixed(precision: 3))s: hasResults=\(hasResults)")
                        frameAnalysis = LiveTextFrameAnalysis(analysis: result, image: cgImage)
                    } catch {
                        if !(error is CancellationError) {
                            LiveTextAnalysis.logger.debug("Live Text analysis failed: \(error.localizedDescription)")
                        }
                    }
                }
                .onDisappear {
                    frameAnalysis = nil
                    onDisappear?()
                }
        }
    }
}
