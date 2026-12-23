import Foundation
import MediaExtension
import CoreMedia
@preconcurrency import AVFoundation
import AudioToolbox
import MediaCore
import MediaReaderCore
import MKV
import ISOBMFF
import OSLog

/// Sendable: index, track readers and revision guarded by `stateLock`; immutable settings set in `init`;
/// indexer reads only source bytes.
final class ISOFormatReader: NSObject, MEFormatReader, SampleCursorHost, @unchecked Sendable {
    let codecSettings: MCReaderCodecSettings = ReaderCodecStore.snapshot()
    let byteSource: MEByteSource
    let diagnosticsMode: MediaDiagnosticsMode
    let diagnostics: ReaderDiagnostics
    let preparedCursorCache = PreparedCursorViewCache()
    let cursorAnalysisCache: MediaCursorAnalysisCache
    let sourceFileLength: Int64
    var cursorMailbox: SequentialObservationMailbox? { nil }

    private let mediaSource: MediaByteSource
    private let stateLock = NSLock()
    private var index: ISOBMFFIndex?
    private var indexTask: Task<ISOBMFFIndex, Error>?
    private var loadedTracks: [ISOTrackReader] = []
    private var revision = 0

    init(byteSource: MEByteSource) {
        self.byteSource = byteSource
        let adapter = MEByteSourceAdapter(base: byteSource)
        self.mediaSource = adapter
        self.diagnosticsMode = adapter.diagnosticsMode
        self.diagnostics = ReaderDiagnostics(mode: adapter.diagnosticsMode)
        self.sourceFileLength = adapter.fileLength
        self.cursorAnalysisCache = MediaCursorAnalysisCache()
        super.init()
    }

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    var isQuickTimeContainer: Bool {
        withStateLock { index?.majorBrand?.hasPrefix("qt") ?? false }
    }

    private lazy var supportedAudioFormatIDs: Set<AudioFormatID>? = {
        var propertySize: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &propertySize) == noErr,
              propertySize > 0 else { return nil }
        let count = Int(propertySize) / MemoryLayout<AudioFormatID>.size
        var formatIDs = Array(repeating: AudioFormatID(0), count: count)
        guard AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &propertySize, &formatIDs) == noErr else {
            return nil
        }
        return Set(formatIDs)
    }()

    private func loadIndex() async throws -> ISOBMFFIndex {
        try Task.checkCancellation()
        if let cached = withStateLock({ index }) { return cached }
        let task: Task<ISOBMFFIndex, Error> = withStateLock {
            if let existing = indexTask { return existing }
            let source = mediaSource
            let created = Task { try await ISOBMFFIndexer().load(byteSource: source) }
            indexTask = created
            return created
        }
        do {
            let result = try await task.value
            withStateLock {
                if index == nil {
                    index = result
                    revision &+= 1
                }
                indexTask = nil
            }
            return withStateLock { index! }
        } catch {
            withStateLock { indexTask = nil }
            throw error
        }
    }

    private func requireReadableIndex() async throws -> ISOBMFFIndex {
        try await loadIndex()
    }

    func loadFileInfo(completionHandler: @escaping (MEFileInfo?, (any Error)?) -> Void) {
        let completion = HostCompletion(completionHandler)
        Task { [weak self] in
            guard let self else {
                await completion.onMain(nil, MEError(.internalFailure))
                return
            }
            do {
                let index = try await requireReadableIndex()
                let info = MEFileInfo()
                switch index.fragmentsStatus {
                case .couldNotContainFragments:
                    info.fragmentsStatus = .couldNotContainFragments
                case .canContainButDoesNotContainFragments:
                    info.fragmentsStatus = .couldContainButDoesNotContainFragments
                case .containsFragments:
                    info.fragmentsStatus = .containsFragments
                }
                if let duration = index.durationSeconds, duration > 0 {
                    info.duration = CMTime(seconds: duration, preferredTimescale: 1_000_000_000)
                } else {
                    info.duration = .indefinite
                }
                await completion.onMain(info, nil)
            } catch {
                await completion.onMain(nil, mapIndexingError(error))
            }
        }
    }

    func loadTrackReaders(completionHandler: @escaping ([any METrackReader]?, (any Error)?) -> Void) {
        let completion = HostCompletion(completionHandler)
        Task { [weak self] in
            guard let self else {
                await completion.onMain(nil, MEError(.internalFailure))
                return
            }
            do {
                let index = try await requireReadableIndex()
                let models = MKVFormatReaderHostHelpers.exposedTracks(
                    from: index.trackModels(),
                    supportedAudioFormatIDs: supportedAudioFormatIDs
                )
                let tracks = withStateLock { () -> [ISOTrackReader] in
                    var byIndex = Dictionary(uniqueKeysWithValues: self.loadedTracks.map { ($0.modelIndex, $0) })
                    var resolved: [ISOTrackReader] = []
                    for model in models {
                        if let existing = byIndex[model.index] {
                            resolved.append(existing)
                            continue
                        }
                        guard var source = index.tracks.first(where: { $0.model.index == model.index }) else { continue }
                        source.model = model
                        let track = ISOTrackReader(trackIndex: source, formatReader: self, revision: self.revision)
                        byIndex[model.index] = track
                        resolved.append(track)
                    }
                    self.loadedTracks = resolved
                    return resolved
                }
                await completion.onMain(tracks, nil)
            } catch {
                await completion.onMain(nil, mapIndexingError(error))
            }
        }
    }

    func loadMetadata(completionHandler: @escaping ([AVMetadataItem]?, (any Error)?) -> Void) {
        let completion = HostCompletion(completionHandler)
        Task { [weak self] in
            guard let self else {
                await completion.onMain(nil, MEError(.internalFailure))
                return
            }
            do {
                let index = try await requireReadableIndex()
                var metadata: [AVMetadataItem] = []
                let title = (byteSource.fileName as NSString).deletingPathExtension
                if !title.isEmpty {
                    metadata.append(MKVFormatReaderHostHelpers.metadataItem(
                        identifier: .commonIdentifierTitle, stringValue: title))
                }
                let container = index.majorBrand.map { "ISO Base Media (\($0))" } ?? "ISO Base Media"
                metadata.append(MKVFormatReaderHostHelpers.metadataItem(
                    identifier: .commonIdentifierType, stringValue: container))
                metadata.append(MKVFormatReaderHostHelpers.metadataItem(
                    identifier: .commonIdentifierSoftware, stringValue: "VidCore Format Reader"))
                await completion.onMain(metadata, nil)
            } catch {
                await completion.onMain(nil, mapIndexingError(error))
            }
        }
    }

    func cursorStructuralRevisionValue() -> Int? {
        withStateLock { index == nil ? nil : revision }
    }

    func endSequentialInterest(cursorID: String) async {}
    func observeSequential(cursorID: String, trackIndex: Int, offset: Int64, seconds: Double,
                           direction: SeekContinuationDirection) async {}

    func mapIndexingError(_ error: Error) -> Error {
        if let meError = error as? MEError { return meError }
        if error is CancellationError { return CancellationError() }
        if let provider = error as? MediaProviderError {
            switch provider {
            case .cancelled:
                return CancellationError()
            case .unsupported:
                return MEError(.unsupportedFeature)
            case .invalidData:
                return MEError(.parsingFailure)
            }
        }
        return MEError(.parsingFailure)
    }
}

extension ISOFormatReader {
    var cursorStructuralRevision: Int? { cursorStructuralRevisionValue() }
}
