import CryptoKit
import Foundation

enum ProcessingReference {
    /// Updates shipped READMEs and leaves user-authored copies in place.
    static func install(_ resource: String, replacing legacyDigests: Set<String>, in directory: URL) throws {
        guard let source = Bundle(for: RenderingEngine.self).url(forResource: resource, withExtension: "txt") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(resource).txt"])
        }
        let reference = try Data(contentsOf: source)

        for name in ["README.txt", "VidCore Reference.txt"] {
            let destination = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: destination.path) {
                try reference.write(to: destination, options: .withoutOverwriting)
                return
            }
            guard let existing = try? Data(contentsOf: destination) else { continue }
            if existing == reference { return }
            let digest = SHA256.hash(data: existing).map { String(format: "%02x", $0) }.joined()
            if legacyDigests.contains(digest) {
                try reference.write(to: destination, options: .atomic)
                return
            }
        }
    }
}
