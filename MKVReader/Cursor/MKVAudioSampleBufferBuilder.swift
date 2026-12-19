import Foundation
import CoreMedia
import AudioToolbox
import MediaExtension
import MKV

/// Builds compressed sample buffers for restored packets and Opus trim boundaries.
enum MKVAudioSampleBufferBuilder {
    static func time(seconds: Double, scale: CMTimeScale) -> CMTime {
        guard scale > 0, let value = Int64(exactly: (seconds * Double(scale)).rounded()) else {
            return .invalid
        }
        return CMTime(value: value, timescale: scale)
    }

    static func trims(for packets: [MKVSampleModel]) throws -> (start: Int64, end: Int64) {
        var start: Int64 = 0
        var end: Int64 = 0
        var startOpen = true
        for packet in packets {
            guard let duration = packet.duration, duration.isFinite, duration > 0, duration <= 0.12,
                  packet.trimStartNanoseconds >= 0, packet.trimEndNanoseconds >= 0 else {
                throw MKVProviderError.invalidData("Invalid decoded audio trim")
            }
            let length = Int64((duration * 1_000_000_000).rounded())
            guard packet.trimStartNanoseconds <= length - packet.trimEndNanoseconds else {
                throw MKVProviderError.invalidData("Decoded trim exceeds packet duration")
            }
            if packet.trimStartNanoseconds > 0 {
                guard startOpen else { throw MKVProviderError.unsupported("Interior decoded start trim in a sample-buffer batch") }
                start += packet.trimStartNanoseconds
            }
            if packet.trimStartNanoseconds < length { startOpen = false }
        }
        var endOpen = true
        for packet in packets.reversed() {
            let length = Int64((packet.duration! * 1_000_000_000).rounded())
            if packet.trimEndNanoseconds > 0 {
                guard endOpen else { throw MKVProviderError.unsupported("Interior decoded end trim in a sample-buffer batch") }
                end += packet.trimEndNanoseconds
            }
            if packet.trimEndNanoseconds < length { endOpen = false }
        }
        return (start, end)
    }

    static func makeOpusBuffer(packets: [MKVSampleModel], data: Data,
                               format: CMFormatDescription) throws -> CMSampleBuffer {
        guard !packets.isEmpty, packets.allSatisfy({ $0.size > 0 && $0.size <= Int(UInt32.max) && $0.pts.isFinite }),
              data.count == packets.reduce(0, { $0 + $1.size }) else {
            throw MKVProviderError.invalidData("Invalid compressed audio buffer extent")
        }
        let trims = try trims(for: packets)
        let block = try makeBlockBuffer(data)
        var byteOffset: Int64 = 0
        var descriptions = packets.map { packet -> AudioStreamPacketDescription in
            defer { byteOffset += Int64(packet.size) }
            return .init(mStartOffset: byteOffset,
                mVariableFramesInPacket: UInt32((packet.duration! * 48_000).rounded()),
                mDataByteSize: UInt32(packet.size))
        }
        let pts = time(seconds: packets[0].pts, scale: 48_000)
        guard pts.isNumeric else {
            throw MKVProviderError.invalidData("Invalid compressed audio sample timing")
        }
        var buffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block,
            formatDescription: format, sampleCount: packets.count,
            presentationTimeStamp: pts,
            packetDescriptions: &descriptions, sampleBufferOut: &buffer)
        guard status == noErr, let buffer else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        for (key, nanos) in [(kCMSampleBufferAttachmentKey_TrimDurationAtStart, trims.start),
                             (kCMSampleBufferAttachmentKey_TrimDurationAtEnd, trims.end)] where nanos > 0 {
            CMSetAttachment(buffer, key: key,
                value: CMTimeCopyAsDictionary(time(seconds: Double(nanos) / 1_000_000_000, scale: 48_000), allocator: nil)!,
                attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        return buffer
    }

    static func readPackets(_ storedPackets: [MKVSampleModel], restoring header: Data, fileLength: Int64,
                            read: (Int64, Int) async throws -> Data) async throws
        -> (packets: [MKVSampleModel], data: Data) {
        var packets = storedPackets
        var data = Data()
        for (index, packet) in storedPackets.enumerated() {
            let (end, rangeOverflow) = packet.offset.addingReportingOverflow(Int64(packet.size))
            let (restoredSize, sizeOverflow) = packet.size.addingReportingOverflow(header.count)
            guard packet.offset >= 0, packet.size >= 0, !rangeOverflow, end <= fileLength,
                  !sizeOverflow, restoredSize > 0 else {
                throw MEError(.invalidParameter)
            }
            packets[index].size = restoredSize
            data.append(header)
            guard packet.size > 0 else { continue }
            let bytes = try await read(packet.offset, packet.size)
            guard bytes.count == packet.size else { throw MEError(.internalFailure) }
            data.append(bytes)
        }
        return (packets, data)
    }

    static func makeCompressedBuffer(packets: [MKVSampleModel], data: Data,
                                     format: CMFormatDescription, timescale: CMTimeScale) throws -> CMSampleBuffer {
        var timing: [CMSampleTimingInfo] = []
        var sizes: [Int] = []
        var remaining = data.count
        for packet in packets {
            guard packet.size > 0, packet.size <= remaining,
                  let dts = packet.dts else {
                throw MKVProviderError.invalidData("Invalid compressed sample extent or timing")
            }
            let decodeTime = CMTime(seconds: dts, preferredTimescale: timescale)
            let entry = CMSampleTimingInfo(
                duration: packet.readerDecodeDuration(from: decodeTime) { CMTime(seconds: $0, preferredTimescale: timescale) },
                presentationTimeStamp: CMTime(seconds: packet.pts, preferredTimescale: timescale),
                decodeTimeStamp: decodeTime
            )
            guard entry.duration.isNumeric, entry.duration.value > 0,
                  entry.presentationTimeStamp.isNumeric, entry.decodeTimeStamp.isNumeric else {
                throw MKVProviderError.invalidData("Invalid compressed sample timing")
            }
            timing.append(entry)
            sizes.append(packet.size)
            remaining -= packet.size
        }
        guard !packets.isEmpty, remaining == 0 else {
            throw MKVProviderError.invalidData("Invalid compressed buffer extent")
        }
        let block = try makeBlockBuffer(data)
        var buffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block,
            formatDescription: format, sampleCount: packets.count,
            sampleTimingEntryCount: timing.count, sampleTimingArray: timing,
            sampleSizeEntryCount: sizes.count, sampleSizeArray: sizes, sampleBufferOut: &buffer)
        guard status == noErr, let buffer else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        if packets.contains(where: { !$0.keyframe || $0.isInvisible }),
           let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true) {
            let enabled = Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            for (index, packet) in packets.enumerated() where !packet.keyframe || packet.isInvisible {
                let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, index), to: CFMutableDictionary.self)
                if !packet.keyframe {
                    CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), enabled)
                }
                if packet.isInvisible {
                    CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(), enabled)
                }
            }
        }
        return buffer
    }

    private static func makeBlockBuffer(_ data: Data) throws -> CMBlockBuffer {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
            blockLength: data.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        status = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
            offsetIntoDestination: 0, dataLength: data.count) }
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return block
    }
}
