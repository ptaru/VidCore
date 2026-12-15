import Foundation

struct EBMLClusterTrackInfo {
    let type: MKVTrackType
    let isAAC: Bool
    let frameDuration: Int64?
    let sampleRate: Double?
    let samplesPerFrame: Int?
    var codec: String? = nil
    var strippedHeader: Data? = nil
    var alacFrameLength: Int? = nil
}

/// Immutable worker inputs. Structural discovery and ordered track merging stay with the provider;
/// the shared completed-metadata cache retains its own lock.
struct EBMLSampleExecutionContext {
    let timecodeScale: UInt64
    let trackInfo: [Int: EBMLClusterTrackInfo]
    let streamingBufferSize: Int
    let indexingContext: IndexingContext?
    let clusterMetadataCache: EBMLClusterMetadataCache

    func checkCancellation() throws {
        try EBMLBlockingWorkerPool.checkCancellation()
        if let indexingContext { try indexingContext.checkCancellation() }
        else if Task.isCancelled { throw MKVProviderError.cancelled }
    }

    static func finitePayloadSize(_ sizeVINT: (value: Int64, length: Int, rawID: Int64), context: String) throws -> Int {
        if EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) {
            throw MKVProviderError.invalidData("Unknown-sized element not supported in \(context)")
        }
        guard sizeVINT.value >= 0, sizeVINT.value <= Int64(Int.max) else {
            throw MKVProviderError.invalidData("Invalid payload size in \(context)")
        }
        return Int(sizeVINT.value)
    }

    func readRange(byteSource: MKVByteSource, offset: Int64, length: Int) async throws -> Data {
        try checkCancellation()
        let actualLen = min(Int64(length), byteSource.fileLength - offset)
        guard actualLen > 0 else { throw MKVProviderError.invalidData("EOF") }
        return try await byteSource.readData(length: Int(actualLen), from: offset, context: indexingContext)
    }
}

enum EBMLSampleElementID: Int64 {
    case cluster = 0x1F43B675
    case clusterTimecode = 0xE7
    case simpleBlock = 0xA3
    case blockGroup = 0xA0
    case block = 0xA1
    case blockDuration = 0x9B
    case referenceBlock = 0xFB
    case discardPadding = 0x75A2
}
