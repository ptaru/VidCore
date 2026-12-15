import CoreMedia
import CoreVideo
import MediaCore
import XCTest

final class ColorTests: XCTestCase {
    func testPrimariesFollowH273() {
        XCTAssertEqual(ColorDescription.colorPrimaries(1), kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        XCTAssertEqual(ColorDescription.colorPrimaries(5), kCMFormatDescriptionColorPrimaries_EBU_3213)
        // 6 is SMPTE 170M, not EBU 3213.
        XCTAssertEqual(ColorDescription.colorPrimaries(6), kCMFormatDescriptionColorPrimaries_SMPTE_C)
        XCTAssertEqual(ColorDescription.colorPrimaries(7), kCMFormatDescriptionColorPrimaries_SMPTE_C)
        XCTAssertEqual(ColorDescription.colorPrimaries(9), kCMFormatDescriptionColorPrimaries_ITU_R_2020)
        XCTAssertEqual(ColorDescription.colorPrimaries(11), kCMFormatDescriptionColorPrimaries_DCI_P3)
        XCTAssertEqual(ColorDescription.colorPrimaries(12), kCMFormatDescriptionColorPrimaries_P3_D65)
        XCTAssertNil(ColorDescription.colorPrimaries(2))
    }

    func testTransferAndMatrix() {
        XCTAssertEqual(ColorDescription.transferFunction(6), kCMFormatDescriptionTransferFunction_ITU_R_709_2)
        XCTAssertEqual(ColorDescription.transferFunction(7), kCMFormatDescriptionTransferFunction_SMPTE_240M_1995)
        XCTAssertEqual(ColorDescription.transferFunction(8), kCMFormatDescriptionTransferFunction_Linear)
        XCTAssertEqual(ColorDescription.transferFunction(13), kCMFormatDescriptionTransferFunction_sRGB)
        XCTAssertEqual(ColorDescription.transferFunction(14), kCMFormatDescriptionTransferFunction_ITU_R_709_2)
        XCTAssertEqual(ColorDescription.transferFunction(15), kCMFormatDescriptionTransferFunction_ITU_R_709_2)
        XCTAssertEqual(ColorDescription.transferFunction(16), kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)
        XCTAssertEqual(ColorDescription.transferFunction(17), kCMFormatDescriptionTransferFunction_SMPTE_ST_428_1)
        XCTAssertEqual(ColorDescription.transferFunction(18), kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG)
        XCTAssertNil(ColorDescription.transferFunction(4))
        XCTAssertEqual(ColorDescription.transferTags(4)?.function, kCMFormatDescriptionTransferFunction_UseGamma)
        XCTAssertEqual(ColorDescription.transferTags(4)?.gamma, 2.2)
        XCTAssertEqual(ColorDescription.transferTags(5)?.function, kCMFormatDescriptionTransferFunction_UseGamma)
        XCTAssertEqual(ColorDescription.transferTags(5)?.gamma, 2.8)
        XCTAssertEqual(ColorDescription.yCbCrMatrix(6), kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4)
        XCTAssertEqual(ColorDescription.yCbCrMatrix(7), kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995)
        XCTAssertEqual(ColorDescription.yCbCrMatrix(9), kCMFormatDescriptionYCbCrMatrix_ITU_R_2020)
        XCTAssertNil(ColorDescription.yCbCrMatrix(10))
    }

    func testPixelBufferColourTagPrecedenceAndGammaPairing() throws {
        var output: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, nil, &output), kCVReturnSuccess)
        let buffer = try XCTUnwrap(output)
        func tag(_ key: CFString) -> String? { CVBufferCopyAttachment(buffer, key, nil) as? String }
        func gamma() -> Double? { CVBufferCopyAttachment(buffer, kCVImageBufferGammaLevelKey, nil) as? Double }

        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        MCVideoColorTags.apply(to: buffer, primaries: 5, transfer: 4, matrix: 7)
        XCTAssertEqual(tag(kCVImageBufferColorPrimariesKey), kCVImageBufferColorPrimaries_EBU_3213 as String)
        XCTAssertEqual(tag(kCVImageBufferYCbCrMatrixKey), kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String)
        XCTAssertEqual(tag(kCVImageBufferTransferFunctionKey), kCVImageBufferTransferFunction_UseGamma as String)
        XCTAssertEqual(gamma(), 2.2)

        MCVideoColorTags.apply(to: buffer, primaries: 2, transfer: 2, matrix: 2)
        XCTAssertEqual(tag(kCVImageBufferColorPrimariesKey), kCVImageBufferColorPrimaries_EBU_3213 as String)
        XCTAssertEqual(tag(kCVImageBufferYCbCrMatrixKey), kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String)
        XCTAssertEqual(gamma(), 2.2)

        MCVideoColorTags.apply(to: buffer, primaries: 9, transfer: 13, matrix: 2)
        XCTAssertEqual(tag(kCVImageBufferColorPrimariesKey), kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(tag(kCVImageBufferTransferFunctionKey), kCVImageBufferTransferFunction_sRGB as String)
        XCTAssertEqual(tag(kCVImageBufferYCbCrMatrixKey), kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String)
        XCTAssertNil(gamma())
    }

    func testConstantLuminanceKeepsCodeThroughPixelBufferAttachments() throws {
        var output: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, nil, &output), kCVReturnSuccess)
        let buffer = try XCTUnwrap(output)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)

        MCVideoColorTags.apply(to: buffer, primaries: 9, transfer: 14, matrix: 10)
        XCTAssertTrue(CVBufferHasAttachment(buffer, ColorDescription.bt2020ConstantLuminanceKey))
        XCTAssertFalse(CVBufferHasAttachment(buffer, kCVImageBufferYCbCrMatrixKey))

        MCVideoColorTags.apply(to: buffer, primaries: 9, transfer: 14, matrix: 9)
        XCTAssertFalse(CVBufferHasAttachment(buffer, ColorDescription.bt2020ConstantLuminanceKey))
        XCTAssertEqual(CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String,
                       kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
    }

    /// BT.2020 primaries, D65, 1000/0.005 nits, in the SEI's green, blue, red order.
    private let masteringPayload = Data([
        0x21, 0x34, 0x9B, 0xAA, 0x19, 0x96, 0x08, 0xFC, 0x8A, 0x48, 0x39, 0x08,
        0x3D, 0x13, 0x40, 0x42, 0x00, 0x98, 0x96, 0x80, 0x00, 0x00, 0x00, 0x32,
    ])

    func testMasteringDisplayRoundTripsSEIOrder() throws {
        let mastering = try XCTUnwrap(MasteringDisplayColorVolume(payload: masteringPayload))
        XCTAssertEqual(mastering.green, .init(x: 8500, y: 39850))
        XCTAssertEqual(mastering.blue, .init(x: 6550, y: 2300))
        XCTAssertEqual(mastering.red, .init(x: 35400, y: 14600))
        XCTAssertEqual(mastering.whitePoint, .init(x: 15635, y: 16450))
        XCTAssertEqual(mastering.payload, masteringPayload)
    }

    func testMasteringDisplayFromMatroskaValuesWritesSEIOrder() {
        let mastering = MasteringDisplayColorVolume(
            red: .init(cieX: 0.708, cieY: 0.292), green: .init(cieX: 0.170, cieY: 0.797),
            blue: .init(cieX: 0.131, cieY: 0.046), whitePoint: .init(cieX: 0.3127, cieY: 0.3290),
            maxLuminanceNits: 1000, minLuminanceNits: 0.005)
        XCTAssertEqual(mastering.payload, masteringPayload)
    }

    func testMasteringDisplayAssignsPrimariesByCoordinates() throws {
        // Red, green, blue order, as some encoders write it.
        var reordered = Data(masteringPayload[8..<12] + masteringPayload[0..<8])
        reordered.append(masteringPayload[12...])
        XCTAssertEqual(MasteringDisplayColorVolume(payload: reordered)?.payload, masteringPayload)
        XCTAssertNil(MasteringDisplayColorVolume(payload: masteringPayload.prefix(23)))
    }

    func testContentLightLevel() throws {
        let level = try XCTUnwrap(ContentLightLevel(payload: Data([0x03, 0xE8, 0x01, 0x90])))
        XCTAssertEqual(level, ContentLightLevel(maxCLL: 1000, maxFALL: 400))
        XCTAssertEqual(level.payload, Data([0x03, 0xE8, 0x01, 0x90]))
        XCTAssertNil(ContentLightLevel(payload: Data([1, 2, 3])))
    }
}
