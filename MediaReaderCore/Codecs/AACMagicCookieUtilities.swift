import Foundation

public enum AACMagicCookieUtilities {
    public static func wrapAACCookieForFormatDescription(
        _ rawAACCookie: Data?,
        averageBitrate: UInt32,
        maxBitrate: UInt32
    ) -> Data? {
        guard let rawAACCookie, !rawAACCookie.isEmpty else { return nil }
        if isMPEG4ESDSCookie(rawAACCookie) {
            return rawAACCookie
        }
        return buildMPEG4ESDSCookie(
            fromASC: rawAACCookie,
            averageBitrate: averageBitrate,
            maxBitrate: maxBitrate
        )
    }

    static func isMPEG4ESDSCookie(_ data: Data) -> Bool {
        guard data.count >= 5 else { return false }
        return data[0] == 0x03 && data[1] == 0x80 && data[2] == 0x80 && data[3] == 0x80
    }

    private static func buildMPEG4ESDSCookie(
        fromASC asc: Data,
        averageBitrate: UInt32,
        maxBitrate: UInt32
    ) -> Data {
        var decoderSpecific = Data([0x05])
        appendMPEG4DescriptorLength(asc.count, to: &decoderSpecific)
        decoderSpecific.append(asc)

        var decoderConfig = Data([0x04])
        appendMPEG4DescriptorLength(13 + decoderSpecific.count, to: &decoderConfig)
        decoderConfig.append(0x40) // MPEG-4 Audio object type indication
        decoderConfig.append(0x15) // AudioStream, upstream=0, reserved=1
        appendUInt24(0, to: &decoderConfig) // bufferSizeDB
        appendUInt32(maxBitrate, to: &decoderConfig)
        appendUInt32(averageBitrate, to: &decoderConfig)
        decoderConfig.append(decoderSpecific)

        var slConfig = Data([0x06])
        appendMPEG4DescriptorLength(1, to: &slConfig)
        slConfig.append(0x02)

        var esds = Data([0x03])
        appendMPEG4DescriptorLength(3 + decoderConfig.count + slConfig.count, to: &esds)
        esds.append(0x00) // ES_ID high byte
        esds.append(0x02) // ES_ID low byte
        esds.append(0x00) // flags
        esds.append(decoderConfig)
        esds.append(slConfig)
        return esds
    }

    private static func appendMPEG4DescriptorLength(_ length: Int, to data: inout Data) {
        // Use 4-byte expandable descriptor length form (ISO/IEC 14496-1 §8.3.3) to mirror MP4 tracks.
        data.append(0x80 | UInt8((length >> 21) & 0x7F))
        data.append(0x80 | UInt8((length >> 14) & 0x7F))
        data.append(0x80 | UInt8((length >> 7) & 0x7F))
        data.append(UInt8(length & 0x7F))
    }

    private static func appendUInt24(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
