import AppKit
import CoreGraphics
import Foundation
import VidCoreEngine

public struct DisplayCalibration: Equatable, Codable, Sendable, Identifiable {
    /// Stable UUID string from `CGDisplayCreateUUIDFromDisplayID`, or numeric fallback.
    public let displayID: String
    public var displayName: String
    /// Per-display 3D LUT overrides (nil = inherit default/profile).
    public var sdrLUT: String?
    public var hdrLUT: String?
    /// Per-display HDR tone-mapping override (nil = inherit default/profile).
    public var toneMapping: VideoHDRToneMapping?
    /// Per-display target peak brightness in nits (nil = inherit, 0 = automatic headroom).
    public var hdrTargetPeakNits: Double?

    public var id: String { displayID }

    public var isEmpty: Bool {
        sdrLUT == nil && hdrLUT == nil && toneMapping == nil && hdrTargetPeakNits == nil
    }

    public init(
        displayID: String,
        displayName: String,
        sdrLUT: String? = nil,
        hdrLUT: String? = nil,
        toneMapping: VideoHDRToneMapping? = nil,
        hdrTargetPeakNits: Double? = nil
    ) {
        self.displayID = displayID
        self.displayName = displayName
        self.sdrLUT = sdrLUT
        self.hdrLUT = hdrLUT
        self.toneMapping = toneMapping
        self.hdrTargetPeakNits = hdrTargetPeakNits
    }

    public func applied(to settings: VideoProcessingSettings) -> VideoProcessingSettings {
        var result = settings
        if let sdrLUT { result.sdrLUT = sdrLUT }
        if let hdrLUT { result.hdrLUT = hdrLUT }
        if let toneMapping { result.toneMapping = toneMapping }
        if let hdrTargetPeakNits { result.hdrTargetPeakNits = hdrTargetPeakNits }
        return result
    }
}

enum DisplayIdentifier {
    static func id(for screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let cgID = CGDirectDisplayID(number.uint32Value)
        if let uuid = CGDisplayCreateUUIDFromDisplayID(cgID)?.takeRetainedValue(),
           let cfString = CFUUIDCreateString(kCFAllocatorDefault, uuid) {
            return cfString as String
        }
        return String(cgID)
    }

    static func connectedDisplays() -> [(id: String, name: String)] {
        NSScreen.screens.compactMap { screen in
            guard let id = id(for: screen) else { return nil }
            return (id: id, name: screen.localizedName)
        }
    }
}
