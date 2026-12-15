import Compression
import Foundation

/// Inflates Matroska zlib content compression (ContentCompAlgo 0): an RFC 1950 stream
/// that `Compression` reads as raw deflate once the two-byte header is skipped.
enum MKVZlib {
    /// Output beyond this is treated as invalid data, bounding a hostile block.
    static let outputLimit = 64 * 1024 * 1024

    static func inflate(_ input: Data) throws -> Data {
        guard input.count >= 2 else { throw MKVProviderError.invalidData("Short zlib stream") }
        let cmf = input[input.startIndex]
        let flg = input[input.startIndex + 1]
        guard cmf & 0x0F == 8, (UInt16(cmf) << 8 | UInt16(flg)) % 31 == 0, flg & 0x20 == 0 else {
            throw MKVProviderError.invalidData("Invalid zlib header")
        }
        let body = input.dropFirst(2)

        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw MKVProviderError.invalidData("zlib initialisation failed")
        }
        defer { compression_stream_destroy(&stream) }

        let chunk = 64 * 1024
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: chunk)
        return try body.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Data in
            stream.src_ptr = source.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
            stream.src_size = source.count
            while true {
                let status = buffer.withUnsafeMutableBufferPointer { destination -> compression_status in
                    stream.dst_ptr = destination.baseAddress!
                    stream.dst_size = chunk
                    return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                let produced = chunk - stream.dst_size
                guard output.count + produced <= outputLimit else {
                    throw MKVProviderError.invalidData("zlib output too large")
                }
                output.append(buffer, count: produced)
                switch status {
                case COMPRESSION_STATUS_END:
                    return output
                case COMPRESSION_STATUS_OK:
                    // No progress with input exhausted means a truncated stream.
                    if produced == 0, stream.src_size == 0 {
                        throw MKVProviderError.invalidData("Truncated zlib stream")
                    }
                default:
                    throw MKVProviderError.invalidData("Corrupt zlib stream")
                }
            }
        }
    }
}
