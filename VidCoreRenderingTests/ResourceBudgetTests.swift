import XCTest
@testable import VidCoreEngine

final class ResourceBudgetTests: XCTestCase {
    private func demanding() -> VideoProcessingSettings {
        var settings = VideoProcessingSettings()
        settings.neuralModel = "Model.mlmodelc"
        settings.smoothMotion = true
        settings.superResolution = true
        settings.denoise = .high
        settings.deband = .high
        return settings
    }

    func testNormalPressureLeavesSettingsAlone() {
        let settings = demanding()
        XCTAssertEqual(GPUResourceBudget.limit(settings, at: .normal), settings)
    }

    func testElevatedDropsHeavyOptionalStages() {
        let limited = GPUResourceBudget.limit(demanding(), at: .elevated)
        XCTAssertNil(limited.neuralModel)
        XCTAssertFalse(limited.smoothMotion)
        XCTAssertTrue(limited.superResolution)
        XCTAssertEqual(limited.deband, .high)

        var request = VideoEnhancementRequest(denoise: .low, upscale: 2, interpolationRate: 120)
        request = GPUResourceBudget.limit(request, at: .elevated)
        XCTAssertEqual(request.interpolationRate, 0)
        XCTAssertEqual(request.upscale, 2)
    }

    func testCriticalDropsEnhancementAndAQualityStep() {
        let limited = GPUResourceBudget.limit(demanding(), at: .critical)
        XCTAssertFalse(limited.superResolution)
        XCTAssertEqual(limited.denoise, .off)
        XCTAssertEqual(limited.deband, .low)

        let request = GPUResourceBudget.limit(
            VideoEnhancementRequest(denoise: .low, upscale: 2, interpolationRate: 120), at: .critical)
        XCTAssertFalse(request.isActive)
    }

    func testGPUPressureHysteresis() {
        typealias B = GPUResourceBudget
        XCTAssertEqual(B.gpuPressure(share: 0.5, current: .normal), .normal)
        XCTAssertEqual(B.gpuPressure(share: 0.9, current: .normal), .elevated)
        XCTAssertEqual(B.gpuPressure(share: 0.97, current: .elevated), .critical)
        // Easing needs the share to fall well below where it rose.
        XCTAssertEqual(B.gpuPressure(share: 0.9, current: .critical), .critical)
        XCTAssertEqual(B.gpuPressure(share: 0.8, current: .critical), .elevated)
        XCTAssertEqual(B.gpuPressure(share: 0.8, current: .elevated), .elevated)
        XCTAssertEqual(B.gpuPressure(share: 0.7, current: .elevated), .normal)
    }

    func testRisingPressureRequestsOneTrim() {
        let budget = GPUResourceBudget(device: nil)
        let start = budget.trimGeneration
        budget.simulateSystemPressure(.elevated)
        XCTAssertEqual(budget.trimGeneration, start + 1)
        budget.simulateSystemPressure(.elevated)
        XCTAssertEqual(budget.trimGeneration, start + 1)
        budget.simulateSystemPressure(.normal)
        XCTAssertEqual(budget.pressure, .normal)
        XCTAssertEqual(budget.trimGeneration, start + 1)
    }
}
