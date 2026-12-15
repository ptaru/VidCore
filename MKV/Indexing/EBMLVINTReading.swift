import Foundation

func EBMLIsUnknownSizedElement(value: Int64, length: Int) -> Bool {
    guard value >= 0, length > 0, length <= 8 else { return false }
    let payloadBits = length * 7
    let mask = (UInt64(1) << payloadBits) - 1
    return UInt64(value) == mask
}

protocol EBMLVINTReading {
    mutating func readVINTByte() throws -> UInt8
}

extension EBMLVINTReading {
    mutating func readVINT() throws -> (value: Int64, length: Int, rawID: Int64) {
        try EBMLReadVINT { try readVINTByte() }
    }
}

/// One decoder for buffered spans and readers crossing chunk boundaries.
@inline(__always)
func EBMLReadVINT(readByte: () throws -> UInt8) throws -> (value: Int64, length: Int, rawID: Int64) {
    let firstByte = try readByte()
    let length: Int
    if firstByte & 0x80 != 0 { length = 1 }
    else if firstByte & 0x40 != 0 { length = 2 }
    else if firstByte & 0x20 != 0 { length = 3 }
    else if firstByte & 0x10 != 0 { length = 4 }
    else if firstByte & 0x08 != 0 { length = 5 }
    else if firstByte & 0x04 != 0 { length = 6 }
    else if firstByte & 0x02 != 0 { length = 7 }
    else if firstByte & 0x01 != 0 { length = 8 }
    else { throw MKVProviderError.invalidData("Invalid VINT") }

    var rawID: Int64 = Int64(firstByte)
    let mask: UInt8 = 0xFF >> length
    var value: Int64 = Int64(firstByte & mask)
    if length > 1 {
        for _ in 1..<length {
            let byte = Int64(try readByte())
            rawID = (rawID << 8) | byte
            value = (value << 8) | byte
        }
    }
    return (value, length, rawID)
}
