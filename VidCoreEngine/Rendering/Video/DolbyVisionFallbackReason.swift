import Foundation

/// Why system presentation handed a picture back to Metal.
public enum DolbyVisionFallbackReason: Equatable {
    case geometry
    case deinterlacing
    case interlacedSource
    case unsupportedProfile
    case systemUnavailable
    case rendererBackpressure
    case missingFrames
    case reconstructionFailed

    /// Set by the stream itself (its scan or pixel format), so a seek cannot change it;
    /// the others may clear after a flush and are retried.
    var persistsAcrossSeeks: Bool {
        switch self {
        case .interlacedSource, .unsupportedProfile: true
        default: false
        }
    }

    public var explanation: String {
        switch self {
        case .geometry: "The source orientation requires Metal."
        case .deinterlacing: "Forced deinterlacing requires Metal."
        case .interlacedSource: "Interlaced video requires Metal."
        case .unsupportedProfile: "This Dolby Vision profile or compatibility mode uses Metal."
        case .systemUnavailable: "System Dolby Vision presentation is unavailable."
        case .rendererBackpressure: "The system renderer stopped accepting video samples."
        case .reconstructionFailed: "Dolby Vision signal reconstruction failed."
        case .missingFrames: "Dolby Vision frames could not be prepared for system presentation."
        }
    }
}
