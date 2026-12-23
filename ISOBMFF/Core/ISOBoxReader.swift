import Foundation
import MediaReaderCore

public struct ISOBoxHeader: Sendable, Equatable {
    public let type: String
    public let start: Int
    public let size: Int
    public let headerSize: Int

    public var payloadRange: Range<Int> { (start + headerSize)..<(start + size) }
    public var end: Int { start + size }
}

public enum ISOBoxError: Error, Equatable {
    case truncated
    case invalidBox(String)
    case unsupported(String)
}

public struct ISOByteReader: Sendable {
    private let data: Data
    private let base: Int
    private let limit: Int
    public private(set) var position: Int

    public init(data: Data, range: Range<Int>? = nil) throws {
        let resolved = range ?? 0..<data.count
        guard resolved.lowerBound >= 0, resolved.upperBound <= data.count,
              resolved.lowerBound <= resolved.upperBound else {
            throw ISOBoxError.invalidBox("Reader range outside data")
        }
        self.data = data
        self.base = data.startIndex
        self.limit = resolved.upperBound
        self.position = resolved.lowerBound
    }

    public var remaining: Int { limit - position }

    public mutating func skip(_ count: Int) throws {
        guard count >= 0, count <= remaining else { throw ISOBoxError.truncated }
        position += count
    }

    public mutating func readUInt8() throws -> UInt8 {
        guard remaining >= 1 else { throw ISOBoxError.truncated }
        let value = data[base + position]
        position += 1
        return value
    }

    public mutating func readUInt16() throws -> UInt16 {
        guard remaining >= 2 else { throw ISOBoxError.truncated }
        let value = (UInt16(data[base + position]) << 8) | UInt16(data[base + position + 1])
        position += 2
        return value
    }

    public mutating func readUInt24() throws -> UInt32 {
        guard remaining >= 3 else { throw ISOBoxError.truncated }
        let value = (UInt32(data[base + position]) << 16)
            | (UInt32(data[base + position + 1]) << 8)
            | UInt32(data[base + position + 2])
        position += 3
        return value
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw ISOBoxError.truncated }
        let value = (UInt32(data[base + position]) << 24)
            | (UInt32(data[base + position + 1]) << 16)
            | (UInt32(data[base + position + 2]) << 8)
            | UInt32(data[base + position + 3])
        position += 4
        return value
    }

    public mutating func readInt32() throws -> Int32 {
        Int32(bitPattern: try readUInt32())
    }

    public mutating func readUInt64() throws -> UInt64 {
        let high = UInt64(try readUInt32())
        let low = UInt64(try readUInt32())
        return (high << 32) | low
    }

    public mutating func readInt64() throws -> Int64 {
        Int64(bitPattern: try readUInt64())
    }

    public mutating func readFixed16_16() throws -> Double {
        Double(Double(try readUInt32()) / 65536.0)
    }

    public mutating func readData(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw ISOBoxError.truncated }
        let sourceStart = base + position
        let slice = data[sourceStart..<(sourceStart + count)]
        position += count
        return Data(slice)
    }

    public mutating func readRemainingData() throws -> Data {
        try readData(remaining)
    }

    public mutating func readBytes(_ count: Int) throws -> [UInt8] {
        Array(try readData(count))
    }

    public mutating func readFourCC() throws -> String {
        let bytes = try readBytes(4)
        var value = ""
        value.reserveCapacity(4)
        for byte in bytes {
            value.unicodeScalars.append(UnicodeScalar(byte))
        }
        return value
    }

    public var currentOffset: Int { position }
}

/// FourCC as Latin-1 scalars, so QuickTime's ©-prefixed box types survive parsing.
private func fourCC(_ bytes: Data.SubSequence) -> String {
    var value = ""
    value.reserveCapacity(bytes.count)
    for byte in bytes { value.unicodeScalars.append(UnicodeScalar(byte)) }
    return value
}

public enum ISOBoxParser {
    static let minimumHeaderSize = 8

    /// Offsets are relative to `data`; `limit` bounds a size-0 box.
    public static func parseHeader(in data: Data, start: Int, limit: Int) throws -> ISOBoxHeader {
        guard start >= 0, limit <= data.count, start + 8 <= limit else { throw ISOBoxError.truncated }
        let base = data.startIndex + start
        let size32 = (UInt32(data[base]) << 24) | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8) | UInt32(data[base + 3])
        let type = fourCC(data[(base + 4)..<(base + 8)])
        var headerSize = 8
        let size: Int
        if size32 == 1 {
            guard start + 16 <= limit else { throw ISOBoxError.truncated }
            let bytes = data[(base + 8)..<(base + 16)]
            var value: UInt64 = 0
            for byte in bytes { value = (value << 8) | UInt64(byte) }
            guard value <= UInt64(Int.max) else { throw ISOBoxError.invalidBox("Oversized box") }
            size = Int(value)
            headerSize = 16
        } else if size32 == 0 {
            size = limit - start
        } else {
            size = Int(size32)
        }
        if type == "uuid" {
            guard start + headerSize + 16 <= limit else { throw ISOBoxError.truncated }
            headerSize += 16
        }
        guard size >= headerSize, size <= limit - start else {
            throw ISOBoxError.invalidBox("Invalid size for box \(type)")
        }
        return ISOBoxHeader(type: type, start: start, size: size, headerSize: headerSize)
    }

    public static func parseTopLevelHeader(in data: Data, fileOffset: Int64, fileLength: Int64) throws -> ISOBoxHeader {
        guard data.count >= 8 else { throw ISOBoxError.truncated }
        func uint32(_ index: Int) -> UInt32 {
            (UInt32(data[data.startIndex + index]) << 24)
                | (UInt32(data[data.startIndex + index + 1]) << 16)
                | (UInt32(data[data.startIndex + index + 2]) << 8)
                | UInt32(data[data.startIndex + index + 3])
        }
        let size32 = uint32(0)
        let type = fourCC(data[(data.startIndex + 4)..<(data.startIndex + 8)])
        var headerSize = 8
        let size64: Int64
        if size32 == 1 {
            guard data.count >= 16 else { throw ISOBoxError.truncated }
            var value: UInt64 = 0
            for index in 0..<8 {
                value = (value << 8) | UInt64(data[data.startIndex + 8 + index])
            }
            guard value <= UInt64(Int64.max) else { throw ISOBoxError.invalidBox("Oversized box") }
            size64 = Int64(value)
            headerSize = 16
        } else if size32 == 0 {
            size64 = fileLength - fileOffset
        } else {
            size64 = Int64(size32)
        }
        if type == "uuid" { headerSize += 16 }
        guard size64 >= Int64(headerSize), fileOffset <= fileLength, size64 <= fileLength - fileOffset else {
            throw ISOBoxError.invalidBox("Invalid top-level box size for \(type)")
        }
        guard size64 <= Int64(Int.max), fileOffset <= Int64(Int.max) else {
            throw ISOBoxError.invalidBox("Box outside supported range")
        }
        return ISOBoxHeader(type: type, start: Int(fileOffset), size: Int(size64), headerSize: headerSize)
    }

    /// Ignores a tail too short for a header (QuickTime's 32-bit zero terminator).
    public static func childBoxes(in data: Data, range: Range<Int>) throws -> [ISOBoxHeader] {
        var boxes: [ISOBoxHeader] = []
        var position = range.lowerBound
        while range.upperBound - position >= minimumHeaderSize {
            let header = try parseHeader(in: data, start: position, limit: range.upperBound)
            boxes.append(header)
            guard header.size > 0 else { throw ISOBoxError.invalidBox("Zero-sized child box") }
            position = header.end
        }
        return boxes
    }

    public static func firstChild(named type: String, in data: Data, range: Range<Int>) throws -> ISOBoxHeader? {
        var position = range.lowerBound
        while range.upperBound - position >= minimumHeaderSize {
            let header = try parseHeader(in: data, start: position, limit: range.upperBound)
            if header.type == type { return header }
            guard header.size > 0 else { break }
            position = header.end
        }
        return nil
    }

    public static func children(named type: String, in data: Data, range: Range<Int>) throws -> [ISOBoxHeader] {
        try childBoxes(in: data, range: range).filter { $0.type == type }
    }
}

public struct ISOFullBoxHeader: Sendable {
    public let version: UInt8
    public let flags: UInt32
}

public extension ISOByteReader {
    mutating func readFullBoxHeader() throws -> ISOFullBoxHeader {
        let byte = try readUInt8()
        let value = try readUInt24()
        return ISOFullBoxHeader(version: byte, flags: value)
    }
}
