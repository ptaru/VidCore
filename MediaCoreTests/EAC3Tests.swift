import AudioToolbox
import CoreMedia
import MediaCore
import XCTest

final class EAC3Tests: XCTestCase {
    /// An E-AC-3 syncframe: 48 kHz, six blocks, bsid 16, no mixing or info metadata.
    private func eac3Frame(
        dependent: Bool = false, acmod: Int, lfeon: Int, channelMap: Int? = nil,
        complexity: Int? = nil, bytes: Int = 128
    ) -> Data {
        var w = BitWriter()
        w.write(0x0B77, bits: 16)
        w.write(dependent ? 1 : 0, bits: 2)  // strmtyp
        w.write(0, bits: 3)  // substreamid
        w.write(bytes / 2 - 1, bits: 11)  // frmsiz
        w.write(0, bits: 2)  // fscod 48 kHz
        w.write(3, bits: 2)  // numblkscod: six blocks
        w.write(acmod, bits: 3)
        w.write(lfeon, bits: 1)
        w.write(16, bits: 5)  // bsid
        w.write(31, bits: 5)  // dialnorm
        w.write(0, bits: 1)  // compre
        if dependent {
            w.write(channelMap == nil ? 0 : 1, bits: 1)
            if let channelMap { w.write(channelMap, bits: 16) }
        }
        w.write(0, bits: 1)  // mixmdate
        w.write(0, bits: 1)  // infomdate
        if let complexity {
            w.write(1, bits: 1)  // addbsie
            w.write(1, bits: 6)  // addbsil: two bytes
            w.write(0, bits: 7)
            w.write(1, bits: 1)  // flag_ec3_extension_type_a
            w.write(complexity, bits: 8)
        } else {
            w.write(0, bits: 1)
        }
        var data = w.data
        data.append(Data(repeating: 0, count: bytes - data.count))
        return data
    }

    /// A 5.1 bed with JOC, extended to 7.1 by a dependent substream carrying Lrs/Rrs.
    private var atmosAccessUnit: Data {
        eac3Frame(acmod: 7, lfeon: 1, complexity: 16)
            + eac3Frame(dependent: true, acmod: 2, lfeon: 0, channelMap: 1 << (15 - 6))
    }

    func testParsesIndependentSyncFrame() throws {
        let frame = try XCTUnwrap(EAC3.syncFrame(atmosAccessUnit))
        XCTAssertEqual(frame.streamType, 0)
        XCTAssertEqual(frame.frameBytes, 128)
        XCTAssertEqual(frame.sampleRate, 48_000)
        XCTAssertEqual(frame.samplesPerFrame, 1536)
        XCTAssertEqual(frame.bsid, 16)
        XCTAssertEqual(frame.complexityIndex, 16)
        XCTAssertFalse(frame.isAC3)
    }

    func testParsesDependentChannelMap() throws {
        let frame = try XCTUnwrap(EAC3.syncFrame(atmosAccessUnit.dropFirst(128)))
        XCTAssertEqual(frame.streamType, 1)
        XCTAssertEqual(frame.channelMap, 0x0200)
        XCTAssertNil(frame.complexityIndex)
    }

    func testSixByteHeaderDecodesHalfRateAndSubstreamFields() throws {
        let ac3 = try XCTUnwrap(EAC3.SyncFrameHeader(prefix: 0x0B77_0000_4048))
        XCTAssertEqual(ac3.sampleRate, 22_050) // 44.1 kHz halved by bsid 9.
        XCTAssertEqual(ac3.frameBytes, 138)
        XCTAssertEqual(ac3.blocks, 6)
        XCTAssertEqual(ac3.streamType, 0)
        XCTAssertEqual(ac3.substreamID, 0)

        let eac3 = try XCTUnwrap(EAC3.SyncFrameHeader(prefix: 0x0B77_5807_D080))
        XCTAssertEqual(eac3.sampleRate, 22_050) // fscod2 = 1.
        XCTAssertEqual(eac3.frameBytes, 16)
        XCTAssertEqual(eac3.blocks, 6)
        XCTAssertEqual(eac3.streamType, 1)
        XCTAssertEqual(eac3.substreamID, 3)

        XCTAssertNil(EAC3.SyncFrameHeader(prefix: 0x0B77_5807_D088)) // bsid 17.
        XCTAssertNil(EAC3.SyncFrameHeader(prefix: 0x0B76_5807_D080)) // Invalid syncword.
        XCTAssertNil(try XCTUnwrap(EAC3.SyncFrameHeader(prefix: 0x0B77_5807_F080)).sampleRate)
    }

    func testDEC3PayloadDescribesDependentSubstreamAndJOC() {
        XCTAssertEqual(EAC3.dec3Payload(accessUnit: atmosAccessUnit), Data([0x02, 0x00, 0x20, 0x0F, 0x02, 0x02, 0x01, 0x10]))
        XCTAssertEqual(
            EAC3.dec3Payload(accessUnit: eac3Frame(acmod: 7, lfeon: 1)), Data([0x01, 0x00, 0x20, 0x0F, 0x00]))
        XCTAssertNil(EAC3.dec3Payload(accessUnit: Data([0, 1, 2, 3, 4, 5])))
    }

    func testChannelLocationMapsChanmapBits() {
        XCTAssertEqual(EAC3.channelLocation(1 << (15 - 5)), 1 << 0)  // Lc/Rc
        XCTAssertEqual(EAC3.channelLocation(1 << (15 - 6)), 1 << 1)  // Lrs/Rrs
        XCTAssertEqual(EAC3.channelLocation(1 << (15 - 12)), 1 << 7)  // Vhc
        XCTAssertEqual(EAC3.channelLocation(1 << (15 - 13)), 0)  // Lts/Rts has no chan_loc bit
        XCTAssertEqual(EAC3.channelLocation(1 << (15 - 14)), 1 << 8)  // LFE2
    }

    func testParsesAC3Core() throws {
        var w = BitWriter()
        w.write(0x0B77, bits: 16)
        w.write(0, bits: 16)  // crc1
        w.write(0, bits: 2)  // fscod 48 kHz
        w.write(30, bits: 6)  // frmsizecod: 448 kbps
        w.write(8, bits: 5)  // bsid
        w.write(5, bits: 3)  // bsmod
        w.write(7, bits: 3)  // acmod 3/2
        w.write(0, bits: 2)  // cmixlev
        w.write(0, bits: 2)  // surmixlev
        w.write(1, bits: 1)  // lfeon
        let frame = try XCTUnwrap(EAC3.syncFrame(w.data + Data(count: 8)))
        XCTAssertTrue(frame.isAC3)
        XCTAssertEqual(frame.frameBytes, 1792)
        XCTAssertEqual(frame.sampleRate, 48_000)
        XCTAssertEqual(frame.bsmod, 5)
        XCTAssertEqual(frame.acmod, 7)
        XCTAssertEqual(frame.lfeon, 1)
    }

    func testSyncwordOffset() {
        XCTAssertEqual(EAC3.syncwordOffset(in: Data([0, 0, 0x0B, 0x77])), 2)
        XCTAssertNil(EAC3.syncwordOffset(in: Data([0x0B])))
    }

    func testDEC3BoxWrapsPayloadOnce() {
        let payload = Data([0x01, 0x00, 0x20, 0x0F, 0x00])
        let box = EAC3.dec3Box(payload)
        XCTAssertEqual(box.prefix(8), Data([0, 0, 0, 13]) + Data("dec3".utf8))
        XCTAssertEqual(EAC3.dec3Box(box), box)
    }

    func testCoreAudioReportsAtmosOnlyForJOC() throws {
        let atmosPayload = try XCTUnwrap(EAC3.dec3Payload(accessUnit: atmosAccessUnit))
        let atmos = try XCTUnwrap(EAC3AudioFormat(sampleRate: 48_000, channels: 8, dec3Box: EAC3.dec3Box(atmosPayload)))
        XCTAssertTrue(atmos.isAtmos)
        XCTAssertEqual(CMAudioFormatDescriptionGetStreamBasicDescription(atmos.description)?.pointee.mFormatID, kAudioFormatEnhancedAC3)

        let bedPayload = try XCTUnwrap(EAC3.dec3Payload(accessUnit: eac3Frame(acmod: 7, lfeon: 1)))
        let bed = try XCTUnwrap(EAC3AudioFormat(sampleRate: 48_000, channels: 6, dec3Box: EAC3.dec3Box(bedPayload)))
        XCTAssertFalse(bed.isAtmos)
    }

    func testISOSampleEntryParsesThroughCoreMedia() throws {
        let payload = try XCTUnwrap(EAC3.dec3Payload(accessUnit: atmosAccessUnit))
        let entry = try XCTUnwrap(EAC3.isoSampleEntry(dec3Payload: payload, sampleRate: 48_000))
        var description: CMAudioFormatDescription?
        let status = entry.withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreateFromBigEndianSoundDescriptionData(
                allocator: kCFAllocatorDefault,
                bigEndianSoundDescriptionData: bytes.bindMemory(to: UInt8.self).baseAddress!,
                size: bytes.count, flavor: .isoFamily, formatDescriptionOut: &description)
        }
        XCTAssertEqual(status, noErr)
        let asbd = try XCTUnwrap(description.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee })
        XCTAssertEqual(asbd.mFormatID, kAudioFormatEnhancedAC3)
        XCTAssertEqual(asbd.mSampleRate, 48_000)
        XCTAssertNil(EAC3.isoSampleEntry(dec3Payload: payload, sampleRate: 24_000))
    }
}
