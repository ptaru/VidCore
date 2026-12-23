import Foundation

/// Reads big-endian bit fields; `read*` return nil past end, while `consume`/`skip` return 0 and set `overrun`.
public struct BitReader {
    private let bytes: [UInt8]
    private var bitIndex: Int

    /// Set when `consume`/`skip` reaches past the end.
    public private(set) var overrun = false

    public init(bytes: [UInt8], bitOffset: Int = 0) {
        self.bytes = bytes
        self.bitIndex = min(max(0, bitOffset), bytes.count * 8)
        overrun = bitOffset > bytes.count * 8
    }

    public init(data: Data, bitOffset: Int = 0) {
        self.init(bytes: [UInt8](data), bitOffset: bitOffset)
    }

    /// Bit position from start, clamped to input.
    public var bitOffset: Int {
        get { bitIndex }
        set { bitIndex = min(max(0, newValue), bytes.count * 8) }
    }

    public var remainingBits: Int {
        (bytes.count * 8) - bitIndex
    }

    mutating func readBit() -> UInt8? {
        guard bitIndex < bytes.count * 8 else { return nil }
        let byteIndex = bitIndex / 8
        let shift = 7 - (bitIndex % 8)
        bitIndex += 1
        return (bytes[byteIndex] >> shift) & 0x01
    }

    mutating func readBits(_ count: Int) -> UInt32? {
        guard count > 0 else { return 0 }
        guard count <= 32 else { return nil }
        var value: UInt32 = 0
        for _ in 0..<count {
            guard let bit = readBit() else { return nil }
            value = (value << 1) | UInt32(bit)
        }
        return value
    }

    public mutating func read(_ bitCount: Int) -> Int? {
        guard bitCount >= 0 && bitCount <= 32 else { return nil }
        guard let value = readBits(bitCount) else { return nil }
        return Int(value)
    }

    mutating func readUE() -> UInt32? {
        var leadingZeroBits = 0
        while true {
            guard let bit = readBit() else { return nil }
            if bit == 0 {
                leadingZeroBits += 1
            } else {
                break
            }
            if leadingZeroBits > 31 {
                return nil
            }
        }

        if leadingZeroBits == 0 {
            return 0
        }

        guard let suffix = readBits(leadingZeroBits) else { return nil }
        return (1 << leadingZeroBits) - 1 + suffix
    }

    mutating func readSE() -> Int32? {
        guard let ueVal = readUE() else { return nil }
        let magnitude = Int32(ueVal / 2)
        return ueVal & 1 == 0 ? -magnitude : magnitude + 1
    }

    /// Reads up to 32 bits; returns 0 and sets `overrun` past end.
    public mutating func consume(_ count: Int) -> Int {
        guard let value = read(count) else {
            overrun = true
            bitIndex = bytes.count * 8
            return 0
        }
        return value
    }

    /// Advances `count` bits; sets `overrun` past end.
    public mutating func skip(_ count: Int) {
        guard count > 0 else { return }
        if count > remainingBits {
            overrun = true
            bitIndex = bytes.count * 8
        } else {
            bitIndex += count
        }
    }

    /// Unsigned Exp-Golomb; returns 0 and sets `overrun` if malformed/truncated.
    public mutating func consumeUE() -> Int {
        guard let value = readUE() else {
            overrun = true
            bitIndex = bytes.count * 8
            return 0
        }
        return Int(value)
    }

    /// Signed Exp-Golomb; returns 0 and sets `overrun` if malformed/truncated.
    public mutating func consumeSE() -> Int {
        guard let value = readSE() else {
            overrun = true
            bitIndex = bytes.count * 8
            return 0
        }
        return Int(value)
    }
}
