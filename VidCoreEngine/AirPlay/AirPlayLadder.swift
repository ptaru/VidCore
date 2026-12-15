// Video variants an AirPlay HLS stream offers: the default ladder is the one validated by Scripts/Playback/hls_validate.py;
// custom ladders are not guaranteed to validate or encode in real time.

import Foundation

/// One video variant to offer when the source allows it: the unchanged original or a re-encode.
public struct AirPlayLadderRung: Codable, Sendable, Equatable, Hashable, Identifiable {
    public enum Codec: String, Codable, Sendable, CaseIterable {
        /// Source video unchanged when AirPlay accepts it as is (other settings ignored); always list first, as receivers start there.
        case original
        case hevc
        case h264
    }

    public enum Range: String, Codable, Sendable, CaseIterable {
        /// Source range: SDR, HDR10 or Profile 8.1 from convertible Dolby Vision; H.264 is always SDR.
        case source
        case sdr
    }

    public enum Bitrate: Codable, Sendable, Equatable, Hashable {
        /// Usual rate for the picture size (`AirPlayDeliveryPlanner.targetBitrate`).
        case automatic
        /// About the Authoring Specification's 1080p HEVC rung, for stepping down from 4K.
        case reduced
        /// Average video bits per second.
        case fixed(Int)
    }

    public var id = UUID()
    public var codec: Codec
    /// Tallest picture, scaled down preserving shape; nil for source size. Never scaled up.
    public var maximumHeight: Int?
    public var range: Range
    public var bitrate: Bitrate
    /// Highest frame rate by dropping pictures; nil for source rate (capped at 60, AirPlay receivers' limit).
    public var maximumFrameRate: Double?

    public init(
        codec: Codec, maximumHeight: Int? = nil, range: Range = .source, bitrate: Bitrate = .automatic,
        maximumFrameRate: Double? = nil
    ) {
        self.codec = codec
        self.maximumHeight = maximumHeight
        self.range = range
        self.bitrate = bitrate
        self.maximumFrameRate = maximumFrameRate
    }

    /// Identity is not part of a rung's meaning: two ladders with the same rungs are equal.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.codec == rhs.codec && lhs.maximumHeight == rhs.maximumHeight && lhs.range == rhs.range
            && lhs.bitrate == rhs.bitrate && lhs.maximumFrameRate == rhs.maximumFrameRate
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(codec)
        hasher.combine(maximumHeight)
        hasher.combine(range)
        hasher.combine(bitrate)
        hasher.combine(maximumFrameRate)
    }

    private enum CodingKeys: String, CodingKey {
        case codec, maximumHeight, range, bitrate, maximumFrameRate
    }
}

/// Video variants, best first. The planner drops unusable rungs (original when not copyable, HDR range for SDR,
/// larger than source) and duplicates; a ladder leaving nothing falls back to the standard one's re-encodes.
public struct AirPlayLadder: Codable, Sendable, Equatable, Hashable {
    public var rungs: [AirPlayLadderRung]

    public init(rungs: [AirPlayLadderRung]) {
        self.rungs = rungs
    }

    /// Validated default: original when copyable, otherwise source picture in HEVC; a 1080p HEVC step down in the same range;
    /// and H.264 SDR ≤1080p for clients without HEVC/HDR.
    public static let standard = AirPlayLadder(rungs: [
        AirPlayLadderRung(codec: .original),
        AirPlayLadderRung(codec: .hevc),
        AirPlayLadderRung(codec: .hevc, maximumHeight: 1080, bitrate: .reduced),
        AirPlayLadderRung(codec: .h264, maximumHeight: 1080, range: .sdr),
    ])

    public var isStandard: Bool { self == Self.standard }

    public var offersOriginal: Bool { rungs.contains { $0.codec == .original } }

    var encodedRungs: [AirPlayLadderRung] { rungs.filter { $0.codec != .original } }
}
