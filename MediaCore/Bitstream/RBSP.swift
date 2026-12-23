import Foundation

/// Raw byte sequence payloads (RBSP) for H.264/H.265 NAL units.
public enum RBSP {
    /// Removes emulation prevention bytes (`00 00 03` becomes `00 00`).
    public static func decode(_ data: Data) -> Data {
        var result = Data()
        result.reserveCapacity(data.count)
        var zeros = 0
        for byte in data {
            if zeros == 2, byte == 3 { zeros = 0; continue }
            result.append(byte)
            zeros = byte == 0 ? min(2, zeros + 1) : 0
        }
        return result
    }
}
