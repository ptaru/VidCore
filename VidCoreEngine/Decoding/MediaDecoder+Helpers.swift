import CoreVideo
import Foundation

extension MediaDecoder {
    /// Wraps a decoded frame, snapping its timestamp to the stream's rational frame grid
    /// when within rounding distance.
    func makeVideoFrame(_ frame: FFmpegVideoFrame) -> VideoFrame {
        recordDecodedVideoFrame(frame.pixelBuffer)
        var presentationTime = frame.presentationTime
        if presentationTime.isFinite, let (durNum, durDen) = rationalFrameDuration {
            let frameIndex = (presentationTime * Double(durDen) / Double(durNum)).rounded()
            let snappedSeconds = frameIndex * Double(durNum) / Double(durDen)
            if abs(presentationTime - snappedSeconds) <= 0.0015 {
                presentationTime = snappedSeconds
            }
        }
        let activeArea: DolbyVisionActiveArea? =
            (frame.activeAreaLeft != 0 || frame.activeAreaRight != 0
                || frame.activeAreaTop != 0 || frame.activeAreaBottom != 0)
            ? DolbyVisionActiveArea(
                left: Int(frame.activeAreaLeft),
                right: Int(frame.activeAreaRight),
                top: Int(frame.activeAreaTop),
                bottom: Int(frame.activeAreaBottom)
            )
            : nil
        let inferredCompatibilityID = Int(frame.inferredDolbyVisionCompatibilityID)
        let transfer = switch inferredCompatibilityID {
        case 1: 16
        case 4: 18
        default: videoInfo.colorTransfer
        }
        var result = VideoFrame(
            pixelBuffer: frame.pixelBuffer,
            presentationTime: presentationTime,
            isHDR: videoInfo.isHDR || inferredCompatibilityID > 0,
            colorTransfer: transfer,
            doviProfile: Int(frame.doviProfile),
            doviMetadata: frame.doviMetadata.map(DoViMetadata.init),
            ambientLightMetadata: frame.ambientLightMetadata,
            sourcePresentationTime: frame.presentationTime,
            fieldOrder: frame.interlaced ? (frame.topFieldFirst ? .topFirst : .bottomFirst) : .progressive,
            dolbyVisionRPU: frame.dolbyVisionRPU,
            sourceDuration: frame.sourceDuration,
            dolbyVisionFEL: frame.dolbyVisionFEL?.boolValue,
            enhancement: DolbyVisionEnhancement(frame),
            activeArea: activeArea
        ).retainingOriginalRPU(frame.originalDolbyVisionRPU)
        result.inferredDolbyVisionCompatibilityID = inferredCompatibilityID
        result.hdr10PlusPeakNits = frame.hdr10PlusPeakNits
        result.isHDR10Plus = frame.isHDR10Plus
        result.repeatsFirstField = frame.repeatsFirstField
        return result
    }

    private static let canonicalFrameDurations: [(num: Int64, den: Int32)] = [
        (1001, 24000),
        (1, 24),
        (1, 25),
        (1001, 30000),
        (1, 30),
        (1, 48),
        (1, 50),
        (1001, 60000),
        (1, 60),
        (1, 120),
    ]

    static func matchRationalFrameDuration(
        frameRate: Double,
        timeBaseNum: Int32,
        timeBaseDen: Int32
    ) -> (num: Int64, den: Int32)? {
        guard timeBaseNum > 0, timeBaseDen > 0, timeBaseDen <= 1000,
            frameRate.isFinite, frameRate > 0
        else {
            return nil
        }
        var bestMatch: (num: Int64, den: Int32)?
        var bestError = 0.001
        for candidate in canonicalFrameDurations {
            let canonicalFPS = Double(candidate.den) / Double(candidate.num)
            let relError = abs(frameRate - canonicalFPS) / canonicalFPS
            if relError <= bestError {
                bestError = relError
                bestMatch = candidate
            }
        }
        return bestMatch
    }
}
