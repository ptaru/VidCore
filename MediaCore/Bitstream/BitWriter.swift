import Foundation

/// Writes big-endian bit fields. The final byte is zero-padded.
public struct BitWriter {
    public private(set) var data = Data()
    private var bitCount = 0

    public init() {}

    /// Writes the low `bits` bits of `value`, most significant first.
    public mutating func write(_ value: Int, bits: Int) {
        guard bits > 0 else { return }
        for shift in stride(from: bits - 1, through: 0, by: -1) {
            if bitCount & 7 == 0 { data.append(0) }
            if (value >> shift) & 1 == 1 {
                data[data.count - 1] |= 0x80 >> UInt8(bitCount & 7)
            }
            bitCount += 1
        }
    }
}
