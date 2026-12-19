import CoreMedia
import CoreVideo
import Foundation
import MediaCore
import os
import VideoToolbox

/// One encoded access unit, in decode order.
struct EncodedVideoSample: Sendable {
    /// Length-prefixed NAL units (four-byte lengths), or a ProRes frame.
    var data: Data
    let presentationTime: CMTime
    let decodeTime: CMTime
    let duration: CMTime
    let isKeyframe: Bool
}

/// Not thread-safe apart from the output handler: the exporter's actor owns the session and
/// calls `encode`/`finish`/`takeSamples`; VideoToolbox's handler only appends to lock-protected `output`.
final class ExportVideoEncoder {
    struct Configuration: Sendable {
        var codec: ExportVideoCodec
        var plan: ExportVideoPlan
        var quality: Double
        var frameRate: Double
        var masteringDisplay: MasteringDisplayColorVolume?
        var contentLightLevel: ContentLightLevel?
        var hardware = HardwareCodecs.export
        var realTime: Bool = false
        var maxKeyFrameIntervalDuration: Double = 4
        var averageBitRate: Int?
        /// Upper bound on bits in any one-second window; ignored by encoders without data-rate limits.
        var peakBitRate: Int?
    }

    private struct Output: Sendable {
        var samples: [EncodedVideoSample] = []
        /// The `hvcC` or `avcC` record of the first sample's format.
        var extradata: Data?
        var error: OSStatus = noErr
    }

    private let session: VTCompressionSession
    private let output = OSAllocatedUnfairLock(initialState: Output())

    init(_ configuration: Configuration) throws {
        let codecType: CMVideoCodecType = switch configuration.codec {
        case .h264: kCMVideoCodecType_H264
        case .proRes422HQ: kCMVideoCodecType_AppleProRes422HQ
        case .hevc, .copy: kCMVideoCodecType_HEVC
        }
        let plan = configuration.plan
        var created: VTCompressionSession?
        let useHardware = configuration.hardware.encodesInHardware(configuration.codec)
        let encoderSpec: CFDictionary = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: useHardware,
        ] as CFDictionary
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(plan.width), height: Int32(plan.height),
            codecType: codecType, encoderSpecification: encoderSpec,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey: plan.pixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
            ] as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let created else { throw Self.error(status, "create the video encoder") }
        session = created
        try configure(configuration)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    /// Whether VideoToolbox chose a hardware encoder, which it may not even when asked to.
    var usesHardware: Bool {
        var value: CFBoolean?
        let status = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(
                session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                allocator: kCFAllocatorDefault, valueOut: $0)
        }
        return status == noErr && value == kCFBooleanTrue
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    private func configure(_ configuration: Configuration) throws {
        let plan = configuration.plan
        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: configuration.realTime,
            kVTCompressionPropertyKey_ExpectedFrameRate: configuration.frameRate,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: configuration.maxKeyFrameIntervalDuration,
            kVTCompressionPropertyKey_ColorPrimaries: plan.cvColorPrimaries,
            kVTCompressionPropertyKey_TransferFunction: plan.cvTransferFunction,
            kVTCompressionPropertyKey_YCbCrMatrix: plan.cvYCbCrMatrix,
        ]
        switch configuration.codec {
        case .hevc, .copy:
            properties[kVTCompressionPropertyKey_ProfileLevel] = plan.bitDepth > 8
                ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
            properties[kVTCompressionPropertyKey_AllowFrameReordering] = !configuration.realTime
            if let bitrate = configuration.averageBitRate {
                properties[kVTCompressionPropertyKey_AverageBitRate] = bitrate
            } else {
                properties[kVTCompressionPropertyKey_Quality] = min(max(configuration.quality, 0), 1)
            }
        case .h264:
            properties[kVTCompressionPropertyKey_ProfileLevel] = kVTProfileLevel_H264_High_AutoLevel
            properties[kVTCompressionPropertyKey_AllowFrameReordering] = !configuration.realTime
            if let bitrate = configuration.averageBitRate {
                properties[kVTCompressionPropertyKey_AverageBitRate] = bitrate
            } else {
                properties[kVTCompressionPropertyKey_Quality] = min(max(configuration.quality, 0), 1)
            }
        case .proRes422HQ:
            break
        }
        if plan.color.isHDR {
            if let mastering = configuration.masteringDisplay {
                properties[kVTCompressionPropertyKey_MasteringDisplayColorVolume] = mastering.payload
            }
            if let light = configuration.contentLightLevel {
                properties[kVTCompressionPropertyKey_ContentLightLevelInfo] = light.payload
            }
        }
        if let peak = configuration.peakBitRate, configuration.averageBitRate != nil,
           configuration.codec == .hevc || configuration.codec == .h264 {
            // Bytes per one-second window. Best effort: not every encoder honours data-rate limits.
            let limits = [NSNumber(value: peak / 8), NSNumber(value: 1.0)] as CFArray
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
        }
        for (key, value) in properties {
            let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            // Optional properties an encoder doesn't support are left at its defaults.
            if status != noErr && status != kVTPropertyNotSupportedErr {
                throw Self.error(status, "configure the video encoder (\(key))")
            }
        }
    }

    func encode(
        _ pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        duration: CMTime,
        forceKeyframe: Bool = false
    ) throws {
        let frameProperties: CFDictionary? = forceKeyframe
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: presentationTime,
            duration: duration, frameProperties: frameProperties, infoFlagsOut: nil
        ) { [output] status, _, sampleBuffer in
            let sample = sampleBuffer.flatMap(Self.sample)
            let extradata = sampleBuffer.flatMap(Self.extradata)
            output.withLock { output in
                if status != noErr { output.error = status }
                if output.extradata == nil { output.extradata = extradata }
                if let sample { output.samples.append(sample) }
            }
        }
        if status != noErr { throw Self.error(status, "encode a picture") }
        try checkOutput()
    }

    func finish() throws {
        let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        if status != noErr { throw Self.error(status, "finish encoding") }
        try checkOutput()
    }

    /// Flushes any in-flight frames and discards all buffered samples.
    func discardPending() {
        _ = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        output.withLock { output in
            output.samples.removeAll(keepingCapacity: true)
            output.error = noErr
        }
    }

    /// Samples emitted since the last call, in decode order.
    func takeSamples() -> [EncodedVideoSample] {
        output.withLock { output in
            defer { output.samples.removeAll(keepingCapacity: true) }
            return output.samples
        }
    }

    /// The parameter-set record, once the first sample is out.
    var extradata: Data? { output.withLock { $0.extradata } }

    /// The `hvcC`/`avcC` record `configuration` writes, probed from one blank picture;
    /// `AutoLevel` picks the level, so this learns it before the real encoder runs.
    static func probeExtradata(_ configuration: Configuration) throws -> Data? {
        let encoder = try ExportVideoEncoder(configuration)
        let plan = configuration.plan
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, plan.width, plan.height, plan.pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { return nil }
        let duration = CMTime(seconds: 1 / max(1, configuration.frameRate), preferredTimescale: 90_000)
        try encoder.encode(buffer, presentationTime: .zero, duration: duration, forceKeyframe: true)
        try encoder.finish()
        return encoder.extradata
    }

    private func checkOutput() throws {
        let status = output.withLock { $0.error }
        if status != noErr { throw Self.error(status, "encode a picture") }
    }

    // MARK: - Sample Conversion

    private static func sample(_ buffer: CMSampleBuffer) -> EncodedVideoSample? {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return OSStatus(kCMBlockBufferBadLengthParameterErr) }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: baseAddress)
        }
        guard copied == noErr else { return nil }
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first {
            isKeyframe = (first[kCMSampleAttachmentKey_NotSync] as? Bool) != true
        }
        let presentation = CMSampleBufferGetPresentationTimeStamp(buffer)
        let decode = CMSampleBufferGetDecodeTimeStamp(buffer)
        return EncodedVideoSample(
            data: data, presentationTime: presentation,
            decodeTime: decode.isValid ? decode : presentation,
            duration: CMSampleBufferGetDuration(buffer), isKeyframe: isKeyframe)
    }

    private static func extradata(_ buffer: CMSampleBuffer) -> Data? {
        guard let format = CMSampleBufferGetFormatDescription(buffer),
              let atoms = CMFormatDescriptionGetExtension(
                  format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                as? [String: Any]
        else { return nil }
        return (atoms["hvcC"] ?? atoms["avcC"]) as? Data
    }

    static func error(_ status: OSStatus, _ action: String) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
            NSLocalizedDescriptionKey: "Could not \(action) (error \(status)).",
        ])
    }
}
