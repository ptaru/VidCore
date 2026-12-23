import Foundation

public struct SubtitleTrackInfo: Sendable, Equatable, Identifiable {
    public let id: Int
    /// Container stream index, or an assigned ID for an external track.
    public let streamIndex: Int
    public let language: String?
    public let title: String?
    public let codecName: String
    public let isDefault: Bool
    /// Bitmap formats (dvd_subtitle, pgs, hdmv_pgs).
    public let isBitmap: Bool
    /// Forced/foreign dialogue only.
    public let isForced: Bool
    /// Deaf and hard of hearing (SDH).
    public let isHearingImpaired: Bool

    public let sourceURL: URL?

    public var displayName: String {
        if let sourceURL {
            return title ?? sourceURL.lastPathComponent
        }
        let codecUpper = codecName.uppercased()
        let lang = language?.uppercased() ?? "Unknown"
        if let title = title, !title.isEmpty {
            return "\(title) - \(lang)"
        } else {
            return "\(lang) (\(codecUpper))"
        }
    }

    public var detailedName: String {
        if sourceURL != nil { return "\(displayName) (\(codecName.uppercased()))" }
        let lang = language?.uppercased() ?? "Unknown"
        if let title, !title.isEmpty {
            return "\(title) - \(lang) (\(codecName.uppercased()))"
        }
        return displayName
    }

    public init(
        streamIndex: Int, language: String?, title: String?, codecName: String,
        isDefault: Bool = false,
        isBitmap: Bool = false,
        isForced: Bool = false,
        isHearingImpaired: Bool = false,
        sourceURL: URL? = nil
    ) {
        self.id = streamIndex
        self.streamIndex = streamIndex
        self.language = language
        self.title = title
        self.codecName = codecName
        self.isDefault = isDefault
        self.isBitmap = isBitmap
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.sourceURL = sourceURL
    }
}
