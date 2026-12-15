import Foundation

/// Walks children of an in-memory EBML master without copying, for large metadata
/// (Cues can hold hundreds of thousands of children with many tracks).
enum EBMLBufferWalker {
    /// Calls `body` with each child's ID (marker kept, matching `ID` constants) and payload range in order; throws on bad size or overrun.
    static func forEachChild(
        in bytes: UnsafeRawBufferPointer, _ range: Range<Int>, _ body: (Int64, Range<Int>) throws -> Void
    ) throws {
        var cursor = range.lowerBound
        let end = range.upperBound
        while cursor < end {
            guard let id = vint(bytes, cursor, end, keepsMarker: true) else {
                throw MKVDemuxError.invalidData("Bad element ID")
            }
            cursor += id.length
            guard let size = vint(bytes, cursor, end, keepsMarker: false) else {
                throw MKVDemuxError.invalidData("Bad element size")
            }
            cursor += size.length
            guard size.value != (UInt64(1) << (7 * UInt64(size.length))) - 1, size.value <= UInt64(end - cursor) else {
                throw MKVDemuxError.invalidData("Child element overruns its parent")
            }
            let payload = cursor..<(cursor + Int(size.value))
            try body(Int64(id.value), payload)
            cursor = payload.upperBound
        }
    }

    static func uint(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>) -> UInt64? {
        guard range.count <= 8 else { return nil }
        var value: UInt64 = 0
        for index in range { value = value << 8 | UInt64(bytes[index]) }
        return value
    }

    @inline(__always)
    private static func vint(
        _ bytes: UnsafeRawBufferPointer, _ offset: Int, _ end: Int, keepsMarker: Bool
    ) -> (value: UInt64, length: Int)? {
        guard offset < end else { return nil }
        let first = bytes[offset]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard offset + length <= end else { return nil }
        var value = keepsMarker ? UInt64(first) : UInt64(first) & ((UInt64(1) << (8 - UInt64(length))) - 1)
        for index in 1..<length { value = value << 8 | UInt64(bytes[offset + index]) }
        return (value, length)
    }
}
