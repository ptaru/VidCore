import Foundation

public enum MediaCodecReadinessPolicy {
    public static func isHEVCVideoTrack(_ track: MediaTrackModel) -> Bool {
        guard track.type == .video else { return false }
        if let fourccLower = track.fourcc?.lowercased(),
           fourccLower.starts(with: "hvc")
            || fourccLower.starts(with: "hev")
            || fourccLower.starts(with: "dvh")
            || fourccLower.starts(with: "dvhe") {
            return true
        }
        let codecUpper = track.codec.uppercased()
        return codecUpper.contains("HEVC")
            || codecUpper.contains("H265")
            || codecUpper.contains("H.265")
    }

    public static func hasCompleteHEVCParameterSets(extradata: Data?) -> Bool {
        guard let data = extradata, data.count >= 23 else {
            return false
        }
        let numOfArrays = Int(data[22])
        var offset = 23
        var hasVPS = false
        var hasSPS = false
        var hasPPS = false

        for _ in 0..<numOfArrays {
            guard offset + 3 <= data.count else { return false }
            let nalType = Int(data[offset] & 0x3F)
            let numNalus = Int(data[offset + 1]) << 8 | Int(data[offset + 2])
            offset += 3

            if numNalus > 0 {
                switch nalType {
                case 32: hasVPS = true
                case 33: hasSPS = true
                case 34: hasPPS = true
                default: break
                }
            }

            for _ in 0..<numNalus {
                guard offset + 2 <= data.count else { return false }
                let nalLength = Int(data[offset]) << 8 | Int(data[offset + 1])
                offset += 2
                guard nalLength > 0, offset + nalLength <= data.count else { return false }
                offset += nalLength
            }
        }

        return hasVPS && hasSPS && hasPPS
    }
}
