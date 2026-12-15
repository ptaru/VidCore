import Foundation

/// Walks AVC or HEVC SEI messages in an unescaped RBSP with the NAL header removed.
/// Payloads are ranges in the original Data, including empty payloads.
public struct SEIMessages: Sequence, IteratorProtocol {
    private let rbsp: Data
    private var cursor: Data.Index

    public init(rbsp: Data) {
        self.rbsp = rbsp
        cursor = rbsp.startIndex
    }

    public mutating func next() -> (type: Int, payload: Range<Data.Index>)? {
        // A final 0x80 is rbsp_trailing_bits. Earlier occurrences can be a payload type.
        guard cursor < rbsp.endIndex,
              rbsp.endIndex - cursor > 1 || rbsp[cursor] != 0x80,
              let type = readExtendedValue(),
              let size = readExtendedValue(),
              size <= rbsp.endIndex - cursor else {
            cursor = rbsp.endIndex
            return nil
        }
        let start = cursor
        cursor += size
        return (type, start..<cursor)
    }

    private mutating func readExtendedValue() -> Int? {
        var result = 0
        while cursor < rbsp.endIndex {
            let byte = rbsp[cursor]
            cursor += 1
            let (sum, overflow) = result.addingReportingOverflow(Int(byte))
            guard !overflow else { return nil }
            if byte != 0xFF { return sum }
            result = sum
        }
        return nil
    }
}
