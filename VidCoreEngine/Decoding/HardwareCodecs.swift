import Foundation

/// Codecs VideoToolbox decodes/encodes; the rest use software. Passed to decoders and
/// exports instead of reading preferences (the command-line tool has none).
public struct HardwareCodecs: Equatable, Sendable {
    public var decodeH264 = true
    public var decodeHEVC = true
    public var decodeVP9 = true
    public var decodeAV1 = true
    public var decodeProRes = true
    public var encodeH264 = true
    public var encodeHEVC = true
    public var encodeProRes = true

    public init() {}

    /// Export defaults: software VP9, faster than VideoToolbox when not clocked.
    public static var export: HardwareCodecs {
        var codecs = HardwareCodecs()
        codecs.decodeVP9 = false
        return codecs
    }

    /// Playback/export decoding and encoding choices from Settings; missing keys keep defaults.
    public static func preferences(forExport: Bool, in defaults: UserDefaults = .standard) -> HardwareCodecs {
        var codecs = forExport ? export : HardwareCodecs()
        let prefix = forExport ? "hardwareDecodeExport" : "hardwareDecode"
        func read(_ key: String, into value: inout Bool) {
            if let stored = defaults.object(forKey: key) as? Bool { value = stored }
        }
        read("\(prefix)H264", into: &codecs.decodeH264)
        read("\(prefix)HEVC", into: &codecs.decodeHEVC)
        read("\(prefix)VP9", into: &codecs.decodeVP9)
        read("\(prefix)AV1", into: &codecs.decodeAV1)
        read("\(prefix)ProRes", into: &codecs.decodeProRes)
        read("hardwareEncodeH264", into: &codecs.encodeH264)
        read("hardwareEncodeHEVC", into: &codecs.encodeHEVC)
        read("hardwareEncodeProRes", into: &codecs.encodeProRes)
        return codecs
    }

    var decoderConfiguration: [String: Bool] {
        ["h264": decodeH264, "hevc": decodeHEVC, "vp9": decodeVP9, "av1": decodeAV1, "prores": decodeProRes]
    }

    func encodesInHardware(_ codec: ExportVideoCodec) -> Bool {
        switch codec {
        case .h264: encodeH264
        case .proRes422HQ: encodeProRes
        case .hevc, .copy: encodeHEVC
        }
    }
}
