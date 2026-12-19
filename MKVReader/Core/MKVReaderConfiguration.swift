import AVFoundation
import MediaCore
import MKV
import MediaExtension

/// Only a control asset metadata request can apply a change.
/// Ordinary MKV/WebM files never enter this path.
final class MKVReaderConfiguration: NSObject, MEFormatReader {
    private let source: MEByteSource

    init(source: MEByteSource) {
        self.source = source
    }

    func loadFileInfo(completionHandler: @escaping (MEFileInfo?, Error?) -> Void) {
        let info = MEFileInfo()
        info.fragmentsStatus = .couldNotContainFragments
        info.duration = CMTime(value: 1, timescale: 1)
        completionHandler(info, nil)
    }

    func loadTrackReaders(completionHandler: @escaping ([any METrackReader]?, Error?) -> Void) {
        // AVFoundation rejects trackless media extensions before returning
        // metadata. Supply a description only, with no playable samples.
        let model = MKVTrackModel(
            index: 0, type: .video, codec: "V_MPEG4/ISO/AVC", width: 16, height: 16,
            extradata: nil, effectiveExtradata: nil, codecConfigSource: nil,
            dolbyVisionConfigurationData: nil, fourcc: "avc1", timescale: 1000,
            nominalFPS: 1, frameDuration: 1_000_000_000, sampleRate: nil, channels: nil,
            audioBitDepth: nil, samplesPerFrame: nil, codecDelay: nil, seekPreRoll: nil,
            videoMetadata: nil, containerVideoMetadata: nil, maxReorderFrames: 0,
            isEnabledTrack: true, isDefaultTrack: true, metadata: .empty, samples: [])
        completionHandler([MKVTrackReader(trackModel: model, revision: 0)], nil)
    }

    func loadMetadata(completionHandler: @escaping ([AVMetadataItem]?, Error?) -> Void) {
        let length = source.fileLength
        guard length > 0, length <= MCReaderCodecSettings.maxBytes else {
            completionHandler(nil, MEError(.invalidParameter))
            return
        }
        let completion = HostCompletion(completionHandler)
        source.read(length: Int(length), from: 0) { data, error in
            guard let data, data.count == length, error == nil else {
                completion(nil, error ?? MEError(.parsingFailure))
                return
            }
            do {
                let result = try ReaderCodecStore.exchange(data)
                let item = MKVFormatReaderHostHelpers.metadataItem(
                    identifier: .commonIdentifierTitle, stringValue: String(decoding: result, as: UTF8.self))
                completion([item], nil)
            } catch {
                completion(nil, MEError(.invalidParameter))
            }
        }
    }
}

enum ReaderCodecStore {
    private static var directory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("VidCoreReader", isDirectory: true)
    }

    static func snapshot(in folder: URL? = nil) -> MCReaderCodecSettings {
        load(from: (folder ?? directory).appendingPathComponent("codecs.json")) ?? MCReaderCodecSettings()
    }

    private static func load(from file: URL) -> MCReaderCodecSettings? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(MCReaderCodecSettings.self, from: data)
    }

    /// A downloaded file cannot predict the current revision. This prevents
    /// blind writes and stale edits, but does not authenticate the calling app.
    static func exchange(_ request: Data, in folder: URL? = nil) throws -> Data {
        let isQuery = request == MCReaderCodecSettings.query
        let change = isQuery ? nil : try JSONDecoder().decode(MCReaderCodecSettings.self, from: request)
        let root = folder ?? directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Independent host processes can open the reader simultaneously.
        let fd = open(root.appendingPathComponent("settings.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MEError(.internalFailure) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw MEError(.internalFailure) }
        let file = root.appendingPathComponent("codecs.json")
        let current = load(from: file)
        if let change {
            guard let current else { throw MEError(.invalidParameter) }
            // AVFoundation can request metadata more than once per asset.
            // Repeating an applied request only reads back the current state.
            if change.standardAV1 == current.standardAV1 && change.standardVP9 == current.standardVP9 {
                return try JSONEncoder().encode(current)
            }
            guard change.revision == current.revision else { throw MEError(.invalidParameter) }
            let next = MCReaderCodecSettings(standardAV1: change.standardAV1, standardVP9: change.standardVP9)
            let data = try JSONEncoder().encode(next)
            try data.write(to: file, options: .atomic)
            return data
        }
        let data = try JSONEncoder().encode(current ?? MCReaderCodecSettings())
        if current == nil { try data.write(to: file, options: .atomic) }
        return data
    }
}
