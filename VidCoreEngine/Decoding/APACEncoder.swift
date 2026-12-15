import AVFoundation

public enum TrueHDLayout: Int, CaseIterable, Sendable {
    case seven = 12
    case nine = 16

    public static let preferenceKey = "TrueHDSpatialChannels"
    public var name: String { self == .nine ? "9.1.6" : "7.1.4" }
    public static let automatic = 0

    static var preference: Int {
        // Launch arguments arrive as strings; absent must differ from explicit 0 (Automatic).
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Int.init) ?? seven.rawValue
    }

    static func resolve(_ preference: Int, for route: SpatialOutputRoute?) -> Self {
        if preference == automatic, route?.layoutTag == kAudioChannelLayoutTag_Atmos_9_1_6 {
            return .nine
        }
        return Self(rawValue: preference) ?? .seven
    }

    static var preferred: Self {
        resolve(preference, for: SpatialOutputRoute.current())
    }
}

struct EncodedAPAC {
    let data: Data
    let independent: Bool
}

/// Synchronous, owned by PlaybackWorker; each input block is consumed before returning.
/// A temporary shortage must never signal end of stream to Core Audio.
final class APACEncoder {
    enum Failure: Error { case unavailable, conversion, invalidStream, encoder(OSStatus), renderer
        case missingSync, discontinuity(Double), decoder(Int) }
    static let rate = 48_000.0
    static let frames = 1024
    private let converter: AudioConverterRef
    private var output: [UInt8]
    let format: CompressedAudioFormat
    let delay: Int
    let channels: Int
    let bitrate: Int

    @available(macOS 26, *)
    init(layout selection: TrueHDLayout = .seven) throws {
        channels = selection.rawValue
        bitrate = channels * 256_000
        var input = AudioStreamBasicDescription()
        input.mFormatID = kAudioFormatLinearPCM
        input.mFormatFlags = kAudioFormatFlagsNativeFloatPacked
        input.mChannelsPerFrame = UInt32(channels)
        input.mBitsPerChannel = 32
        input.mSampleRate = Self.rate
        input.mFramesPerPacket = 1
        input.mBytesPerFrame = UInt32(channels * 4)
        input.mBytesPerPacket = input.mBytesPerFrame
        var stream = AudioStreamBasicDescription()
        stream.mFormatID = kAudioFormatAPAC
        stream.mSampleRate = Self.rate
        stream.mChannelsPerFrame = input.mChannelsPerFrame
        stream.mFramesPerPacket = UInt32(Self.frames)
        var ref: AudioConverterRef?
        guard AudioConverterNew(&input, &stream, &ref) == noErr, let ref else { throw Failure.unavailable }
        var ready = false
        defer { if !ready { AudioConverterDispose(ref) } }

        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = selection == .nine ? kAudioChannelLayoutTag_Atmos_9_1_6 : kAudioChannelLayoutTag_Atmos_7_1_4
        let size = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        for key in [kAudioConverterInputChannelLayout, kAudioConverterOutputChannelLayout] {
            guard AudioConverterSetProperty(ref, key, UInt32(size), &layout) == noErr else {
                throw Failure.unavailable
            }
        }
        func set(_ key: AudioConverterPropertyID, _ value: UInt32) throws {
            var v = value
            guard AudioConverterSetProperty(ref, key, 4, &v) == noErr else { throw Failure.unavailable }
        }
        try set(kAudioConverterEncodeBitRate, UInt32(bitrate))
        try set(kAudioCodecPropertyContentSource, UInt32(AVAudioContentSource.appleAV_Spatial_Live.rawValue))
        // Capture DRC buffers ~1.5 s before emitting the first packet.
        try set(kAudioCodecPropertyDynamicRangeControlConfiguration,
                UInt32(AVAudioDynamicRangeControlConfiguration.none.rawValue))
        try set(kAudioCodecPropertyASPFrequency, 75)
        try set(kAudioConverterCodecQuality, kAudioConverterQuality_Medium)

        var prime = AudioConverterPrimeInfo()
        var bytes = UInt32(MemoryLayout.size(ofValue: prime))
        guard AudioConverterGetProperty(ref, kAudioConverterPrimeInfo, &bytes, &prime) == noErr else {
            throw Failure.unavailable
        }
        delay = Int(prime.leadingFrames)
        var maxPacket: UInt32 = 0
        bytes = 4
        let cookieKey = kAudioConverterCompressionMagicCookie
        guard AudioConverterGetProperty(ref, kAudioConverterPropertyMaximumOutputPacketSize, &bytes, &maxPacket) == noErr,
            maxPacket > 0, AudioConverterGetPropertyInfo(ref, cookieKey, &bytes, nil) == noErr, bytes > 0
        else { throw Failure.unavailable }
        var cookie = [UInt8](repeating: 0, count: Int(bytes))
        var description: CMAudioFormatDescription?
        guard AudioConverterGetProperty(ref, cookieKey, &bytes, &cookie) == noErr,
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &stream, layoutSize: size, layout: &layout,
                magicCookieSize: Int(bytes), magicCookie: cookie, extensions: nil,
                formatDescriptionOut: &description) == noErr, let description
        else { throw Failure.unavailable }
        format = CompressedAudioFormat(description: description, sampleRate: Self.rate,
                                       framesPerPacket: Self.frames, isAtmos: false)
        // APAC sync packets can exceed Core Audio's reported maximum (29 KB observed vs 24 KB).
        // Reserve room for a full PCM block plus headers.
        output = Array(repeating: 0, count: max(Int(maxPacket), channels * 1024 * 4 + 16384))
        converter = ref
        ready = true
    }

    deinit { AudioConverterDispose(converter) }

    private struct Input {
        var next: UnsafeRawPointer?
        var remaining: UInt32
        let channels: UInt32
    }

    /// Nil input drains the encoder; a full block can also release buffered packets.
    @available(macOS 26, *)
    func encode(_ pcm: [Float]?) throws -> [EncodedAPAC] {
        guard pcm == nil || pcm?.count == Self.frames * channels else { throw Failure.invalidStream }
        return try (pcm ?? []).withUnsafeBytes { raw in
            var input = Input(next: pcm == nil ? nil : raw.baseAddress, remaining: UInt32(raw.count / (channels * 4)), channels: UInt32(channels))
            var packets: [EncodedAPAC] = []
            while packets.count < 128 {
                var count: UInt32 = 1
                var desc = AudioStreamPacketDescription()
                var dependency = AudioStreamPacketDependencyDescription()
                let status = output.withUnsafeMutableBytes { storage in
                    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(channels), mDataByteSize: UInt32(storage.count), mData: storage.baseAddress))
                    return AudioConverterFillComplexBufferWithPacketDependencies(converter, { _, requested, list, _, context in
                        let source = context!.assumingMemoryBound(to: Input.self)
                        let n = min(requested.pointee, source.pointee.remaining)
                        requested.pointee = n
                        guard let ptr = source.pointee.next else { return noErr }
                        guard n > 0 else { return -1 }
                        let bytes = n * source.pointee.channels * 4
                        list.pointee.mBuffers = AudioBuffer(mNumberChannels: source.pointee.channels, mDataByteSize: bytes,
                                                           mData: UnsafeMutableRawPointer(mutating: ptr))
                        source.pointee.next = ptr.advanced(by: Int(bytes))
                        source.pointee.remaining -= n
                        return noErr
                    }, &input, &count, &list, &desc, &dependency)
                }
                guard status == noErr || status == -1 else { throw Failure.encoder(status) }
                if count == 1 {
                    guard desc.mDataByteSize > 0, desc.mDataByteSize <= output.count else { throw Failure.conversion }
                    packets.append(EncodedAPAC(data: Data(output.prefix(Int(desc.mDataByteSize))),
                                               independent: dependency.mIsIndependentlyDecodable != 0))
                }
                if count == 0 || (pcm != nil && input.remaining == 0) {
                    guard input.remaining == 0 else { throw Failure.conversion }
                    return packets
                }
            }
            throw Failure.conversion
        }
    }
}
