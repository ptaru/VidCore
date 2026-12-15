import Foundation

/// Why system presentation handed a picture back to Metal.
public enum DolbyVisionFallbackReason: Equatable {
    case geometry
    case deinterlacing
    case unsupportedProfile
    case systemUnavailable
    case rendererBackpressure
    case missingFrames
    case reconstructionFailed

    public var explanation: String {
        switch self {
        case .geometry: "The source orientation requires Metal."
        case .deinterlacing: "Forced deinterlacing requires Metal."
        case .unsupportedProfile: "This Dolby Vision profile or compatibility mode uses Metal."
        case .systemUnavailable: "System Dolby Vision presentation is unavailable."
        case .rendererBackpressure: "The system renderer stopped accepting video samples."
        case .reconstructionFailed: "Dolby Vision signal reconstruction failed."
        case .missingFrames: "Dolby Vision frames could not be prepared for system presentation."
        }
    }
}
