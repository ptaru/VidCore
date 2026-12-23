import AppKit
import AVFoundation
import Foundation
import MediaToolbox
import MediaCore
import VideoToolbox
import QuickLookThumbnailing
import QuickLookUI
import UniformTypeIdentifiers

struct FileAssociationFormat: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let extensions: [String]
    let additionalUTIs: [String]

    var extensionsSummary: String {
        extensions.map { ".\($0)" }.joined(separator: ", ")
    }

    func primaryContentTypes() -> [UTType] {
        extensions.compactMap { UTType(filenameExtension: $0) }
    }

    func resolvedContentTypes() -> [UTType] {
        var seen: Set<String> = []
        var result: [UTType] = []
        for type in primaryContentTypes() {
            if seen.insert(type.identifier).inserted {
                result.append(type)
            }
        }
        for identifier in additionalUTIs {
            if let type = UTType(identifier), seen.insert(type.identifier).inserted {
                result.append(type)
            }
        }
        return result
    }

    static let videoFormats: [FileAssociationFormat] = [
        FileAssociationFormat(
            id: "mkv",
            name: "Matroska Video",
            extensions: ["mkv"],
            additionalUTIs: ["org.matroska.mkv", "uk.tarun.vidcore.mkv"]
        ),
        FileAssociationFormat(
            id: "webm",
            name: "WebM Video",
            extensions: ["webm"],
            additionalUTIs: ["org.webmproject.webm", "com.google.webm", "uk.tarun.vidcore.webm"]
        ),
        FileAssociationFormat(
            id: "mp4",
            name: "MPEG-4 Video",
            extensions: ["mp4"],
            additionalUTIs: ["public.mpeg-4"]
        ),
        FileAssociationFormat(
            id: "mov",
            name: "QuickTime Movie",
            extensions: ["mov"],
            additionalUTIs: ["com.apple.quicktime-movie"]
        ),
        FileAssociationFormat(
            id: "m4v",
            name: "M4V Video",
            extensions: ["m4v"],
            additionalUTIs: ["com.apple.m4v-video"]
        ),
        FileAssociationFormat(
            id: "avi",
            name: "AVI Video",
            extensions: ["avi"],
            additionalUTIs: ["public.avi"]
        ),
        FileAssociationFormat(
            id: "ts",
            name: "MPEG-2 Transport Stream",
            extensions: ["ts", "m2ts", "mts"],
            additionalUTIs: ["public.mpeg-2-transport-stream", "uk.tarun.vidcore.m2ts"]
        ),
        FileAssociationFormat(
            id: "mpg",
            name: "MPEG Video",
            extensions: ["mpg", "mpeg", "vob"],
            additionalUTIs: ["public.mpeg", "public.mpeg-2-video", "uk.tarun.vidcore.vob"]
        ),
        FileAssociationFormat(
            id: "wmv",
            name: "Windows Media Video",
            extensions: ["wmv"],
            additionalUTIs: ["com.microsoft.windows-media-wmv"]
        ),
        FileAssociationFormat(
            id: "flv",
            name: "Flash Video",
            extensions: ["flv"],
            additionalUTIs: ["com.adobe.flash.video"]
        ),
        FileAssociationFormat(
            id: "ogv",
            name: "Ogg Video",
            extensions: ["ogv"],
            additionalUTIs: ["org.xiph.ogv"]
        ),
        FileAssociationFormat(
            id: "mxf",
            name: "MXF Media",
            extensions: ["mxf"],
            additionalUTIs: ["org.smpte.mxf"]
        ),
    ]

    /// Ogg and Opus share a row because macOS can give their extensions the same type.
    static let audioFormats: [FileAssociationFormat] = [
        FileAssociationFormat(
            id: "mp3",
            name: "MP3 Audio",
            extensions: ["mp3"],
            additionalUTIs: ["public.mp3"]
        ),
        FileAssociationFormat(
            id: "m4a",
            name: "MPEG-4 Audio",
            extensions: ["m4a"],
            additionalUTIs: ["com.apple.m4a-audio"]
        ),
        FileAssociationFormat(
            id: "aac",
            name: "AAC Audio",
            extensions: ["aac"],
            additionalUTIs: ["public.aac-audio"]
        ),
        FileAssociationFormat(
            id: "flac",
            name: "FLAC Audio",
            extensions: ["flac"],
            additionalUTIs: ["org.xiph.flac"]
        ),
        FileAssociationFormat(
            id: "wav",
            name: "Waveform Audio",
            extensions: ["wav"],
            additionalUTIs: ["com.microsoft.waveform-audio"]
        ),
        FileAssociationFormat(
            id: "aiff",
            name: "AIFF Audio",
            extensions: ["aiff", "aif", "aifc"],
            additionalUTIs: ["public.aiff-audio", "public.aifc-audio"]
        ),
        FileAssociationFormat(
            id: "ogg",
            name: "Ogg and Opus Audio",
            extensions: ["ogg", "oga", "opus"],
            additionalUTIs: ["org.xiph.ogg-audio", "org.xiph.opus"]
        ),
        FileAssociationFormat(
            id: "mka",
            name: "Matroska and WebM Audio",
            extensions: ["mka", "weba"],
            additionalUTIs: ["org.matroska.mka", "uk.tarun.vidcore.weba"]
        ),
        FileAssociationFormat(
            id: "caf",
            name: "Core Audio Format",
            extensions: ["caf"],
            additionalUTIs: ["com.apple.coreaudio-format"]
        ),
        FileAssociationFormat(
            id: "wma",
            name: "Windows Media Audio",
            extensions: ["wma"],
            additionalUTIs: ["com.microsoft.windows-media-wma"]
        ),
        FileAssociationFormat(
            id: "ac3",
            name: "Dolby Digital Audio",
            extensions: ["ac3", "eac3", "ec3"],
            additionalUTIs: ["public.ac3-audio", "public.enhanced-ac3-audio"]
        ),
        FileAssociationFormat(
            id: "truehd",
            name: "Dolby TrueHD and MLP Audio",
            extensions: ["thd", "truehd", "mlp"],
            additionalUTIs: ["uk.tarun.vidcore.truehd", "uk.tarun.vidcore.mlp"]
        ),
        FileAssociationFormat(
            id: "dts",
            name: "DTS Audio",
            extensions: ["dts"],
            additionalUTIs: ["uk.tarun.vidcore.dts"]
        ),
    ]
}

struct FileAssociationStatus: Sendable, Equatable {
    let isDefault: Bool
    let currentAppName: String?
    let currentAppURL: URL?
}

enum MediaExtensionStatus: Sendable, Equatable {
    case checking
    case enabled
    case enabledFromOtherCopy(path: String)
    case disabled
    case conflict
    case handledByOther(appName: String, extensionName: String)
    case notActive
    case requiresMacOS15
    case notBundled
}

enum QuickLookExtensionStatus: Sendable, Equatable {
    case checking
    case enabled
    case disabled
    case notBundled
}

enum SpotlightImporterStatus: Sendable, Equatable {
    case checking
    /// Importer handled probe.
    case enabled
    /// Importer missed probe: off, mds not restarted (both need restart) or Spotlight busy; off skips file.
    case notDetected
    case notBundled
}

enum SystemIntegration {
    static let readerExtensionRelativePath = "Contents/Extensions/Reader.appex"
    static let quickLookPreviewRelativePath = "Contents/PlugIns/VidCoreQuickLook.appex"
    static let quickLookThumbnailRelativePath = "Contents/PlugIns/VidCoreThumbnail.appex"
    static let spotlightImporterRelativePath = "Contents/Library/Spotlight/VidCoreSpotlight.mdimporter"
    private static let readerExtensionID = "uk.tarun.vidcore.reader"

    @concurrent
    static func allAssociationStatuses() async -> [String: FileAssociationStatus] {
        var result: [String: FileAssociationStatus] = [:]
        for format in FileAssociationFormat.videoFormats + FileAssociationFormat.audioFormats {
            result[format.id] = associationStatus(for: format)
        }
        return result
    }

    static func associationStatus(for format: FileAssociationFormat) -> FileAssociationStatus {
        let primaryTypes = format.primaryContentTypes()
        guard !primaryTypes.isEmpty else {
            return FileAssociationStatus(isDefault: false, currentAppName: nil, currentAppURL: nil)
        }

        let appURLs = primaryTypes.compactMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
        guard !appURLs.isEmpty else {
            return FileAssociationStatus(isDefault: false, currentAppName: nil, currentAppURL: nil)
        }

        let allVidCore = appURLs.count == primaryTypes.count && appURLs.allSatisfy(isSelfAppURL)
        let firstOther = appURLs.first { !isSelfAppURL($0) } ?? appURLs.first
        let displayName = firstOther.map { appDisplayName(at: $0) }
        return FileAssociationStatus(
            isDefault: allVidCore,
            currentAppName: displayName,
            currentAppURL: firstOther
        )
    }

    static func setDefault(for format: FileAssociationFormat) async throws {
        let appURL = Bundle.main.bundleURL
        let types = format.resolvedContentTypes()
        for type in types {
            try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: type)
        }
    }

    static func isExtensionBundled(relativePath: String) -> Bool {
        let url = Bundle.main.bundleURL.appendingPathComponent(relativePath)
        return FileManager.default.fileExists(atPath: url.path)
    }

    @concurrent
    static func probeQuickLookThumbnailStatus() async -> QuickLookExtensionStatus {
        guard isExtensionBundled(relativePath: quickLookThumbnailRelativePath) else {
            return .notBundled
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidcore-ql-thumb-probe-\(UUID().uuidString).vidcoreqlprobe")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            try Data([0]).write(to: tempURL, options: .atomic)
            let request = QLThumbnailGenerator.Request(
                fileAt: tempURL,
                size: CGSize(width: 4, height: 4),
                scale: 1,
                representationTypes: .thumbnail
            )
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            return representation.type == .thumbnail ? .enabled : .disabled
        } catch {
            return .disabled
        }
    }

    @MainActor
    static func probeQuickLookPreviewStatus() async -> QuickLookExtensionStatus {
        guard isExtensionBundled(relativePath: quickLookPreviewRelativePath) else {
            return .notBundled
        }

        let token = "vidcore-ql-preview-probe-\(UUID().uuidString)"
        guard let tempURL = await writePreviewProbeFile(token: token) else {
            return .disabled
        }
        guard !Task.isCancelled else {
            await removeFile(at: tempURL)
            return .disabled
        }

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1, height: 1),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.isReleasedWhenClosed = false

        guard let previewView = QLPreviewView(frame: NSRect(x: 0, y: 0, width: 1, height: 1), style: .compact) else {
            await removeFile(at: tempURL)
            return .disabled
        }
        window.contentView = previewView
        window.orderBack(nil)

        let waiter = PreviewProbeWaiter()
        let received = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                waiter.start(
                    token: token,
                    previewView: previewView,
                    fileURL: tempURL,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { @MainActor in
                waiter.cancel()
            }
        }

        previewView.previewItem = nil
        previewView.close()
        window.orderOut(nil)
        await removeFile(at: tempURL)
        return received ? .enabled : .disabled
    }

    /// Writes random-token probe where Spotlight indexes (not Caches) and waits for title echo.
    @MainActor
    static func probeSpotlightImporterStatus() async -> SpotlightImporterStatus {
        guard isExtensionBundled(relativePath: spotlightImporterRelativePath) else {
            return .notBundled
        }
        let token = "vidcore-spotlight-probe-\(UUID().uuidString)"
        guard let fileURL = await writeSpotlightProbeFile(token: token) else {
            return .notDetected
        }
        let waiter = SpotlightProbeWaiter()
        let status = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<SpotlightImporterStatus, Never>) in
                waiter.start(token: token, fileURL: fileURL, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in
                waiter.cancel()
            }
        }
        await removeFile(at: fileURL)
        return status
    }

    @concurrent
    private static func writeSpotlightProbeFile(token: String) async -> URL? {
        let fileManager = FileManager.default
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let folder = support.appendingPathComponent("SpotlightProbe", isDirectory: true)
        // Clear files left by an interrupted probe, but not those of a probe still running.
        let stale = Date().addingTimeInterval(-60)
        let leftovers = (try? fileManager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for url in leftovers {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if (modified ?? .distantPast) < stale { try? fileManager.removeItem(at: url) }
        }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let fileURL = folder.appendingPathComponent("\(token).vidcorespotlightprobe")
            try Data(token.utf8).write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            return nil
        }
    }

    @concurrent
    private static func writePreviewProbeFile(token: String) async -> URL? {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(token).vidcoreqlprobe")
        do {
            try Data([0]).write(to: tempURL, options: .atomic)
            return tempURL
        } catch {
            return nil
        }
    }

    @concurrent
    private static func removeFile(at url: URL) async {
        try? FileManager.default.removeItem(at: url)
    }

    @concurrent
    static func probeVideoDecoderStatus() async -> MediaExtensionStatus {
        guard isExtensionBundled(relativePath: "Contents/Extensions/VideoDecoder.appex") else {
            return .notBundled
        }
        guard #available(macOS 15, *) else { return .requiresMacOS15 }
        // Only VidCore claims VC08, so it identifies this decoder unambiguously.
        VTRegisterProfessionalVideoWorkflowVideoDecoders()
        var format: CMFormatDescription?
        guard let subtype = "VC08".fourCharCode,
              CMVideoFormatDescriptionCreate(allocator: nil, codecType: subtype, width: 16, height: 16,
                                             extensions: nil, formatDescriptionOut: &format) == noErr,
              let format else { return .notActive }
        var properties: CFDictionary?
        // VideoToolbox can throw on an incomplete extension record; the shim turns that into an error.
        switch VCCopyVideoDecoderExtensionProperties(format, &properties) {
        case kVTExtensionDisabledErr: return .disabled
        case kVTExtensionConflictErr: return .conflict
        case noErr: break
        default: return .notActive
        }
        let values = properties as NSDictionary?
        guard let id = values?[VTExtensionPropertiesKey.extensionIdentifier.rawValue] as? String,
              let url = values?[VTExtensionPropertiesKey.containingBundleURL.rawValue] as? URL else {
            return .notActive
        }
        guard id == "uk.tarun.vidcore.videodecoder.software" else {
            return .handledByOther(
                appName: values?[VTExtensionPropertiesKey.containingBundleName.rawValue] as? String ?? url.lastPathComponent,
                extensionName: values?[VTExtensionPropertiesKey.extensionName.rawValue] as? String ?? id)
        }
        return url.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
            ? .enabled : .enabledFromOtherCopy(path: url.path)
    }

    /// Fresh local asset per exchange avoids cached metadata; second reader confirms writes.
    @available(macOS 15, *)
    @concurrent
    static func readerSettings(applying change: MCReaderCodecSettings? = nil) async throws -> MCReaderCodecSettings {
        MTRegisterProfessionalVideoWorkflowFormatReaders()
        if let change {
            _ = try await exchangeSettings(try JSONEncoder().encode(change))
        }
        let current = try await exchangeSettings(MCReaderCodecSettings.query)
        if let change, change.standardAV1 != current.standardAV1 || change.standardVP9 != current.standardVP9 {
            throw CocoaError(.fileWriteUnknown)
        }
        return current
    }

    @available(macOS 15, *)
    private static func exchangeSettings(_ request: Data) async throws -> MCReaderCodecSettings {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("VidCore-\(UUID()).vcconfig")
        try request.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        let asset = AVURLAsset(url: file)
        let metadata = try await asset.load(.commonMetadata)
        guard let props = asset.mediaExtensionProperties, classify(props) == .enabled,
              let item = metadata.first(where: { $0.identifier == .commonIdentifierTitle }),
              let title = try await item.load(.stringValue),
              title.utf8.count <= MCReaderCodecSettings.maxBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(MCReaderCodecSettings.self, from: Data(title.utf8))
    }

    @concurrent
    static func probeReaderStatus() async -> MediaExtensionStatus {
        guard isExtensionBundled(relativePath: readerExtensionRelativePath) else {
            return .notBundled
        }
        guard #available(macOS 15.0, *) else {
            return .requiresMacOS15
        }

        MTRegisterProfessionalVideoWorkflowFormatReaders()

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidcore-me-probe-\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            try minimalMatroskaProbeData().write(to: tempURL, options: .atomic)
        } catch {
            return .notActive
        }

        let asset = AVURLAsset(url: tempURL)
        do {
            _ = try await asset.load(.duration)
            if let props = asset.mediaExtensionProperties {
                return classify(props)
            }
            return .notActive
        } catch {
            if let props = asset.mediaExtensionProperties {
                return classify(props)
            }
            if let avError = error as? AVError {
                if avError.code == .mediaExtensionDisabled {
                    return .disabled
                }
                if avError.code == .mediaExtensionConflict {
                    return .conflict
                }
            }
            if error.localizedDescription.localizedCaseInsensitiveContains("Media Extension Disabled") {
                return .disabled
            }
            return .notActive
        }
    }

    @MainActor
    static func openExtensionsSettings() {
        let candidates: [String]
        if #available(macOS 15.0, *) {
            candidates = [
                "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
                "x-apple.systempreferences:com.apple.ExtensionsPreferences",
                "x-apple.systempreferences:",
            ]
        } else {
            candidates = [
                "x-apple.systempreferences:com.apple.ExtensionsPreferences",
                "x-apple.systempreferences:",
            ]
        }

        for urlString in candidates {
            if let url = URL(string: urlString), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    @available(macOS 15.0, *)
    private static func classify(_ props: AVMediaExtensionProperties) -> MediaExtensionStatus {
        if props.extensionIdentifier == readerExtensionID {
            if props.containingBundleURL.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL {
                return .enabled
            }
            return .enabledFromOtherCopy(path: props.containingBundleURL.path)
        }
        return .handledByOther(appName: props.containingBundleName, extensionName: props.extensionName)
    }

    private static func isSelfAppURL(_ url: URL) -> Bool {
        if url.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL {
            return true
        }
        if let mainID = Bundle.main.bundleIdentifier,
           let targetID = Bundle(url: url)?.bundleIdentifier {
            return mainID == targetID
        }
        return false
    }

    private static func appDisplayName(at url: URL) -> String {
        let name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") {
            return String(name.dropLast(4))
        }
        return name
    }

    /// Minimal Matroska EBML header + Segment (Info + Tracks) so AVFoundation routes probe to active reader.
    private static func minimalMatroskaProbeData() -> Data {
        func ebmlElement(_ id: [UInt8], payload: Data) -> Data {
            var out = Data(id)
            let count = payload.count
            if count < 127 {
                out.append(UInt8(0x80 | count))
            } else {
                out.append(UInt8(0x40 | ((count >> 8) & 0x3F)))
                out.append(UInt8(count & 0xFF))
            }
            out.append(payload)
            return out
        }

        let headerPayload = Data([
            0x42, 0x86, 0x81, 0x01, // EBMLVersion = 1
            0x42, 0xF7, 0x81, 0x01, // EBMLReadVersion = 1
            0x42, 0xF2, 0x81, 0x04, // EBMLMaxIDLength = 4
            0x42, 0xF3, 0x81, 0x08, // EBMLMaxSizeLength = 8
            0x42, 0x82, 0x88,       // DocType = "matroska"
            0x6D, 0x61, 0x74, 0x72, 0x6F, 0x73, 0x6B, 0x61,
            0x42, 0x87, 0x81, 0x04, // DocTypeVersion = 4
            0x42, 0x85, 0x81, 0x02, // DocTypeReadVersion = 2
        ])
        let ebmlHeader = ebmlElement([0x1A, 0x45, 0xDF, 0xA3], payload: headerPayload)

        let infoPayload = Data([
            0x2A, 0xD7, 0xB1, 0x84, 0x00, 0x0F, 0x42, 0x40, // TimecodeScale = 1_000_000
            0x44, 0x89, 0x84, 0x44, 0x7A, 0x00, 0x00,       // Duration = 1000.0
        ])
        let info = ebmlElement([0x15, 0x49, 0xA9, 0x66], payload: infoPayload)

        let videoPayload = Data([
            0xB0, 0x81, 0x10, // PixelWidth = 16
            0xBA, 0x81, 0x10, // PixelHeight = 16
        ])
        let video = ebmlElement([0xE0], payload: videoPayload)

        var trackEntryPayload = Data([
            0xD7, 0x81, 0x01,       // TrackNumber = 1
            0x73, 0xC5, 0x81, 0x01, // TrackUID = 1
            0x83, 0x81, 0x01,       // TrackType = 1 (video)
        ])
        trackEntryPayload.append(ebmlElement([0x86], payload: Data("V_MPEG4/ISO/AVC".utf8)))
        trackEntryPayload.append(video)

        let trackEntry = ebmlElement([0xAE], payload: trackEntryPayload)
        let tracks = ebmlElement([0x16, 0x54, 0xAE, 0x6B], payload: trackEntry)

        var segmentPayload = Data()
        segmentPayload.append(info)
        segmentPayload.append(tracks)
        let segment = ebmlElement([0x18, 0x53, 0x80, 0x67], payload: segmentPayload)

        var fileData = Data()
        fileData.append(ebmlHeader)
        fileData.append(segment)
        return fileData
    }
}

@MainActor
private final class PreviewProbeWaiter {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var observer: NSObjectProtocol?
    private var timeoutTask: Task<Void, Never>?

    func start(
        token: String,
        previewView: QLPreviewView,
        fileURL: URL,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        self.continuation = continuation
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("uk.tarun.vidcore.ql-preview-probe"),
            object: token,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.complete(true)
            }
        }

        previewView.previewItem = fileURL as NSURL

        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.complete(false)
        }
    }

    func cancel() {
        complete(false)
    }

    private func complete(_ result: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
            self.observer = nil
        }
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(returning: result)
    }
}

/// Main-actor only: NSMetadataQuery delivers its notifications on the main run loop.
@MainActor
private final class SpotlightProbeWaiter {
    private var continuation: CheckedContinuation<SpotlightImporterStatus, Never>?
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var timeoutTask: Task<Void, Never>?
    private var token = ""

    func start(token: String, fileURL: URL, continuation: CheckedContinuation<SpotlightImporterStatus, Never>) {
        self.continuation = continuation
        self.token = token
        let query = NSMetadataQuery()
        query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemFSNameKey, fileURL.lastPathComponent)
        query.searchScopes = [fileURL.deletingLastPathComponent()]
        self.query = query
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.check()
                }
            })
        }
        // Indexing took about 2 s in testing; the importer runs just after.
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self else { return }
            self.complete(.notDetected)
        }
        if !query.start() { complete(.notDetected) }
    }

    func cancel() {
        complete(.notDetected)
    }

    private func check() {
        guard let query else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }
        for index in 0..<query.resultCount {
            guard let item = query.result(at: index) as? NSMetadataItem else { continue }
            if item.value(forAttribute: kMDItemTitle as String) as? String == token {
                complete(.enabled)
                return
            }
        }
    }

    private func complete(_ status: SpotlightImporterStatus) {
        guard let continuation else { return }
        self.continuation = nil
        query?.stop()
        query = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(returning: status)
    }
}
