import Foundation

/// Hardware decoding can afford deeper queues; software decoding stays conservative with memory.
public enum Buffers: Sendable {
    /// Uses software sizes until resolved against decoder hardware acceleration.
    case auto

    case software

    case hardware

    public var frameBufferSize: Int {
        switch self {
        case .auto:
            return Buffers.software.frameBufferSize
        case .software:
            return 4
        case .hardware:
            return 8
        }
    }

    public var packetQueueSize: Int {
        switch self {
        case .auto:
            return Buffers.software.packetQueueSize
        case .software:
            return 60
        case .hardware:
            return 240
        }
    }

    public func resolved(isHardwareAccelerated: Bool) -> Buffers {
        switch self {
        case .auto:
            return isHardwareAccelerated ? .hardware : .software
        default:
            return self
        }
    }
}
