import Foundation
import MediaCore
import OSLog

/// Extracts max reorder frames from AVC/HEVC SPS so DTS synthesis keeps DTS ≤ PTS for B-frames: AVC uses
/// VUI `max_num_reorder_frames` (else SPS bound), HEVC `sps_max_num_reorder_pics[max_sub_layers_minus1]`; nil
/// on failure.
public enum MediaReorderDepthParser {

    // MARK: - Public API

    public struct Result {
        /// Max reorder frames from SPS; nil if extradata unparseable or field absent.
        public let maxReorderFrames: Int?

        public let debugReason: String

        public init(maxReorderFrames: Int?, debugReason: String) {
            self.maxReorderFrames = maxReorderFrames
            self.debugReason = debugReason
        }
    }

    public static func parse(codecID: String, extradata: Data?) -> Result {
        let codecUpper = codecID.uppercased()

        if isAVC(codecUpper) {
            return parseAVC(extradata: extradata)
        }
        if isHEVC(codecUpper) {
            return parseHEVC(extradata: extradata)
        }
        if isMPEG2(codecUpper) {
            return Result(maxReorderFrames: 2, debugReason: "mpeg2-default")
        }
        // AV1 Matroska blocks are presentation-ordered temporal units; hidden references do not reorder
        // visible samples.
        if codecUpper == "V_AV1" || codecUpper == "AV01" {
            return Result(maxReorderFrames: 0, debugReason: "av1-temporal-unit")
        }
        if codecUpper == "V_VP8" || codecUpper == "VP08" {
            return Result(maxReorderFrames: 0, debugReason: "vp8-no-reorder")
        }
        if isVP9(codecUpper) {
            return Result(maxReorderFrames: 0, debugReason: "vp9-no-reorder")
        }
        return Result(maxReorderFrames: nil, debugReason: "unknown-codec")
    }

    public static func parseAndLog(
        trackIndex: Int,
        codecID: String,
        extradata: Data?
    ) -> Int? {
        let result = parse(codecID: codecID, extradata: extradata)
        let extradataLength = extradata.map { $0.count } ?? 0
        if MediaReaderLog.detailed { MediaReaderLog.indexing.debug(
            """
            timing.reorderDepth \
            track=\(trackIndex, privacy: .public) \
            codec=\(codecID, privacy: .public) \
            extradataBytes=\(extradataLength, privacy: .public) \
            maxReorderFrames=\(result.maxReorderFrames.map(String.init) ?? "nil", privacy: .public) \
            reason=\(result.debugReason, privacy: .public)
            """
        ) }
        return result.maxReorderFrames
    }

    // MARK: - Codec classification

    private static func isAVC(_ codecUpper: String) -> Bool {
        codecUpper.contains("AVC") || codecUpper.contains("H264") || codecUpper.contains("H.264")
    }

    private static func isHEVC(_ codecUpper: String) -> Bool {
        codecUpper.contains("HEVC") || codecUpper.contains("H265") || codecUpper.contains("H.265")
    }

    private static func isMPEG2(_ codecUpper: String) -> Bool {
        codecUpper.contains("MPEG2") || codecUpper.contains("MPEG-2") || codecUpper.contains("V_MPEG2")
    }

    private static func isVP9(_ codecUpper: String) -> Bool {
        codecUpper.contains("VP9") || codecUpper.contains("VP09")
    }

    // MARK: - AVC (H.264) SPS parsing

    private static func parseAVC(extradata: Data?) -> Result {
        guard let data = extradata, data.count >= 8 else {
            return Result(maxReorderFrames: nil, debugReason: "avc-no-extradata")
        }
        // avcC: version(1) profile(1) compat(1) level(1) lengthSize(1) numSPS(1) spsLength(2) sps…
        guard data[0] == 1 else {
            return Result(maxReorderFrames: nil, debugReason: "avc-bad-config-version")
        }
        let numSPS = Int(data[5] & 0x1F)
        guard numSPS > 0 else {
            return Result(maxReorderFrames: nil, debugReason: "avc-no-sps-nalus")
        }
        var offset = 6
        guard offset + 2 <= data.count else {
            return Result(maxReorderFrames: nil, debugReason: "avc-truncated-sps-length")
        }
        let spsLength = Int(data[offset]) << 8 | Int(data[offset + 1])
        offset += 2
        guard spsLength > 0, offset + spsLength <= data.count else {
            return Result(maxReorderFrames: nil, debugReason: "avc-truncated-sps-data")
        }
        let spsData = data[offset ..< (offset + spsLength)]
        return parseAVCSPSForReorderFrames(Array(spsData))
    }

    private static func parseAVCSPSForReorderFrames(_ sps: [UInt8]) -> Result {
        guard let parsed = AVCSequenceParameterSet(nal: Data(sps)) else {
            return Result(maxReorderFrames: nil, debugReason: "avc-sps-truncated")
        }
        let reason = switch parsed.vui?.bitstreamRestriction {
        case nil: "avc-no-vui-inferred-bound"
        case .absent: "avc-no-bitstream-restriction-inferred-bound"
        case .present: "avc-sps-parsed"
        case .unknown: "avc-truncated-vui"
        }
        return Result(maxReorderFrames: parsed.maxNumReorderFrames, debugReason: reason)
    }

    // MARK: - HEVC (H.265) SPS parsing

    private static func parseHEVC(extradata: Data?) -> Result {
        guard let data = extradata, data.count >= 23 else {
            return Result(maxReorderFrames: nil, debugReason: "hevc-no-extradata")
        }
        guard data[0] == 1 else {
            return Result(maxReorderFrames: nil, debugReason: "hevc-bad-config-version")
        }
        let numOfArrays = Int(data[22])
        var offset = 23
        for _ in 0 ..< numOfArrays {
            guard offset + 3 <= data.count else {
                return Result(maxReorderFrames: nil, debugReason: "hevc-truncated-array-header")
            }
            let nalType = Int(data[offset] & 0x3F)
            let numNalus = Int(data[offset + 1]) << 8 | Int(data[offset + 2])
            offset += 3
            for _ in 0 ..< numNalus {
                guard offset + 2 <= data.count else {
                    return Result(maxReorderFrames: nil, debugReason: "hevc-truncated-nalu-length")
                }
                let naluLength = Int(data[offset]) << 8 | Int(data[offset + 1])
                offset += 2
                guard naluLength > 0, offset + naluLength <= data.count else {
                    return Result(maxReorderFrames: nil, debugReason: "hevc-truncated-nalu-data")
                }
                if nalType == 33 {
                    let spsData = Array(data[offset ..< (offset + naluLength)])
                    return parseHEVCSPSForReorderFrames(spsData)
                }
                offset += naluLength
            }
        }
        return Result(maxReorderFrames: nil, debugReason: "hevc-no-sps-nalu")
    }

    private static func parseHEVCSPSForReorderFrames(_ sps: [UInt8]) -> Result {
        guard let parsed = HEVCSequenceParameterSet(nal: Data(sps)) else {
            return Result(maxReorderFrames: nil, debugReason: "hevc-sps-truncated")
        }
        return Result(maxReorderFrames: min(parsed.maxNumReorderPics, 16), debugReason: "hevc-sps-parsed")
    }

}
