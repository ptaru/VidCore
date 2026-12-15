// gzip (RFC 1952) for HLS playlists, required by Apple's HLS Authoring Specification.

import Foundation

enum AirPlayGzip {
    static func compress(_ data: Data) -> Data? {
        // Foundation's zlib algorithm writes raw DEFLATE, without zlib or gzip framing.
        guard let deflated = try? (data as NSData).compressed(using: .zlib) as Data else { return nil }
        var result = Data(capacity: deflated.count + 18)
        // Magic, deflate, no flags, no modification time, no extra flags, unknown OS.
        result.append(contentsOf: [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF])
        result.append(deflated)
        appendLittleEndian(crc32(data), to: &result)
        appendLittleEndian(UInt32(truncatingIfNeeded: data.count), to: &result)
        return result
    }

    static func isAccepted(byAcceptEncoding header: String?) -> Bool {
        guard let header else { return false }
        return header.split(separator: ",").contains { item in
            let parts = item.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard parts.first == "gzip" || parts.first == "*" else { return false }
            // `q=0` refuses the coding.
            return !parts.dropFirst().contains { $0.hasPrefix("q=") && (Double($0.dropFirst(2)) ?? 1) == 0 }
        }
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    private static func appendLittleEndian(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}
