import Foundation
import XCTest
@testable import VidCoreEngine

/// Implicit SBR detection (spec 2.24) and the loudness box (spec 2.19).
final class AirPlayAACLoudnessTests: XCTestCase {
    private typealias Signalling = AirPlayAACSignalling

    // AAC-LC, 24 kHz, stereo: object type 2, index 6, channels 2.
    private let lc24k = Data([0x13, 0x10])
    // AAC-LC, 48 kHz, stereo.
    private let lc48k = Data([0x11, 0x90])
    // HE-AAC hierarchical: object type 5, 24 kHz, stereo, extension 48 kHz, core AAC-LC.
    private let heExplicit = Data([0x2B, 0x11, 0x88, 0x00])
    // AAC-LC 24 kHz with the backward-compatible SBR extension (0x2B7, type 5, present, 48 kHz).
    private let lcWithSyncExtension = Data([0x13, 0x10, 0x56, 0xE5, 0x98])

    func testImplicitSBRIsDetected() {
        XCTAssertTrue(Signalling.signalsSBRImplicitly(audioSpecificConfig: lc24k, probedProfile: 4, probedSampleRate: 48_000))
        // Twice the configured rate alone is enough.
        XCTAssertTrue(Signalling.signalsSBRImplicitly(audioSpecificConfig: lc24k, probedProfile: 1, probedSampleRate: 48_000))
        // HE-AAC v2 decoded from an LC configuration.
        XCTAssertTrue(Signalling.signalsSBRImplicitly(audioSpecificConfig: lc24k, probedProfile: 28, probedSampleRate: 48_000))
        // ADTS has no configuration: any SBR found is implicit.
        XCTAssertTrue(Signalling.signalsSBRImplicitly(audioSpecificConfig: nil, probedProfile: 4, probedSampleRate: 48_000))
    }

    func testPlainAndExplicitAACAreLeftAlone() {
        XCTAssertFalse(Signalling.signalsSBRImplicitly(audioSpecificConfig: lc48k, probedProfile: 1, probedSampleRate: 48_000))
        XCTAssertFalse(Signalling.signalsSBRImplicitly(audioSpecificConfig: heExplicit, probedProfile: 4, probedSampleRate: 48_000))
        XCTAssertFalse(Signalling.signalsSBRImplicitly(
            audioSpecificConfig: lcWithSyncExtension, probedProfile: 4, probedSampleRate: 48_000))
        XCTAssertFalse(Signalling.signalsSBRImplicitly(audioSpecificConfig: nil, probedProfile: 1, probedSampleRate: 44_100))
        XCTAssertEqual(Signalling.parse(lc24k)?.sampleRate, 24_000)
        XCTAssertEqual(Signalling.parse(lcWithSyncExtension)?.explicitSBR, true)
    }

    func testImplicitSBRIsReencoded() {
        typealias Audio = AirPlaySourceFacts.Audio
        XCTAssertEqual(AirPlayDeliveryPlanner.audioRenditions(for: Audio(codecName: "aac", channels: 2, signalsSBRImplicitly: true)),
                       [.aac(channels: 2)])
        XCTAssertEqual(AirPlayDeliveryPlanner.audioRenditions(for: Audio(codecName: "aac", channels: 6, signalsSBRImplicitly: true)),
                       [.aac(channels: 6), .aac(channels: 2)])
        XCTAssertEqual(AirPlayDeliveryPlanner.audioRenditions(for: Audio(codecName: "aac", channels: 2)),
                       [.copy(codecName: "aac", channels: 2, hasJointObjectCoding: false)])
    }

    func testDialogueNormalisation() {
        // AC-3 48 kHz, bsid 8, bsmod 0, acmod 2 (dsurmod), lfeon 0, dialnorm 24.
        // Bits from byte 5: 01000 000 010 00 0 11000
        let ac3 = Data([0x0B, 0x77, 0, 0, 0x1C, 0x40, 0x43, 0x00, 0])
        XCTAssertEqual(AirPlayLoudnessBox.dialogueNormalisation(ac3), -24)
        // E-AC-3: strmtyp 0, substreamid 0, frmsiz, fscod 0, numblkscod 3, acmod 7, lfeon 1, bsid 16, dialnorm 27.
        // 00 000 00000000000 00 11 111 1 10000 11011
        let eac3 = Data([0x0B, 0x77, 0x00, 0x00, 0x3F, 0x86, 0xC0, 0])
        XCTAssertEqual(AirPlayLoudnessBox.dialogueNormalisation(eac3), -27)
        // A reserved 0 reads as -31.
        XCTAssertEqual(AirPlayLoudnessBox.dialogueNormalisation(Data([0x0B, 0x77, 0, 0, 0x1C, 0x40, 0x40, 0x00, 0])), -31)
        XCTAssertNil(AirPlayLoudnessBox.dialogueNormalisation(Data([0xFF, 0xF1, 0x50, 0x80, 0, 0, 0, 0])))
    }

    func testLoudnessBoxLayout() {
        let box = [UInt8](AirPlayLoudnessBox.box(programLoudness: -24))
        XCTAssertEqual(box.count, 8 + 8 + 4 + 7 + 3)
        XCTAssertEqual(String(decoding: box[4..<8], as: UTF8.self), "ludt")
        XCTAssertEqual(String(decoding: box[12..<16], as: UTF8.self), "tlou")
        XCTAssertEqual(box[26], 1) // measurement_count
        XCTAssertEqual(box[27], 1) // program loudness
        XCTAssertEqual(box[28], 135) // (-24 + 57.75) * 4
        XCTAssertEqual(box[29], 0x01) // system unknown, reliability unverified
    }

    func testLoudnessBoxIsInsertedIntoTheTrack() {
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            let size = UInt32(payload.count + 8)
            return withUnsafeBytes(of: size.bigEndian, Array.init) + Array(type.utf8) + payload
        }
        let trak = box("trak", box("tkhd", [1, 2, 3, 4]))
        let initSegment = Data(box("ftyp", [0, 0, 0, 0]) + box("moov", box("mvhd", [9]) + trak + box("mvex", [])))
        let ludt = AirPlayLoudnessBox.box(programLoudness: -24)
        guard let patched = AirPlayLoudnessBox.inserting(ludt, intoTrackOf: initSegment) else {
            return XCTFail("not inserted")
        }
        let expected = box("ftyp", [0, 0, 0, 0])
            + box("moov", box("mvhd", [9]) + box("trak", box("tkhd", [1, 2, 3, 4]) + box("udta", [UInt8](ludt))) + box("mvex", []))
        XCTAssertEqual([UInt8](patched), expected)
        XCTAssertNil(AirPlayLoudnessBox.inserting(ludt, intoTrackOf: Data(box("ftyp", []))))
    }
}
