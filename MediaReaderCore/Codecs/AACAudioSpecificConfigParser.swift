import Foundation
import MediaCore

public struct AACAudioSpecificConfig {
    public let sampleRate: Double
    public let channelConfiguration: Int
    public let coreSamplesPerFrame: Int
    public let hasSBR: Bool
    public let outputSampleRate: Double?

    public var samplesPerFrame: Int {
        hasSBR && outputSampleRate != sampleRate ? coreSamplesPerFrame * 2 : coreSamplesPerFrame
    }

    public init(sampleRate: Double, channelConfiguration: Int,
                coreSamplesPerFrame: Int, hasSBR: Bool, outputSampleRate: Double? = nil) {
        self.sampleRate = sampleRate
        self.channelConfiguration = channelConfiguration
        self.coreSamplesPerFrame = coreSamplesPerFrame
        self.hasSBR = hasSBR
        self.outputSampleRate = outputSampleRate
    }
}

public enum AACAudioSpecificConfigParser {
    private static let sampleRates: [Int] = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000,
        22050, 16000, 12000, 11025, 8000, 7350
    ]

    public static func parse(_ data: Data) -> AACAudioSpecificConfig? {
        var reader = BitReader(data: data)
        guard let audioObjectType = readAudioObjectType(&reader),
              let sampleRate = readSampleRate(&reader),
              let channelConfiguration = reader.read(4) else { return nil }

        let explicitSBR = audioObjectType == 5 || audioObjectType == 29
        var outputSampleRate: Double?
        var coreObjectType = audioObjectType
        if explicitSBR {
            guard let extensionRate = readSampleRate(&reader),
                  let underlyingType = readAudioObjectType(&reader) else { return nil }
            outputSampleRate = extensionRate
            coreObjectType = underlyingType
            if underlyingType == 22, reader.read(4) == nil { return nil }
        }

        // GASpecificConfig, ISO/IEC 14496-3 §4.4.1.
        var coreSamplesPerFrame = 1024
        if [1, 2, 3, 4, 6, 7, 17, 19, 20, 21, 22, 23].contains(coreObjectType) {
            if let frameLengthFlag = reader.read(1) {
                coreSamplesPerFrame = frameLengthFlag == 1 ? 960 : 1024
            }
        }

        if !explicitSBR {
            outputSampleRate = sbrExtensionRate(in: data, startingAtBit: reader.bitOffset)
        }

        return AACAudioSpecificConfig(
            sampleRate: sampleRate,
            channelConfiguration: channelConfiguration,
            coreSamplesPerFrame: coreSamplesPerFrame,
            hasSBR: outputSampleRate != nil,
            outputSampleRate: outputSampleRate
        )
    }

    public static func synthesize(codecName: String, sampleRateValue: Double, channelsValue: UInt32) -> Data? {
        let normalizedCodec = codecName.uppercased()
        guard normalizedCodec.contains("AAC") else { return nil }

        let objectType = audioObjectType(fromCodecName: normalizedCodec)
        let safeChannels = max(0, min(Int(channelsValue), 7))
        let sampleRateIndex = nearestSampleRateIndex(for: sampleRateValue)
        let sampleRate = sampleRates[sampleRateIndex]

        var writer = BitWriter()
        writeAudioObjectType(objectType, to: &writer)
        let sbr = objectType == 5 || objectType == 29
        let coreRate = sbr && sampleRate >= 24_000 ? sampleRate / 2 : sampleRate
        writer.write(nearestSampleRateIndex(for: Double(coreRate)), bits: 4)
        writer.write(safeChannels, bits: 4)

        if sbr {
            writer.write(sampleRateIndex, bits: 4)
            writeAudioObjectType(2, to: &writer)
            writer.write(0, bits: 3) // GASpecificConfig flags for AAC LC.
        }

        return writer.data
    }

    public static func extractAudioSpecificConfigFromADTS(_ data: Data) -> Data? {
        guard data.count >= 4 else { return nil }
        let b0 = data[0]
        let b1 = data[1]
        guard b0 == 0xFF, (b1 & 0xF0) == 0xF0 else { return nil }

        let profile = Int((data[2] >> 6) & 0x03)
        let sampleRateIndex = Int((data[2] >> 2) & 0x0F)
        let channelConfiguration = Int(((data[2] & 0x01) << 2) | ((data[3] >> 6) & 0x03))
        guard sampleRateIndex < sampleRates.count else { return nil }

        let audioObjectType = profile + 1
        var writer = BitWriter()
        writeAudioObjectType(audioObjectType, to: &writer)
        writer.write(sampleRateIndex, bits: 4)
        writer.write(channelConfiguration, bits: 4)
        return writer.data
    }

    private static func readSampleRate(_ reader: inout BitReader) -> Double? {
        guard let index = reader.read(4) else { return nil }
        if index == 0x0F {
            guard let rate = reader.read(24), rate > 0 else { return nil }
            return Double(rate)
        }
        guard sampleRates.indices.contains(index) else { return nil }
        return Double(sampleRates[index])
    }

    private static func readAudioObjectType(_ reader: inout BitReader) -> Int? {
        guard let first = reader.read(5) else { return nil }
        if first == 31 {
            guard let ext = reader.read(6) else { return nil }
            return 32 + ext
        }
        return first
    }

    private static func writeAudioObjectType(_ value: Int, to writer: inout BitWriter) {
        if value >= 32 {
            writer.write(31, bits: 5)
            writer.write(value - 32, bits: 6)
        } else {
            writer.write(value, bits: 5)
        }
    }

    private static func audioObjectType(fromCodecName codec: String) -> Int {
        if codec.contains("/PS") { return 29 }
        if codec.contains("/SBR") { return 5 }
        if codec.contains("/MAIN") { return 1 }
        if codec.contains("/SSR") { return 3 }
        if codec.contains("/LTP") { return 4 }
        return 2
    }

    private static func nearestSampleRateIndex(for sampleRate: Double) -> Int {
        guard sampleRate > 0 else { return 3 }
        let rounded = Int(min(sampleRate, Double(sampleRates.max() ?? 0)).rounded())
        if let exact = sampleRates.firstIndex(of: rounded) { return exact }

        var bestIndex = 3
        var bestDelta = Int.max
        for (idx, rate) in sampleRates.enumerated() {
            let delta = abs(rate - rounded)
            if delta < bestDelta {
                bestDelta = delta
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private static func sbrExtensionRate(in data: Data, startingAtBit startBit: Int) -> Double? {
        var reader = BitReader(data: data)
        let lastStart = data.count * 8 - 17 // Sync word, object type and presence flag.
        var searchBit = startBit
        while searchBit <= lastStart {
            reader.bitOffset = searchBit
            if reader.read(11) == 0x2B7,
               let extensionAOT = readAudioObjectType(&reader),
               extensionAOT == 5 || extensionAOT == 29 {
                guard reader.read(1) == 1 else { return nil }
                return readSampleRate(&reader)
            }
            searchBit += 1
        }
        return nil
    }
}
