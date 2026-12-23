import Foundation
import MediaExtension
import CoreMedia
import AVFoundation
import MKV
import OSLog

extension MKVFormatReader {
    func loadFileInfo(completionHandler: @escaping (MEFileInfo?, (any Error)?) -> Void) {
        let completion = HostCompletion(completionHandler)
        Task { [weak self] in
            guard let self else {
                await completion.onMain(nil, MEError(.internalFailure))
                return
            }
            if diagnosticsMode == .detailed { MKVIndexingLog.readiness.info(
                "loadFileInfo requested file=\(byteSource.fileName, privacy: .public)"
            ) }
            do {
                let snapshot = try await getHeader()
                let duration = cacheSnapshotAndResolveDuration(snapshot)

                let info = MEFileInfo()
                info.fragmentsStatus = .couldNotContainFragments
                info.duration = duration > 0
                    ? CMTime(seconds: duration, preferredTimescale: 1000000000)
                    : .indefinite
                await completion.onMain(info, nil)
            } catch {
                let mapped = mapIndexingError(error)
                MKVIndexingLog.indexing.error(
                    "loadFileInfo failed error=\(String(describing: mapped), privacy: .public)"
                )
                await completion.onMain(nil, mapped)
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
            if diagnosticsMode == .detailed { MKVIndexingLog.readiness.info(
                "loadTrackReaders requested file=\(byteSource.fileName, privacy: .public)"
            ) }
            do {
                let snapshot = try await getHeader()
                let resolvedTracks = cacheSnapshotAndResolveTracks(snapshot)
                await completion.onMain(resolvedTracks, nil)
            } catch {
                let mapped = mapIndexingError(error)
                MKVIndexingLog.indexing.error(
                    "loadTrackReaders failed error=\(String(describing: mapped), privacy: .public)"
                )
                await completion.onMain(nil, mapped)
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
            if diagnosticsMode == .detailed { MKVIndexingLog.readiness.info(
                "loadMetadata requested file=\(byteSource.fileName, privacy: .public)"
            ) }
            do {
                let snapshot = try await getHeader()
                let context = cacheSnapshotAndResolveMetadataContext(snapshot)
                let exposedTracks = context.exposedTracks
                let fileName = context.fileName
                let containerMetadata = context.containerMetadata
                let durationSeconds = context.durationSeconds

                var metadata: [AVMetadataItem] = []
                let title = ((fileName ?? byteSource.fileName) as NSString).deletingPathExtension
                if !title.isEmpty {
                    metadata.append(MKVFormatReaderHostHelpers.metadataItem(identifier: .commonIdentifierTitle, stringValue: title))
                }

                let containerType = containerMetadata?.formatLongName ?? "Matroska"
                metadata.append(MKVFormatReaderHostHelpers.metadataItem(identifier: .commonIdentifierType, stringValue: containerType))

                metadata.append(MKVFormatReaderHostHelpers.metadataItem(identifier: .commonIdentifierSoftware, stringValue: "VidCore MKVFormatExtension"))

                let videoTracks = exposedTracks.filter { $0.type == .video }
                let audioTracks = exposedTracks.filter { $0.type == .audio }

                var subjectParts: [String] = []
                if !videoTracks.isEmpty {
                    let codecs = Set(videoTracks.map { $0.codec.uppercased() })
                    subjectParts.append("video: \(codecs.sorted().joined(separator: ", "))")
                }
                if !audioTracks.isEmpty {
                    let codecs = Set(audioTracks.map { $0.codec.uppercased() })
                    subjectParts.append("audio: \(codecs.sorted().joined(separator: ", "))")
                }
                if !subjectParts.isEmpty {
                    metadata.append(MKVFormatReaderHostHelpers.metadataItem(identifier: .commonIdentifierSubject, stringValue: subjectParts.joined(separator: " | ")))
                }

                var descParts: [String] = []
                if let firstVideo = videoTracks.first,
                   firstVideo.width > 0,
                   firstVideo.height > 0 {
                    descParts.append("\(firstVideo.width)x\(firstVideo.height)")
                }
                descParts.append("\(exposedTracks.count) track(s)")
                let duration = durationSeconds ?? 0
                if duration > 0 {
                    descParts.append(String(format: "%.3fs", duration))
                }
                let audioTitles = audioTracks.compactMap { $0.metadata.title }
                if !audioTitles.isEmpty {
                    descParts.append("Audio tracks: \(audioTitles.joined(separator: ", "))")
                }
                if !descParts.isEmpty {
                    metadata.append(MKVFormatReaderHostHelpers.metadataItem(identifier: .commonIdentifierDescription, stringValue: descParts.joined(separator: ", ")))
                }
                let finalMetadata = metadata
                await completion.onMain(finalMetadata, nil)
            } catch {
                let mapped = mapIndexingError(error)
                MKVIndexingLog.indexing.error(
                    "loadMetadata failed error=\(String(describing: mapped), privacy: .public)"
                )
                await completion.onMain(nil, mapped)
            }
        }
    }
}
