import Foundation
import MediaCore

enum EBMLBlockParsingHelpers {
    static func splitFrameSizesStreaming(
        reader: EBMLStreamingRangeReader,
        payloadEnd: Int64,
        lacingMode: Int
    ) async throws -> [Int] {
        let dataBytesRemaining = Int(payloadEnd - reader.absoluteOffset)
        guard dataBytesRemaining > 0 else { return [] }

        switch lacingMode {
        case 0:
            return [dataBytesRemaining]
        case 1:
            let frameCount = Int(try await reader.readByte()) + 1
            guard frameCount > 0 else { return [] }
            var sizes: [Int] = []
            var consumed = 0
            for _ in 0..<(frameCount - 1) {
                var size = 0
                while true {
                    guard reader.absoluteOffset < payloadEnd else {
                        throw MKVProviderError.invalidData("Invalid Xiph lacing payload")
                    }
                    let byte = Int(try await reader.readByte())
                    size += byte
                    if byte < 255 { break }
                }
                sizes.append(size)
                consumed += size
            }
            let last = Int(payloadEnd - reader.absoluteOffset) - consumed
            guard last >= 0 else { throw MKVProviderError.invalidData("Invalid Xiph lacing sizes") }
            sizes.append(last)
            return sizes
        case 2:
            let frameCount = Int(try await reader.readByte()) + 1
            guard frameCount > 0 else { return [] }
            let total = Int(payloadEnd - reader.absoluteOffset)
            guard total >= frameCount, total % frameCount == 0 else {
                throw MKVProviderError.invalidData("Invalid fixed-size lacing payload")
            }
            return Array(repeating: total / frameCount, count: frameCount)
        case 3:
            let frameCount = Int(try await reader.readByte()) + 1
            guard frameCount > 0 else { return [] }
            if frameCount == 1 {
                return [Int(payloadEnd - reader.absoluteOffset)]
            }

            var sizes: [Int] = []
            let firstSizeVINT = try await readEBMLLaceVIntStreaming(reader: reader, payloadEnd: payloadEnd)
            var runningSize = Int(firstSizeVINT.value)
            guard runningSize >= 0 else {
                throw MKVProviderError.invalidData("Invalid EBML lace first size")
            }
            sizes.append(runningSize)

            for _ in 0..<(frameCount - 2) {
                let deltaVINT = try await readEBMLLaceVIntStreaming(reader: reader, payloadEnd: payloadEnd)
                let signedDelta = signedLaceValue(unsigned: deltaVINT.value, vintLength: deltaVINT.length)
                let (nextSize, overflow) = runningSize.addingReportingOverflow(Int(signedDelta))
                guard !overflow else { throw MKVProviderError.invalidData("EBML lace delta overflow") }
                runningSize = nextSize
                guard runningSize >= 0 else { throw MKVProviderError.invalidData("Invalid EBML lace delta") }
                sizes.append(runningSize)
            }

            var consumed = 0
            let available = Int(payloadEnd - reader.absoluteOffset)
            for size in sizes {
                guard size <= available - consumed else { throw MKVProviderError.invalidData("Invalid EBML lacing sizes") }
                consumed += size
            }
            let last = available - consumed
            guard last >= 0 else { throw MKVProviderError.invalidData("Invalid EBML lacing sizes") }
            sizes.append(last)
            return sizes
        default:
            throw MKVProviderError.invalidData("Unsupported lacing mode \(lacingMode)")
        }
    }

    // ETSI TS 102 366 Annex E: walk syncframe headers in the access unit;
    // substream 0 carries the primary program while other substreams run alongside it.
    static func eac3Duration(packetSize: Int, sampleRate: Double?,
                             readHeader: (Int) async throws -> UInt64) async rethrows -> Double? {
        var offset = 0
        var rate = sampleRate
        var samples = 0
        var independentBlocks: Int?
        while packetSize - offset >= 6 {
            let prefix = try await readHeader(offset)
            guard let header = EAC3.SyncFrameHeader(prefix: prefix), let sampleRate = header.sampleRate,
                  header.streamType != 3, header.frameBytes >= 6,
                  header.frameBytes <= packetSize - offset else { return nil }
            let frameRate = Double(sampleRate)
            guard rate == nil || rate == frameRate else { return nil }
            rate = frameRate

            let blocks = header.blocks
            if header.streamType == 1 {
                guard independentBlocks == blocks else { return nil }
            } else {
                independentBlocks = blocks
                if header.substreamID == 0 {
                    let (total, overflow) = samples.addingReportingOverflow(blocks * 256)
                    guard !overflow else { return nil }
                    samples = total
                } else {
                    guard samples > 0 else { return nil }
                }
            }
            offset += header.frameBytes
        }
        guard offset == packetSize, samples > 0, let rate else { return nil }
        return Double(samples) / rate
    }

    // The first ALAC channel element can override the cookie's maximum frame length.
    static func alacDuration(header: UInt64, count: Int, frameLength: Int?, sampleRate: Double?) -> Double? {
        guard let frameLength, let sampleRate, sampleRate > 0, count >= 3 else { return nil }
        let control = header >> ((count - 3) * 8)
        let tag = control >> 21
        let unused = (control >> 5) & 0xfff
        guard tag == 0 || tag == 1 || tag == 3, unused == 0, control & 0x0c != 0x0c else { return nil }
        var samples = frameLength
        if control & 0x10 != 0 {
            guard count == 7 else { return nil }
            samples = Int((header >> 1) & 0xffff_ffff)
            guard samples > 0, samples <= frameLength else { return nil }
        }
        return Double(samples) / sampleRate
    }

    // FLAC frame header (RFC 9639 section 9.1), including the CRC-8.
    static func flacDuration(header: Data, sampleRate: Double?) -> Double? {
        let bytes = [UInt8](header)
        guard bytes.count >= 6, bytes[0] == 0xff, bytes[1] & 0xfe == 0xf8,
              bytes[3] & 1 == 0 else { return nil }
        let blockCode = Int(bytes[2] >> 4)
        let rateCode = Int(bytes[2] & 15)
        guard blockCode != 0, rateCode != 15 else { return nil }

        // The UTF-8-style frame/sample number precedes any explicit block size.
        let leadingOnes = (~bytes[4]).leadingZeroBitCount
        let numberLength = leadingOnes == 0 ? 1 : leadingOnes
        let blockSizeBytes = blockCode == 6 ? 1 : blockCode == 7 ? 2 : 0
        let rateBytes = rateCode < 12 ? 0 : rateCode == 12 ? 1 : 2
        let blockOffset = 4 + numberLength
        let rateOffset = blockOffset + blockSizeBytes
        let crcOffset = rateOffset + rateBytes
        guard leadingOnes != 1, numberLength <= (bytes[1] & 1 == 0 ? 6 : 7),
              crcOffset < bytes.count,
              bytes[5..<blockOffset].allSatisfy({ $0 & 0xc0 == 0x80 }) else { return nil }

        var crc: UInt8 = 0
        for byte in bytes[...crcOffset] {
            crc ^= byte
            for _ in 0..<8 { crc = (crc << 1) ^ (crc & 0x80 == 0 ? 0 : 0x07) }
        }
        guard crc == 0 else { return nil }

        func uint(at offset: Int, count: Int) -> Int {
            bytes[offset..<(offset + count)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let samples: Int
        switch blockCode {
        case 1: samples = 192
        case 2...5: samples = 576 << (blockCode - 2)
        case 6, 7: samples = 1 + uint(at: blockOffset, count: blockSizeBytes)
        default: samples = 256 << (blockCode - 8)
        }
        let rate: Double?
        switch rateCode {
        case 0: rate = sampleRate
        case 12: rate = Double(bytes[rateOffset]) * 1000
        case 13: rate = Double(uint(at: rateOffset, count: rateBytes))
        case 14: rate = Double(uint(at: rateOffset, count: rateBytes)) * 10
        default: rate = [88_200, 176_400, 192_000, 8_000, 16_000, 22_050,
                         24_000, 32_000, 44_100, 48_000, 96_000][rateCode - 1]
        }
        guard samples <= 65_535, let rate, rate.isFinite, rate > 0,
              sampleRate == nil || sampleRate == rate else { return nil }
        return Double(samples) / rate
    }

    static func mp3Duration(header: UInt64, packetSize: Int, sampleRate: Double?) -> Double? {
        let version = Int((header >> 19) & 3)
        let rateCode = Int((header >> 10) & 3)
        let bitrateCode = Int((header >> 12) & 15)
        guard packetSize > 4, header >> 21 == 0x7ff, (header >> 17) & 3 == 1,
              version != 1, rateCode != 3, bitrateCode != 15 else { return nil }

        let isMPEG1 = version == 3
        let rate = [44_100, 48_000, 32_000][rateCode] >> (isMPEG1 ? 0 : version == 2 ? 1 : 2)
        guard sampleRate == nil || sampleRate == Double(rate) else { return nil }
        if bitrateCode != 0 {
            let bitrates = isMPEG1 ? [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
                                  : [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
            let padding = Int((header >> 9) & 1)
            let bytes = (isMPEG1 ? 144_000 : 72_000) * bitrates[bitrateCode - 1] / rate + padding
            guard bytes == packetSize else { return nil }
        }
        return Double(isMPEG1 ? 1152 : 576) / Double(rate)
    }

    // RFC 6716 section 3: frame duration and count are encoded in the TOC.
    static func opusDuration(header: Data) throws -> Double {
        try opusDuration(header: header.prefix(2).reduce(0) { ($0 << 8) | UInt64($1) }, count: min(2, header.count))
    }

    static func opusDuration(header: UInt64, count headerCount: Int) throws -> Double {
        guard headerCount > 0 else { throw MKVProviderError.invalidData("Empty Opus packet") }
        let toc = UInt8(truncatingIfNeeded: header >> ((headerCount - 1) * 8))
        let config = Int(toc >> 3)
        let milliseconds: Double
        if config >= 16 { milliseconds = 2.5 * Double(1 << (config & 3)) }
        else if config >= 12 { milliseconds = Double(10 << (config & 1)) }
        else { milliseconds = [10, 20, 40, 60][config & 3] }
        let count: Int
        switch toc & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default:
            guard headerCount >= 2 else { throw MKVProviderError.invalidData("Truncated Opus frame count") }
            count = Int(header & 63)
        }
        guard count > 0, milliseconds * Double(count) <= 120 else {
            throw MKVProviderError.invalidData("Invalid Opus packet duration")
        }
        return milliseconds * Double(count) / 1000
    }

    static func applyingPadding(_ padding: Int64?, to input: [MKVSampleModel]) throws -> [MKVSampleModel] {
        guard let padding, padding != 0 else { return input }
        guard padding != Int64.min else { throw MKVProviderError.invalidData("DiscardPadding magnitude overflows") }
        var samples = input
        var remaining = abs(padding)
        let indices = padding < 0 ? Array(samples.indices) : Array(samples.indices.reversed())
        for index in indices {
            guard let duration = samples[index].duration,
                  let nanos = Int64(exactly: (duration * 1_000_000_000).rounded()), nanos > 0 else {
                throw MKVProviderError.invalidData("DiscardPadding requires a resolved packet duration")
            }
            let trim = min(remaining, nanos)
            if padding < 0 { samples[index].trimStartNanoseconds = trim }
            else { samples[index].trimEndNanoseconds = trim }
            remaining -= trim
            if remaining == 0 { break }
        }
        guard remaining == 0 else { throw MKVProviderError.invalidData("DiscardPadding exceeds block duration") }
        return samples
    }

    static func appendSamples(
        parsed: ParsedBlockPayload,
        info: EBMLClusterTrackInfo,
        blockDurationTimecodeTicks: UInt64?,
        timecodeScale: UInt64,
        referenceBlocks: [Int64],
        discardPaddingNanoseconds: Int64?,
        packetDurations: [Double?] = [],
        appendSample: (Int, MKVSampleModel) -> Void
    ) throws {
        try MKVAudioTimingPolicy.validateDiscardPadding(discardPaddingNanoseconds, codec: info.codec)
        let keyframe: Bool
        if info.type == .video {
            if parsed.isSimpleBlock {
                keyframe = (parsed.flags & 0x80) != 0
            } else {
                keyframe = referenceBlocks.isEmpty
            }
        } else {
            keyframe = true
        }

        // ALAC can override the nominal frame length on any packet, including at EOF.
        let alacDefault = info.alacFrameLength == nil ? nil : info.frameDuration.flatMap {
            $0 > 0 ? Double($0) / 1_000_000_000 : nil
        }
        let frameDuration = info.codec == "A_OPUS" ? nil : perFrameDurationSeconds(
            frameCount: parsed.frameSizes.count,
            blockDurationTimecodeTicks: blockDurationTimecodeTicks,
            timecodeScale: timecodeScale,
            trackDefaultDurationNanoseconds: alacDefault == nil ? info.frameDuration : nil,
            sampleRate: info.sampleRate,
            samplesPerFrame: MKVAudioFormatPolicy.isMP3(codecID: info.codec) ? nil : info.samplesPerFrame
        )

        let hasPadding = (discardPaddingNanoseconds ?? 0) != 0
        var blockSamples: [MKVSampleModel] = []
        if hasPadding { blockSamples.reserveCapacity(parsed.frameSizes.count) }
        var runningPTS = parsed.basePTS
        var runningOffset = parsed.firstFrameDataOffset
        for (idx, frameSize) in parsed.frameSizes.enumerated() {
            let pts = frameDuration.map { parsed.basePTS + Double(idx) * $0 } ?? runningPTS
            let duration = frameDuration ?? (idx < packetDurations.count ? packetDurations[idx] : nil) ?? alacDefault
            if let duration { runningPTS += duration }


            let sample = MKVSampleModel(
                pts: pts,
                dts: nil,
                duration: duration,
                offset: runningOffset,
                size: frameSize,
                keyframe: keyframe,
                isInvisible: info.type == .video && (parsed.flags & 0x08) != 0
            )
            if hasPadding { blockSamples.append(sample) }
            else { appendSample(parsed.trackNumber, sample) }
            runningOffset += Int64(frameSize)
        }
        for sample in try applyingPadding(discardPaddingNanoseconds, to: blockSamples) {
            appendSample(parsed.trackNumber, sample)
        }
    }

    private static func readEBMLLaceVIntStreaming(
        reader: EBMLStreamingRangeReader,
        payloadEnd: Int64
    ) async throws -> (value: Int64, length: Int) {
        let parsed = try await reader.readVINT(endingAt: payloadEnd)
        return (parsed.value, parsed.length)
    }

    private static func perFrameDurationSeconds(
        frameCount: Int,
        blockDurationTimecodeTicks: UInt64?,
        timecodeScale: UInt64,
        trackDefaultDurationNanoseconds: Int64?,
        sampleRate: Double?,
        samplesPerFrame: Int?
    ) -> Double? {
        guard frameCount > 0 else { return nil }

        if let blockDurationTimecodeTicks, blockDurationTimecodeTicks > 0 {
            // Matroska BlockDuration is expressed in segment timecode ticks.
            let blockDurationSeconds =
                (Double(blockDurationTimecodeTicks) * Double(timecodeScale)) / 1_000_000_000.0
            let perFrameFromBlockDuration = blockDurationSeconds / Double(frameCount)
            if perFrameFromBlockDuration.isFinite, perFrameFromBlockDuration > 0 {
                return perFrameFromBlockDuration
            }
        }
        if let trackDefaultDurationNanoseconds, trackDefaultDurationNanoseconds > 0 {
            return Double(trackDefaultDurationNanoseconds) / 1_000_000_000.0
        }
        if let sampleRate, sampleRate > 0, let samplesPerFrame, samplesPerFrame > 0 {
            return Double(samplesPerFrame) / sampleRate
        }
        return nil
    }

    private static func signedLaceValue(unsigned: Int64, vintLength: Int) -> Int64 {
        let bits = 7 * vintLength
        let bias = (Int64(1) << (bits - 1)) - 1
        return unsigned - bias
    }

}
