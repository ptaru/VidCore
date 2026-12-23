import Foundation

public enum ProbeLimiterHit: String, Sendable {
    case byteWindowHit = "byte_window_hit"
    case packetLimitHit = "packet_limit_hit"
}

public struct BitstreamCodecConfigResult {
    public var metadata: MediaVideoBitstreamMetadata
    public var hydratedCodecPrivate: Data
    public var parameterSetSource: MediaCodecConfigSource
    public var packetsScanned: Int
    public var limiterHit: ProbeLimiterHit?
    public var foundVPS: Int
    public var foundSPS: Int
    public var foundPPS: Int
}
