import Foundation

/// A Dolby Vision decoder configuration record, as ISO BMFF and Matroska
/// (`BlockAdditionMapping` extra data) carry it.
public struct DolbyVisionConfiguration: Equatable, Hashable, Sendable {
    public var versionMajor: Int
    public var versionMinor: Int
    public var profile: Int
    public var level: Int
    public var rpuPresent: Bool
    public var enhancementLayerPresent: Bool
    public var baseLayerPresent: Bool
    /// `dv_bl_signal_compatibility_id`: what the base layer decodes as on its own.
    public var compatibilityID: Int

    public init(
        versionMajor: Int = 1, versionMinor: Int = 0, profile: Int, level: Int,
        rpuPresent: Bool = true, enhancementLayerPresent: Bool = false, baseLayerPresent: Bool = true,
        compatibilityID: Int
    ) {
        self.versionMajor = versionMajor
        self.versionMinor = versionMinor
        self.profile = profile
        self.level = level
        self.rpuPresent = rpuPresent
        self.enhancementLayerPresent = enhancementLayerPresent
        self.baseLayerPresent = baseLayerPresent
        self.compatibilityID = compatibilityID
    }

    /// Parses a record body (without its box header), or a complete box.
    public init?(record: Data) {
        var bytes = [UInt8](record)
        if bytes.count >= 13, let type = String(bytes: bytes[4..<8], encoding: .ascii),
            Self.boxTypes.contains(type)
        {
            bytes.removeFirst(8)
        }
        guard bytes.count >= 5 else { return nil }
        versionMajor = Int(bytes[0])
        versionMinor = Int(bytes[1])
        (profile, level) = Self.profileAndLevel(profileByte: bytes[2], levelByte: bytes[3])
        rpuPresent = bytes[3] & 0x04 != 0
        enhancementLayerPresent = bytes[3] & 0x02 != 0
        baseLayerPresent = bytes[3] & 0x01 != 0
        compatibilityID = Int(bytes[4] >> 4)
    }

    /// Decodes the profile and level fields from bytes 2 and 3 of a record body.
    public static func profileAndLevel(profileByte: UInt8, levelByte: UInt8) -> (profile: Int, level: Int) {
        (Int(profileByte >> 1), Int(profileByte & 1) << 5 | Int(levelByte >> 3))
    }

    public static let boxTypes: Set<String> = ["dvcC", "dvvC", "dvwC"]

    /// The box that carries this record: `dvcC` up to profile 7, `dvvC` for 8 to 10, `dvwC` beyond.
    public var boxType: String {
        switch profile {
        case ...7: "dvcC"
        case 8...10: "dvvC"
        default: "dvwC"
        }
    }

    public var record: Data {
        var bytes = [UInt8](repeating: 0, count: 24)
        bytes[0] = UInt8(truncatingIfNeeded: versionMajor)
        bytes[1] = UInt8(truncatingIfNeeded: versionMinor)
        bytes[2] = UInt8((profile & 0x7F) << 1 | (level >> 5) & 1)
        bytes[3] = UInt8((level & 0x1F) << 3)
            | (rpuPresent ? 0x04 : 0) | (enhancementLayerPresent ? 0x02 : 0) | (baseLayerPresent ? 0x01 : 0)
        bytes[4] = UInt8((compatibilityID & 0x0F) << 4)
        return Data(bytes)
    }

    // MARK: Levels

    private static let levels: [(level: Int, maxWidth: Int, maxPixelRate: Double)] = [
        (1, 1280, 22_118_400), (2, 1280, 27_648_000), (3, 1920, 49_766_400),
        (4, 2560, 62_208_000), (5, 3840, 124_416_000), (6, 3840, 199_065_600),
        (7, 3840, 248_832_000), (8, 3840, 398_131_200), (9, 3840, 497_664_000),
        (10, 3840, 995_328_000), (11, 7680, 995_328_000), (12, 7680, 1_990_656_000),
        (13, 7680, 3_981_312_000),
    ]

    /// The lowest level that covers a stream of this size and frame rate, or nil when none does.
    public static func level(width: Int, height: Int, frameRate: Double) -> Int? {
        guard width > 0, height > 0, frameRate.isFinite, frameRate > 0 else { return nil }
        let pixelRate = Double(width) * Double(height) * frameRate
        return levels.first { width <= $0.maxWidth && pixelRate <= $0.maxPixelRate * 1.0001 }?.level
    }

    // MARK: Presentation

    public enum BaseLayer: Sendable {
        case hdr10, sdr, hlg
    }

    /// What the base layer is on its own; nil when it needs the RPU (profile 5) or is unknown.
    public static func baseLayer(profile: Int, compatibilityID: Int) -> BaseLayer? {
        switch (profile, compatibilityID) {
        case (7, 6), (8, 1): .hdr10
        case (8, 2): .sdr
        case (8, 4): .hlg
        default: nil
        }
    }

    /// The compatibility ID macOS presents a single-layer picture as Dolby Vision with, or nil:
    /// profile 5, 8.1, 8.4, and profile 7 once its enhancement layer is folded into 8.1-style.
    public static func systemCompatibilityID(profile: Int, compatibilityID: Int) -> Int? {
        switch (profile, compatibilityID) {
        case (5, 0), (7, 6), (8, 1): 1
        case (8, 4): 4
        default: nil
        }
    }

    /// Whether the system decoder handles the stream as Dolby Vision (`dvh1`) unaided:
    /// a configuration it presents, with no enhancement layer to reconstruct.
    public var isSystemDecodable: Bool {
        !enhancementLayerPresent && profile != 7
            && Self.systemCompatibilityID(profile: profile, compatibilityID: compatibilityID) != nil
    }
}
