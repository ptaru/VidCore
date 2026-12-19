import Foundation

/// A snapshot returned by MKVReader. Only the reader issues new revisions.
public struct MCReaderCodecSettings: Codable, Equatable, Sendable {
    public var standardAV1: Bool
    public var standardVP9: Bool
    public let revision: UUID

    public init(standardAV1: Bool = false, standardVP9: Bool = false) {
        self.standardAV1 = standardAV1
        self.standardVP9 = standardVP9
        revision = UUID()
    }

    public static let query = Data("VidCore.Reader.Settings.1".utf8)
    public static let maxBytes = 512
}
