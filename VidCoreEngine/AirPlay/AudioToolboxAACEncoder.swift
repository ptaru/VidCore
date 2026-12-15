import AVFoundation
import AudioToolbox
import Foundation

/// One encoded AAC access unit in `sampleRate` timescale.
struct EncodedAudioSample: Sendable {
    let data: Data
    let pts: Int64
    let duration: Int64
}

/// Not thread-safe: owned by one actor (`AirPlayAudioSegmentGenerator`).
final class AudioToolboxAACEncoder {
    enum Failure: LocalizedError {
        case unsupportedFormat
        case converterCreationFailed
        case conversionFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: "Audio format is not supported for AirPlay AAC encoding."
            case .converterCreationFailed: "Could not create the AudioToolbox AAC encoder."
            case .conversionFailed(let status): "AAC encoding failed (status \(status))."
            }
        }
    }

    let sampleRate: Int = 48_000
    let channelCount: Int
    let bitrate: Int
    let extradata: Data

    private let outputFormat: AVAudioFormat
    private var inputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var nextPTS: Int64 = 0
    private var hasOrigin = false
    private let framesPerPacket: Int = 1024

    /// AAC-LC bit rate: top of HLS spec recommendations (item 2.9), 160 kbit/s stereo, 320 kbit/s 5.1.
    static func bitrate(channels: Int) -> Int {
        channels >= 6 ? 320_000 : 160_000
    }

    init(channelCount: Int) throws {
        let clampedChannels = channelCount >= 6 ? 6 : 2
        self.channelCount = clampedChannels
        self.bitrate = Self.bitrate(channels: clampedChannels)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(clampedChannels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        let layoutTag: AudioChannelLayoutTag = clampedChannels == 6
            ? kAudioChannelLayoutTag_AAC_5_1
            : kAudioChannelLayoutTag_Stereo
        guard let layout = AVAudioChannelLayout(layoutTag: layoutTag),
              let format = AVAudioFormat(streamDescription: &asbd, channelLayout: layout)
        else {
            throw Failure.unsupportedFormat
        }
        self.outputFormat = format
        self.extradata = Self.audioSpecificConfig(sampleRate: sampleRate, channels: clampedChannels)
    }

    func reset() {
        converter?.reset()
        nextPTS = 0
        hasOrigin = false
    }

    func encode(_ buffer: AVAudioPCMBuffer, pts: Double) throws -> [EncodedAudioSample] {
        guard buffer.frameLength > 0 else { return [] }
        if !hasOrigin {
            nextPTS = Int64((pts * Double(sampleRate)).rounded())
            hasOrigin = true
        }
        let conv = try ensureConverter(for: buffer.format)

        var samples: [EncodedAudioSample] = []
        var consumedInput = false
        let compressedBuffer = AVAudioCompressedBuffer(
            format: outputFormat,
            packetCapacity: 8,
            maximumPacketSize: max(conv.maximumOutputPacketSize, 4096)
        )

        // Drain until the converter has nothing left from `buffer`: each call returns at most `packetCapacity`
        // packets, and leftovers would otherwise emerge with later input in a later segment.
        while true {
            compressedBuffer.packetCount = 0
            compressedBuffer.byteLength = 0
            var error: NSError?
            let status = conv.convert(to: compressedBuffer, error: &error) { _, outStatus in
                if consumedInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumedInput = true
                outStatus.pointee = .haveData
                return buffer
            }
            if let error {
                throw Failure.conversionFailed(OSStatus(error.code))
            }
            samples.append(contentsOf: extractSamples(from: compressedBuffer))
            if status == .inputRanDry || status == .endOfStream {
                break
            }
            if compressedBuffer.packetCount == 0 {
                break
            }
        }
        return samples
    }

    func flush() throws -> [EncodedAudioSample] {
        guard let conv = converter else { return [] }
        var samples: [EncodedAudioSample] = []
        let compressedBuffer = AVAudioCompressedBuffer(
            format: outputFormat,
            packetCapacity: 8,
            maximumPacketSize: max(conv.maximumOutputPacketSize, 4096)
        )
        while true {
            compressedBuffer.packetCount = 0
            compressedBuffer.byteLength = 0
            var error: NSError?
            let status = conv.convert(to: compressedBuffer, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if let error {
                throw Failure.conversionFailed(OSStatus(error.code))
            }
            samples.append(contentsOf: extractSamples(from: compressedBuffer))
            if status == .endOfStream || compressedBuffer.packetCount == 0 {
                break
            }
        }
        return samples
    }

    private func ensureConverter(for format: AVAudioFormat) throws -> AVAudioConverter {
        if let converter, let inputFormat,
           inputFormat.sampleRate == format.sampleRate,
           inputFormat.channelCount == format.channelCount,
           inputFormat.commonFormat == format.commonFormat,
           inputFormat.isInterleaved == format.isInterleaved {
            return converter
        }
        guard let created = AVAudioConverter(from: format, to: outputFormat) else {
            throw Failure.converterCreationFailed
        }
        created.bitRate = bitrate
        // Fewer output channels mix the input down instead of dropping channels.
        created.downmix = true
        self.inputFormat = format
        self.converter = created
        return created
    }

    private func extractSamples(from compressed: AVAudioCompressedBuffer) -> [EncodedAudioSample] {
        let count = Int(compressed.packetCount)
        guard count > 0, let descriptions = compressed.packetDescriptions else { return [] }
        let basePtr = compressed.data
        var out: [EncodedAudioSample] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let desc = descriptions[i]
            let size = Int(desc.mDataByteSize)
            guard size > 0 else { continue }
            let data = Data(bytes: basePtr.advanced(by: Int(desc.mStartOffset)), count: size)
            let duration = Int64(framesPerPacket)
            out.append(EncodedAudioSample(data: data, pts: nextPTS, duration: duration))
            nextPTS += duration
        }
        return out
    }

    /// 2-byte ISO 14496-3 AudioSpecificConfig for AAC-LC.
    static func audioSpecificConfig(sampleRate: Int, channels: Int) -> Data {
        let objectType: UInt16 = 2 // AAC-LC
        let freqIndex: UInt16 = switch sampleRate {
        case 96_000: 0
        case 88_200: 1
        case 64_000: 2
        case 48_000: 3
        case 44_100: 4
        case 32_000: 5
        case 24_000: 6
        case 22_050: 7
        case 16_000: 8
        case 12_000: 9
        case 11_025: 10
        case 8_000: 11
        default: 3
        }
        let chanConfig: UInt16 = switch channels {
        case 1: 1
        case 2: 2
        case 3: 3
        case 4: 4
        case 5: 5
        case 6: 6
        default: 2
        }
        let value: UInt16 = (objectType << 11) | (freqIndex << 7) | (chanConfig << 3)
        return Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }
}
