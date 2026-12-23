import Foundation

/// Writes big-endian bit fields; final byte zero-padded.
public struct BitWriter {
    public private(set) var data = Data()
    private var bitCount = 0

    public init() {}

    /// Writes low `bits` of `value`, MSB first.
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
