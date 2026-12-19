import AVFoundation

struct SpatialPacket: Sendable {
    let payload: EncodedAPAC
    var data: Data { payload.data }
    let time: Double
    let trim: Int
    let endTrim: Int

    func sample(_ format: CompressedAudioFormat) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count,
            flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
        return data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress, CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                offsetIntoDestination: 0, dataLength: bytes.count) == noErr else { return nil }
            return format.makeSampleBuffer(block, time: time, trim: trim, endTrim: endTrim)
        }
    }
}

public struct TrueHDSpatialStatistics: Sendable, Encodable {
    public let codec: String
    public let channels: Int
    public let automaticLayout: Bool
    public let outputSampleRate: Double?
    public let reportedLayoutTag: UInt32?
    public let bitrate: Int
    public let encoderPrimingFrames: Int
    public let activeObjects: Int
    public let objects: Int
    public let heightEnergyPercent: Double?
    public let inputPeakDBFS: Double?
    public let maximumReductionDB: Double
    public let concealedFrames: Int
    public let recoveryEvents: Int
    public let longestLossFrames: Int
}

/// One instance per uninterrupted run of a track, confined to PlaybackWorker; the TrueHD
/// decoder needs major sync after a seek.
final class SpatialAudioSession {
    private var session: OpaquePointer
    private let encoder: APACEncoder
    let codec: SpatialCodec
    private let capacity: Int
    private var scratch: [Float]
    private var sourceFrames = 0
    private var recoveryEvents = 0
    private let normalisesDialogue: Bool
    static let dialoguePreferenceKey = "TrueHDNormalisesDialogue"
    private var pcm: [Float] = []
    private var origin: Double?
    private var inputFrames = 0
    private var outputFrame: Int
    private let floor: Double?
    var format: CompressedAudioFormat { encoder.format }

    /// DTS-HD MA can be ordinary channel audio. Reject it before starting the APAC
    /// converter. Probe each run independently so a damaged packet cannot disable a
    /// later seek. The playback decoder still receives the complete original sequence.
    static func probeDTS(_ data: Data, layout: TrueHDLayout) throws {
        guard !data.isEmpty, data.count <= 65536 else { throw APACEncoder.Failure.invalidStream }
        guard let handle = SpatialCodec.dtsX.create(layout.rawValue) else { throw APACEncoder.Failure.unavailable }
        defer { vc_thd_destroy(handle) }
        let frames = data.withUnsafeBytes { bytes in
            withUnsafeTemporaryAllocation(of: Float.self, capacity: 512 * layout.rawValue) { scratch in
                vc_thd_render(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, scratch.baseAddress, 512)
            }
        }
        guard frames >= 0 else { throw APACEncoder.Failure.decoder(512) }
    }

    @available(macOS 26, *)
    init(floor: Double?, layout: TrueHDLayout = .preferred, codec: SpatialCodec = .trueHD) throws {
        self.codec = codec
        capacity = codec == .dtsX ? 512 : 256
        self.floor = floor
        normalisesDialogue = codec == .trueHD && UserDefaults.standard.bool(forKey: Self.dialoguePreferenceKey)
        do {
            encoder = try APACEncoder(layout: layout)
        } catch where layout == .nine {
            encoder = try APACEncoder(layout: .seven)
        }
        scratch = Array(repeating: 0, count: capacity * encoder.channels)
        outputFrame = -encoder.delay
        guard let handle = codec.create(encoder.channels) else { throw APACEncoder.Failure.unavailable }
        if normalisesDialogue { vc_thd_normalise_dialogue(handle) }
        session = handle
        pcm.reserveCapacity(APACEncoder.frames * encoder.channels)
    }

    func statistics(route: SpatialOutputRoute?, automatic: Bool) -> TrueHDSpatialStatistics {
        let metrics = vc_thd_metrics(session)
        return TrueHDSpatialStatistics(
            codec: codec.rawValue, channels: encoder.channels, automaticLayout: automatic,
            outputSampleRate: route?.sampleRate, reportedLayoutTag: route?.layoutTag,
            bitrate: encoder.bitrate, encoderPrimingFrames: encoder.delay,
            activeObjects: metrics.activeObjects, objects: metrics.objects,
            heightEnergyPercent: metrics.energy > 0 ? 100 * metrics.heightEnergy / metrics.energy : nil,
            inputPeakDBFS: metrics.peak > 0 ? 20 * log10(metrics.peak) : nil,
            maximumReductionDB: max(0, metrics.reduction),
            concealedFrames: vc_thd_concealed(session), recoveryEvents: recoveryEvents,
            longestLossFrames: vc_thd_longest_loss(session))
    }

    deinit {
        if recoveryEvents > 0 {
            NSLog("TrueHD Atmos: concealed %d frames in %d events (longest %d frames)",
                  vc_thd_concealed(session), recoveryEvents, vc_thd_longest_loss(session))
        }
        vc_thd_destroy(session)
    }

    @available(macOS 26, *)
    func push(_ data: Data, time: Double) throws -> [SpatialPacket] {
        // A seek can retain an isolated major sync before contiguous preroll; discard that
        // fragment only before any PCM has escaped.
        if let origin, time.isFinite {
            let delta = time - origin - Double(sourceFrames) / APACEncoder.rate
            if codec == .trueHD, abs(delta) > 0.005, inputFrames == 0, let floor, origin < floor {
                guard let fresh = codec.create(encoder.channels) else { throw APACEncoder.Failure.unavailable }
                vc_thd_destroy(session)
                if normalisesDialogue { vc_thd_normalise_dialogue(fresh) }
                session = fresh
                self.origin = nil
                sourceFrames = 0
            } else if abs(delta) > 0.1 {
                throw APACEncoder.Failure.discontinuity(delta)
            }
        }
        if origin == nil {
            guard codec == .dtsX || data.dropFirst(4).starts(with: [0xf8, 0x72, 0x6f, 0xba]), time.isFinite else { return [] }
            guard abs(time) < 1e10 else { throw APACEncoder.Failure.invalidStream }
            origin = time
        }
        guard !data.isEmpty, data.count <= (codec == .dtsX ? 65536 : 8190) else { throw APACEncoder.Failure.invalidStream }
        let frames = data.withUnsafeBytes {
            vc_thd_render(session, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &scratch, capacity)
        }
        let events = vc_thd_recovery_events(session)
        if events != recoveryEvents {
            NSLog("TrueHD Atmos: concealing damaged audio at source frame %d", sourceFrames)
            recoveryEvents = events
        }
        sourceFrames += codec == .dtsX ? 512 : 40
        return try consume(Int(frames))
    }

    @available(macOS 26, *)
    private func consume(_ frames: Int) throws -> [SpatialPacket] {
        guard frames >= 0 else { throw APACEncoder.Failure.decoder(sourceFrames) }
        inputFrames += frames
        // Decoder reads are smaller than one APAC block; fill the reusable buffer directly
        // and retain only overflow after synchronous encoding.
        let available = frames * encoder.channels
        let count = APACEncoder.frames * encoder.channels
        let take = min(available, count - pcm.count)
        pcm.append(contentsOf: scratch.prefix(take))
        guard pcm.count == count else { return [] }
        let encoded = try encoder.encode(pcm)
        pcm.removeAll(keepingCapacity: true)
        pcm.append(contentsOf: scratch[take..<available])
        return packets(encoded)
    }

    @available(macOS 26, *)
    func finish() throws -> [SpatialPacket] {
        guard origin != nil else { throw APACEncoder.Failure.invalidStream }
        var result: [SpatialPacket] = []
        while true {
            let frames = vc_thd_render(session, nil, 0, &scratch, capacity)
            result += try consume(Int(frames))
            if frames < capacity { break }
        }
        if !pcm.isEmpty {
            pcm += repeatElement(0, count: APACEncoder.frames * encoder.channels - pcm.count)
            result += packets(try encoder.encode(pcm))
        }
        return result + packets(try encoder.encode(nil))
    }

    private func packets(_ data: [EncodedAPAC]) -> [SpatialPacket] {
        guard let origin else { return [] }
        return data.map { payload in
            let start = outputFrame
            outputFrame += APACEncoder.frames
            // Feed even fully trimmed priming packets to initialise the APAC decoder.
            let time = origin + Double(start) / APACEncoder.rate
            let skip = (max(origin, floor ?? origin) - time) * APACEncoder.rate
            let trim = Int(min(1024, max(0, skip.rounded())))
            return SpatialPacket(payload: payload, time: time, trim: trim,
                                 endTrim: min(1024 - trim, max(0, outputFrame - inputFrames)))
        }
    }
}

enum SpatialCodec: String, Sendable {
    case trueHD = "TrueHD Atmos"
    case dtsX = "DTS:X"

    func create(_ channels: Int) -> OpaquePointer? {
        switch self {
        case .trueHD: return vc_thd_create(UInt32(channels))
        case .dtsX: return vc_dts_create(UInt32(channels))
        }
    }

    private static let spatialEnabled: Bool = {
        guard #available(macOS 26, *) else { return false }
        let value = ProcessInfo.processInfo.environment["PLAYER_DISABLE_AUDIO_PASSTHROUGH"] ?? ""
        return !["1", "true"].contains(value.lowercased())
    }()

    init?(config: [String: Any]) {
        guard Self.spatialEnabled, config["audioSampleRate"] as? Int == 48_000 else { return nil }
        switch config["audioCodecName"] as? String {
        case "truehd" where config["audioTrueHDAtmos"] as? Bool == true: self = .trueHD
        case "dts" where config["audioDTSHDMA"] as? Bool == true: self = .dtsX
        default: return nil
        }
    }
}

extension MediaDecoder {
    var spatialCodec: SpatialCodec? {
        withLock { audioStreamConfig.flatMap(SpatialCodec.init(config:)) }
    }
}
