import Foundation

public struct AudioTrackInfo: Sendable, Equatable, Identifiable {
    public let id: Int
    public let streamIndex: Int
    public let language: String?
    public let title: String?
    public let codecName: String
    /// Sample rate in Hz.
    public let sampleRate: Int
    public let channels: Int
    public let isDefault: Bool
    /// External track's file; nil for container tracks.
    public var sourceURL: URL?
    /// E-AC-3 with Dolby Atmos objects (joint object coding).
    public var hasJointObjectCoding: Bool
    /// AAC-LC decoding with SBR (implicit HE-AAC); nil when not probed by the demuxer.
    public var signalsSBRImplicitly: Bool?

    public var displayName: String {
        let codecUpper = codecName.uppercased()
        let channelsDesc = channels == 1 ? "1ch" : "\(channels)ch"
        let lang = language?.uppercased() ?? "Unknown"

        if let title = title, !title.isEmpty {
            return "\(title) - \(lang), \(codecUpper), \(channelsDesc)"
        } else {
            return "\(lang), \(codecUpper), \(channelsDesc)"
        }
    }

    public init(
        id: Int? = nil, streamIndex: Int, language: String?, title: String?, codecName: String,
        sampleRate: Int, channels: Int, isDefault: Bool = false, sourceURL: URL? = nil,
        hasJointObjectCoding: Bool = false, signalsSBRImplicitly: Bool? = nil
    ) {
        self.signalsSBRImplicitly = signalsSBRImplicitly
        self.hasJointObjectCoding = hasJointObjectCoding
        self.id = id ?? streamIndex
        self.sourceURL = sourceURL
        self.streamIndex = streamIndex
        self.language = language
        self.title = title
        self.codecName = codecName
        self.sampleRate = sampleRate
        self.channels = channels
        self.isDefault = isDefault
    }
}
