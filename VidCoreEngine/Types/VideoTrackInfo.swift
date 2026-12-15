import MediaCore

public struct VideoTrackInfo: Sendable, Equatable, Identifiable {
    public let streamIndex: Int
    public let title: String?
    public let codecName: String
    public let width: Int
    public let height: Int

    public let doviProfile: Int
    public let doviCompatibilityID: Int
    public enum Presentation: Sendable { case original, melCompatibility, hdr10Plus, baseLayer }
    public var presentation: Presentation = .original

    public var usesBaseLayer: Bool { presentation == .baseLayer }
    public var dolbyVisionFEL: Bool?
    public var hasHDR10Plus = false

    public var id: Int {
        switch presentation {
        case .original: return streamIndex
        case .melCompatibility: return Int.min + streamIndex
        case .hdr10Plus: return (Int.min / 2) + streamIndex
        case .baseLayer: return ~streamIndex
        }
    }

    public var selectionTitle: String? {
        guard doviProfile > 0 || hasHDR10Plus else { return title?.isEmpty == false ? title : nil }
        let format: String? = switch presentation {
        case .hdr10Plus: "HDR10+"
        case .baseLayer: metalPresentationName
        case .original, .melCompatibility:
            doviProfile > 0 ? "Dolby Vision" : "HDR10+"
        }
        guard let format else { return title }
        guard let title, !title.isEmpty else { return format }
        return "\(title) (\(format))"
    }

    /// Profile 5 keeps its reshaping metadata when explicitly presented through Metal.
    var metalPresentationName: String? {
        doviProfile == 5 ? "Reshape only" : baseLayerName
    }

    public var baseLayerName: String? {
        if doviProfile == 0 && hasHDR10Plus { return "HDR10" }
        return switch DolbyVisionConfiguration.baseLayer(profile: doviProfile, compatibilityID: doviCompatibilityID) {
        case .hdr10: "HDR10"
        case .sdr: "SDR"
        case .hlg: "HLG"
        case nil: nil
        }
    }

    private var dolbyVisionProfileLabel: String {
        if presentation == .melCompatibility { return "P7 MEL compatibility" }
        switch (doviProfile, doviCompatibilityID, dolbyVisionFEL) {
        case (7, _, .some(true)): return "P7 FEL"
        case (7, _, .some(false)): return "P7 MEL"
        case (8, 1, _): return "P8.1"
        case (8, 2, _): return "P8.2"
        case (8, 4, _): return "P8.4"
        default: return "P\(doviProfile)"
        }
    }

    var resolution: String { "\(width)×\(height)" }

    public var formatDetails: String {
        let format = "\(resolution) · \(codecName.uppercased())"
        if presentation == .hdr10Plus || (doviProfile == 0 && hasHDR10Plus && !usesBaseLayer) {
            return "\(format) · HDR10+"
        }
        guard doviProfile > 0, !usesBaseLayer || doviProfile == 5 else { return format }
        return "\(format) · \(dolbyVisionProfileLabel)"
    }

    public var displayName: String {
        guard let selectionTitle else { return formatDetails }
        return "\(selectionTitle) – \(formatDetails)"
    }
}
