import CryptoKit
import Foundation

/// Persistent disk cache of OCR-recognised subtitle cues keyed by file fingerprint and stream.
public enum SubtitleOCRCache {
    public struct Summary: Sendable, Equatable {
        public let entryCount: Int
        public let totalBytes: Int64

        public init(entryCount: Int, totalBytes: Int64) {
            self.entryCount = entryCount
            self.totalBytes = totalBytes
        }
    }

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SubtitleOCR", isDirectory: true)
    }

    public static func cacheKey(
        fileURL: URL,
        streamIndex: Int,
        codecName: String,
        titleID: String?,
        accuracy: SubtitleOCRAccuracy = .current
    ) -> String {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let fileSize = values?.fileSize ?? 0
        let modTime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let raw = "v2|\(fileURL.standardizedFileURL.path)|\(fileSize)|\(modTime)|\(streamIndex)|\(codecName)|\(titleID ?? "")|\(accuracy.rawValue)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func load(key: String, directory: URL? = nil) -> [SubtitleSearchCue]? {
        read([SubtitleSearchCue].self, key: key, directory: directory ?? defaultDirectory)
    }

    public static func save(_ cues: [SubtitleSearchCue], forKey key: String, directory: URL? = nil) {
        write(cues, key: key, directory: directory ?? defaultDirectory)
    }

    // MARK: Entries (shared with `GeneratedSubtitleCache`)

    /// Entries are LZFSE-compressed JSON; plain `.json` entries from earlier versions are still read.
    static let fileExtension = "lzfse"
    private static let legacyExtension = "json"
    private static let entryExtensions: Set<String> = [fileExtension, legacyExtension]

    static func read<T: Decodable>(_ type: T.Type, key: String, directory: URL) -> T? {
        let compressed = directory.appendingPathComponent(key).appendingPathExtension(fileExtension)
        if let data = try? Data(contentsOf: compressed),
            let json = try? (data as NSData).decompressed(using: .lzfse) as Data
        {
            return try? JSONDecoder().decode(type, from: json)
        }
        let legacy = directory.appendingPathComponent(key).appendingPathExtension(legacyExtension)
        guard let data = try? Data(contentsOf: legacy) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Best effort: a cache that cannot be written is simply missing next time.
    static func write<T: Encodable>(_ value: T, key: String, directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let json = try JSONEncoder().encode(value)
            let data = try (json as NSData).compressed(using: .lzfse) as Data
            try data.write(
                to: directory.appendingPathComponent(key).appendingPathExtension(fileExtension), options: .atomic)
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(key).appendingPathExtension(legacyExtension))
        } catch {
            // Ignore write errors.
        }
    }

    public static func summary(directory: URL? = nil) -> Summary {
        let dir = directory ?? defaultDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return Summary(entryCount: 0, totalBytes: 0)
        }
        var count = 0
        var bytes: Int64 = 0
        for url in urls where entryExtensions.contains(url.pathExtension) {
            count += 1
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            bytes += Int64(size)
        }
        return Summary(entryCount: count, totalBytes: bytes)
    }

    public static func clear(directory: URL? = nil) {
        let dir = directory ?? defaultDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls where entryExtensions.contains(url.pathExtension) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
