import AudioToolbox
import CoreMedia
import Foundation

/// An `ec-3` format description and what Core Audio reports it can decode it to.
public struct EAC3AudioFormat: @unchecked Sendable {
    public let description: CMAudioFormatDescription
    /// Core Audio lists an `ec+3` (Dolby Atmos) output for this cookie.
    public let isAtmos: Bool

    /// Describes `ec-3` input with a complete `dec3` box as its magic cookie. The input stays
    /// `ec-3` (Core Audio rejects `ec+3` input) but lists `ec+3` Atmos outputs from the JOC
    /// cookie alone, even before its `ec+3` decoder is registered. Nil if undecodable.
    public init?(sampleRate: Double, channels: UInt32, framesPerPacket: UInt32 = 1536, dec3Box cookie: Data) {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatEnhancedAC3, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0,
            mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        var bedLayout: AudioChannelLayoutTag?
        var isAtmos = false
        cookie.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var info = AudioFormatInfo(
                mASBD: asbd, mMagicCookie: base, mMagicCookieSize: UInt32(bytes.count))
            let infoSize = UInt32(MemoryLayout<AudioFormatInfo>.size)
            var size: UInt32 = 0
            guard AudioFormatGetPropertyInfo(kAudioFormatProperty_FormatList, infoSize, &info, &size) == noErr,
                size >= UInt32(MemoryLayout<AudioFormatListItem>.size)
            else { return }
            var items = [AudioFormatListItem](
                repeating: AudioFormatListItem(), count: Int(size) / MemoryLayout<AudioFormatListItem>.size)
            guard AudioFormatGetProperty(kAudioFormatProperty_FormatList, infoSize, &info, &size, &items) == noErr
            else { return }
            // Like AVFoundation, describe the input with the channel bed's layout.
            isAtmos = items.contains { $0.mASBD.mFormatID == EAC3.atmosFormatID }
            bedLayout = items.last(where: { $0.mASBD.mFormatID == kAudioFormatEnhancedAC3 })?
                .mChannelLayoutTag ?? items.last?.mChannelLayoutTag
        }
        guard let bedLayout else { return nil }
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = bedLayout

        var description: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                magicCookieSize: bytes.count, magicCookie: bytes.baseAddress,
                extensions: nil, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else { return nil }
        self.description = description
        self.isAtmos = isAtmos
    }
}
