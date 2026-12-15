import CoreGraphics
import Foundation
import os
import XCTest
@testable import VidCoreEngine

final class WatermarkMatteEstimatorTests: XCTestCase {
    // Synthetic ground truth: a 32x12 white-ish rectangle in a 64x32 ROI, blended in a known gamma
    // over 24 frames of moving, brightening background, optionally with seeded noise.
    private struct Scene {
        var opacity: Float = 0.2
        var color: Float = 0.95
        var gamma: Float = 2.2
        var noise: Float = 0
        var contrast: Float = 0.7
        /// A static opaque patch where the mark would be, instead of a translucent mark.
        var opaqueFeature = false
        static let width = 64, height = 32

        static func inMark(_ x: Int, _ y: Int) -> Bool { (10..<22).contains(y) && (16..<48).contains(x) }
        /// Away from the mark's edges, where ringing and edge ribbons are expected.
        static func interior(_ x: Int, _ y: Int) -> Bool { (11..<21).contains(y) && (17..<47).contains(x) }
        static func exterior(_ x: Int, _ y: Int) -> Bool { y < 9 || y > 22 || x < 15 || x > 48 }

        func background(_ x: Int, _ k: Int) -> Float {
            min(max(0.15 + Float(k) / 23 * contrast + 0.12 * sinf(Float(x + k * 3) * 0.25), 0.02), 0.92)
        }

        /// Observed frames and the true background, both gamma-encoded signal values.
        func frames() -> (observed: [[Float]], truth: [[Float]]) {
            var seed: UInt32 = 0x1234_5678
            func nextNoise() -> Float {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return (Float(seed >> 8) / Float(1 << 24) * 2 - 1) * noise
            }
            var observed: [[Float]] = [], truth: [[Float]] = []
            for k in 0..<24 {
                var rgb = [Float](repeating: 0, count: Self.width * Self.height * 3)
                var bgFrame = [Float](repeating: 0, count: Self.width * Self.height)
                for y in 0..<Self.height {
                    for x in 0..<Self.width {
                        let i = y * Self.width + x
                        let bg = opaqueFeature && Self.inMark(x, y) ? 0.6 : background(x, k)
                        let a = !opaqueFeature && Self.inMark(x, y) ? opacity : 0
                        let linear = (1 - a) * powf(bg, gamma) + a * color
                        let value = min(max(powf(max(linear, 0), 1 / gamma) + nextNoise(), 0), 1)
                        rgb[i * 3] = value; rgb[i * 3 + 1] = value; rgb[i * 3 + 2] = value
                        bgFrame[i] = bg
                    }
                }
                observed.append(rgb); truth.append(bgFrame)
            }
            return (observed, truth)
        }
    }

    private func estimate(_ frames: [[Float]]) -> WatermarkMatte? {
        WatermarkMatteEstimator.estimate(
            fromRGBFrames: frames, width: Scene.width, height: Scene.height,
            normalizedROI: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), origin: SIMD2(0, 0))
    }

    private struct Metrics {
        var interiorAlpha: Float
        var exteriorMeanAlpha: Float
        var exteriorMaxAlpha: Float
        /// Fraction of mark pixels, and of non-mark pixels, classified correctly at half the interior opacity.
        var maskAgreement: Float
        /// RMS signal error inside the mark after inverting the blend, relative to leaving it in.
        var residualRatio: Float
    }

    private func metrics(_ matte: WatermarkMatte, observed: [[Float]], truth: [[Float]]) -> Metrics {
        let w = Scene.width, h = Scene.height
        var interior: [Float] = [], exterior: [Float] = []
        for y in 0..<h { for x in 0..<w {
            let a = matte.alpha[y * w + x]
            if Scene.interior(x, y) { interior.append(a) } else if Scene.exterior(x, y) { exterior.append(a) }
        } }
        let interiorAlpha = interior.reduce(0, +) / Float(interior.count)
        var agree = 0, total = 0
        for y in 0..<h { for x in 0..<w where Scene.interior(x, y) || Scene.exterior(x, y) {
            total += 1
            if (matte.alpha[y * w + x] > interiorAlpha / 2) == Scene.interior(x, y) { agree += 1 }
        } }
        // Invert I = (1 - a) B + a C in the estimated gamma, as the removal kernel does.
        var removedSq: Float = 0, leftSq: Float = 0, count: Float = 0
        for (frame, background) in zip(observed, truth) {
            for y in 0..<h { for x in 0..<w where Scene.interior(x, y) {
                let i = y * w + x
                let a = matte.alpha[i]
                let observedLinear = powf(frame[i * 3], matte.gamma)
                let recovered = powf(max((observedLinear - a * matte.color.x) / (1 - a), 0), 1 / matte.gamma)
                removedSq += (recovered - background[i]) * (recovered - background[i])
                leftSq += (frame[i * 3] - background[i]) * (frame[i * 3] - background[i])
                count += 1
            } }
        }
        return Metrics(interiorAlpha: interiorAlpha, exteriorMeanAlpha: exterior.reduce(0, +) / Float(exterior.count),
                       exteriorMaxAlpha: exterior.max() ?? 0, maskAgreement: Float(agree) / Float(total),
                       residualRatio: sqrt(removedSq / count) / sqrt(leftSq / count))
    }

    /// Recovers a known blend across opacity, gamma, noise and contrast. Tolerances follow from
    /// inverting the blend and the fit's trade-offs: removal residual <= 0.25, opacity within 50%,
    /// colour ±0.25, gamma ±0.35, mask agreement >= 95%, exterior mean < 0.01 and max < 0.1.
    func testSyntheticWatermarkRecoveryAgainstGroundTruth() throws {
        let scenes = [Scene(), Scene(opacity: 0.12), Scene(opacity: 0.35, gamma: 1.8),
                      Scene(opacity: 0.25, gamma: 2.4, noise: 0.015), Scene(opacity: 0.22, noise: 0.01, contrast: 0.35)]
        for scene in scenes {
            let (observed, truth) = scene.frames()
            let matte = try XCTUnwrap(estimate(observed), "no matte for \(scene)")
            let m = metrics(matte, observed: observed, truth: truth)
            print("Watermark metrics opacity=\(scene.opacity) gamma=\(scene.gamma) noise=\(scene.noise): \(m) fitted gamma=\(matte.gamma) colour=\(matte.color.x)")
            XCTAssertLessThanOrEqual(m.residualRatio, 0.25, "removal for \(scene)")
            XCTAssertEqual(m.interiorAlpha, scene.opacity, accuracy: scene.opacity * 0.5, "opacity for \(scene)")
            XCTAssertEqual(matte.color.x, scene.color, accuracy: 0.25, "colour for \(scene)")
            XCTAssertEqual(matte.gamma, scene.gamma, accuracy: 0.35, "gamma for \(scene)")
            XCTAssertGreaterThanOrEqual(m.maskAgreement, 0.95, "shape for \(scene)")
            XCTAssertLessThan(m.exteriorMeanAlpha, 0.01, "exterior opacity for \(scene)")
            XCTAssertLessThan(m.exteriorMaxAlpha, 0.1, "exterior opacity for \(scene)")
        }
    }

    /// Moving pictures with no mark, and a static opaque scene feature, are not watermarks.
    func testNoMatteWithoutATranslucentMark() {
        XCTAssertNil(estimate(Scene(opacity: 0, noise: 0.01).frames().observed), "matte found with no watermark")
        XCTAssertNil(estimate(Scene(noise: 0.01, opaqueFeature: true).frames().observed),
                     "a static opaque feature was reported as a translucent watermark")
    }

    private func overlayFixture() throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: "watermark-overlay", withExtension: "mp4"),
                      "watermark-overlay.mp4 is missing from the test bundle")
    }

    /// The overlay's mark, in normalised coordinates (see Scripts/generate-watermark-fixture.sh).
    private let overlayROI = CGRect(x: 450.0 / 640.0, y: 150.0 / 360.0, width: 150.0 / 640.0, height: 50.0 / 360.0)

    /// Cancelling an estimation already decoding frames ends promptly with `CancellationError`,
    /// rather than finishing the file or returning a matte.
    func testEstimationCancelledMidDecodeEndsPromptly() async throws {
        let url = try overlayFixture()
        let started = expectation(description: "decoding reached the first sampled frame")
        started.assertForOverFulfill = false
        let progress = OSAllocatedUnfairLock(initialState: [Double]())
        let estimation = Task {
            try await WatermarkMatteEstimator.estimate(url: url, normalizedROI: overlayROI, sampleCount: 200) { value in
                progress.withLock { $0.append(value) }
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 10)
        estimation.cancel()
        let ended = expectation(description: "cancelled estimation returns")
        let outcome = Task { () -> Result<WatermarkMatte?, Error> in
            let result = await estimation.result
            ended.fulfill()
            return result
        }
        await fulfillment(of: [ended], timeout: 5)
        switch await outcome.value {
        case .success: XCTFail("a cancelled estimation returned a result")
        case .failure(let error): XCTAssert(error is CancellationError, "unexpected error \(error)")
        }
        let reached = progress.withLock { $0.max() ?? 0 }
        XCTAssertLessThan(reached, 0.85, "estimation ran to the end of sampling despite cancellation")
    }

    /// Estimation B supersedes A mid-decode; A's cancellation and late cleanup must not clear
    /// B's task, progress or result, and B's matte is applied.
    @MainActor
    func testSupersededEstimationCannotOverwriteItsSuccessor() async throws {
        let player = MediaPlayer()
        try await player.load(url: try overlayFixture())
        defer { Task { await player.close() } }

        let roiA = CGRect(x: 0.05, y: 0.05, width: 0.3, height: 0.3)
        player.estimateWatermark(in: roiA)
        let taskA = try XCTUnwrap(player.watermarkTask)
        let idA = player.watermarkEstimationID
        let deadline = Date().addingTimeInterval(10)
        while (player.watermarkEstimationProgress ?? 0) <= 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(player.watermarkEstimationProgress ?? 0, 0, "A never reached frame sampling")

        player.estimateWatermark(in: overlayROI)
        let taskB = try XCTUnwrap(player.watermarkTask)
        let idB = try XCTUnwrap(player.watermarkEstimationID)
        XCTAssertNotEqual(idA, idB)

        // Let A finish its cancellation and cleanup while B is running.
        await taskA.value
        if player.pictureAdjustments.watermarkMatte == nil, player.watermarkError == nil {
            XCTAssertEqual(player.watermarkEstimationID, idB, "A's cleanup cleared B's ownership")
            XCTAssertNotNil(player.watermarkTask, "A's cleanup dropped B's task")
            XCTAssertNotNil(player.watermarkEstimationProgress, "A's cleanup cleared B's progress")
        }

        await taskB.value
        XCTAssertNil(player.watermarkEstimationID)
        XCTAssertNil(player.watermarkTask)
        XCTAssertNil(player.watermarkEstimationProgress)
        let matte = try XCTUnwrap(player.pictureAdjustments.watermarkMatte, "B's matte was not applied: \(player.watermarkError ?? "")")
        XCTAssertEqual(matte.normalizedROI, overlayROI, "the applied matte is not B's")
    }

    /// A translucent white mark over a changing picture, from Scripts/generate-watermark-fixture.sh.
    func testEncodedFileWatermark() async throws {
        let matte = try await WatermarkMatteEstimator.estimate(url: try overlayFixture(), normalizedROI: overlayROI, sampleCount: 30)
        let solved = try XCTUnwrap(matte, "Expected the overlay's matte to be detected")
        // The mark is 30% white, so it lifts the picture beneath it.
        XCTAssertGreaterThan((solved.alpha.max() ?? 0) * solved.color.x, 0.015)
    }
}
