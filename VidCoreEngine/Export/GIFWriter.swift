import Foundation

/// Writes an animated GIF89a: each frame an indexed picture with its own colour table.
struct GIFWriter {
    let width: Int
    let height: Int
    private let write: (Data) throws -> Void

    /// `write` receives the file's bytes in order: the header now, then each frame.
    init(width: Int, height: Int, loops: Bool, write: @escaping (Data) throws -> Void) throws {
        precondition(width > 0 && width <= 0xFFFF && height > 0 && height <= 0xFFFF)
        self.width = width
        self.height = height
        self.write = write

        var header = Data("GIF89a".utf8)
        header.appendLittleEndian(UInt16(width))
        header.appendLittleEndian(UInt16(height))
        // No global colour table; every frame carries its own.
        header.append(contentsOf: [0x00, 0x00, 0x00])
        if loops {
            // NETSCAPE2.0 application extension: loop forever.
            header.append(contentsOf: [0x21, 0xFF, 0x0B])
            header.append(contentsOf: Array("NETSCAPE2.0".utf8))
            header.append(contentsOf: [0x03, 0x01, 0x00, 0x00, 0x00])
        }
        try write(header)
    }

    /// Adds a frame of row-major `indices` (`width * height`) shown for `delay` hundredths of a second;
    /// `palette` has at most 256 colours.
    func addFrame(indices: [UInt8], palette: [SIMD3<UInt8>], delay: Int) throws {
        precondition(indices.count == width * height && !palette.isEmpty && palette.count <= 256)
        // The table holds a power of two of at least two colours.
        let tableBits = max(1, Int.bitWidth - (palette.count - 1).leadingZeroBitCount)
        var frame = Data()
        // Graphic control extension: keep the previous frame under this one, no transparency.
        frame.append(contentsOf: [0x21, 0xF9, 0x04, 0x04])
        frame.appendLittleEndian(UInt16(clamping: max(delay, 0)))
        frame.append(contentsOf: [0x00, 0x00])
        // Image descriptor with a local colour table.
        frame.append(0x2C)
        frame.appendLittleEndian(UInt16(0))
        frame.appendLittleEndian(UInt16(0))
        frame.appendLittleEndian(UInt16(width))
        frame.appendLittleEndian(UInt16(height))
        frame.append(UInt8(0x80 | (tableBits - 1)))
        for index in 0..<(1 << tableBits) {
            let color = index < palette.count ? palette[index] : SIMD3<UInt8>(0, 0, 0)
            frame.append(contentsOf: [color.x, color.y, color.z])
        }
        let minimumCodeSize = max(2, tableBits)
        frame.append(UInt8(minimumCodeSize))
        let compressed = Self.compress(indices, minimumCodeSize: minimumCodeSize)
        var offset = 0
        while offset < compressed.count {
            let count = min(255, compressed.count - offset)
            frame.append(UInt8(count))
            frame.append(contentsOf: compressed[offset..<(offset + count)])
            offset += count
        }
        frame.append(0x00)
        try write(frame)
    }

    func finish() throws {
        try write(Data([0x3B]))
    }

    /// GIF's variable-length LZW, codes packed least significant bit first.
    static func compress(_ indices: [UInt8], minimumCodeSize: Int) -> [UInt8] {
        let clearCode = 1 << minimumCodeSize
        let endCode = clearCode + 1
        var output: [UInt8] = []
        output.reserveCapacity(indices.count / 2)
        var buffer: UInt32 = 0
        var bufferedBits = 0
        var codeSize = minimumCodeSize + 1

        func emit(_ code: Int) {
            buffer |= UInt32(code) << UInt32(bufferedBits)
            bufferedBits += codeSize
            while bufferedBits >= 8 {
                output.append(UInt8(truncatingIfNeeded: buffer))
                buffer >>= 8
                bufferedBits -= 8
            }
        }

        // Codes for (prefix code, next index) strings.
        var table: [Int: Int] = [:]
        table.reserveCapacity(4096)
        var nextCode = endCode + 1
        emit(clearCode)
        guard var prefix = indices.first.map(Int.init) else {
            emit(endCode)
            if bufferedBits > 0 { output.append(UInt8(truncatingIfNeeded: buffer)) }
            return output
        }
        for index in indices.dropFirst() {
            let key = prefix << 8 | Int(index)
            if let code = table[key] {
                prefix = code
                continue
            }
            emit(prefix)
            if nextCode < 4096 {
                table[key] = nextCode
                // The decoder adds each code one step after the encoder, so codes widen
                // once code 2^size is assigned.
                if nextCode >= 1 << codeSize, codeSize < 12 { codeSize += 1 }
                nextCode += 1
            } else {
                emit(clearCode)
                table.removeAll(keepingCapacity: true)
                nextCode = endCode + 1
                codeSize = minimumCodeSize + 1
            }
            prefix = Int(index)
        }
        emit(prefix)
        emit(endCode)
        if bufferedBits > 0 { output.append(UInt8(truncatingIfNeeded: buffer)) }
        return output
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }
}
