import AppKit
import SwiftUI
import MediaCore

struct SystemSettingsView: View {
    @State private var statuses: [String: FileAssociationStatus] = [:]
    @State private var videoDecoderStatus: MediaExtensionStatus = .checking
    @State private var readerStatus: MediaExtensionStatus = .checking
    @State private var qlPreviewStatus: QuickLookExtensionStatus = .checking
    @State private var qlThumbnailStatus: QuickLookExtensionStatus = .checking
    @State private var spotlightStatus: SpotlightImporterStatus = .checking
    @State private var associationError: (kind: AssociationKind, message: String)?
    @State private var isUpdatingAssociations = false
    @State private var refreshTask: Task<Void, Never>?

    private enum AssociationKind: String {
        case video = "Video File Associations"
        case music = "Music File Associations"

        var formats: [FileAssociationFormat] {
            switch self {
            case .video: FileAssociationFormat.videoFormats
            case .music: FileAssociationFormat.audioFormats
            }
        }
    }

    private var extensionsFooter: String {
        if #available(macOS 15.0, *) {
            return "Enable extensions in System Settings → General → Login Items & Extensions (under Media Extensions, Quick Look and Spotlight). Spotlight changes, including installing or updating VidCore, take effect after you log out and back in."
        }
        return "Enable Quick Look extensions in System Settings → Privacy & Security → Extensions → Quick Look. The MKV & WebM media extensions require macOS 15 or later."
    }

    var body: some View {
        Form {
            Section {
                extensionRow(
                    title: "MKV & WebM Format Reader",
                    subtitle: "For QuickTime Player, Final Cut Pro and other apps.",
                    statusView: mediaExtensionStatusView(readerStatus)
                )
                extensionRow(
                    title: "VidCore Video Decoder",
                    subtitle: "Software decoding for AV1, VP8 and VP9 in other apps.",
                    statusView: mediaExtensionStatusView(videoDecoderStatus)
                )
                extensionRow(
                    title: "Quick Look Preview",
                    subtitle: "Play and scrub in Finder with Space.",
                    statusView: quickLookStatusView(qlPreviewStatus)
                )
                extensionRow(
                    title: "Quick Look Thumbnails",
                    subtitle: "Video thumbnails in Finder.",
                    statusView: quickLookStatusView(qlThumbnailStatus)
                )
                extensionRow(
                    title: "Spotlight Metadata",
                    subtitle: "Search MKV, WebM and other videos by HDR, frame rate, tracks and more.",
                    statusView: spotlightStatusView
                )
                HStack {
                    Button("Open System Settings…") {
                        SystemIntegration.openExtensionsSettings()
                    }
                    Spacer()
                    Button("Refresh Status") {
                        scheduleRefresh(showSpinners: true)
                    }
                }
            } header: {
                Text("System Extensions")
            } footer: {
                Text(extensionsFooter)
                    .foregroundStyle(.secondary)
            }

            if #available(macOS 15, *), readerStatus == .enabled {
                ReaderCodecSettingsSection()
            }

            associationSection(.video)
            associationSection(.music)
        }
        .task {
            async let associations: Void = refreshAssociations()
            async let extensions: Void = refreshExtensions(showSpinners: true)
            _ = await (associations, extensions)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            scheduleRefresh(showSpinners: false)
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
        }
    }

    private func associationSection(_ kind: AssociationKind) -> some View {
        Section(kind.rawValue) {
            HStack {
                Spacer()
                Button("Refresh") {
                    Task { await refreshAssociations() }
                }
                .disabled(isUpdatingAssociations)
                Button("Set All as Default") {
                    setAllAsDefault(kind)
                }
                .disabled(kind.formats.allSatisfy { statuses[$0.id]?.isDefault == true } || isUpdatingAssociations)
            }

            ForEach(kind.formats) { format in
                let status = statuses[format.id]
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(format.name)
                        Text(format.extensionsSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if status?.isDefault == true {
                        Label("Default", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                    } else {
                        if let appName = status?.currentAppName {
                            Text(appName)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Button("Set Default") {
                            setAsDefault(format, kind: kind)
                        }
                        .disabled(isUpdatingAssociations)
                    }
                }
            }

            if let associationError, associationError.kind == kind {
                Text(associationError.message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func extensionRow<Status: View>(title: String, subtitle: String, statusView: Status) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusView
        }
    }

    @ViewBuilder
    private func mediaExtensionStatusView(_ status: MediaExtensionStatus) -> some View {
        switch status {
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .enabled:
            Label("Enabled", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
        case .enabledFromOtherCopy(let path):
            Label("Enabled (Another Copy)", systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .help("Active extension is loaded from \(path)")
        case .disabled:
            Label("Disabled", systemImage: "xmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        case .conflict:
            Label("Conflict", systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        case .handledByOther(let appName, let extensionName):
            Text("Handled by \(appName)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .help("Active Media Extension: \(extensionName)")
        case .notActive:
            Text("Not Active")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .requiresMacOS15:
            Text("Requires macOS 15")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .notBundled:
            Text("Not Bundled")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func quickLookStatusView(_ status: QuickLookExtensionStatus) -> some View {
        switch status {
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .enabled:
            Label("Enabled", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
        case .disabled:
            Label("Disabled", systemImage: "xmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        case .notBundled:
            Text("Not Bundled")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var spotlightStatusView: some View {
        switch spotlightStatus {
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .enabled:
            Label("Enabled", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
        case .notDetected:
            Label("Not Detected", systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .help("Check that it is enabled in System Settings. Indexing may take time.")
        case .notBundled:
            Text("Not Bundled")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func scheduleRefresh(showSpinners: Bool) {
        refreshTask?.cancel()
        refreshTask = Task {
            async let associations: Void = refreshAssociations()
            async let extensions: Void = refreshExtensions(showSpinners: showSpinners)
            _ = await (associations, extensions)
        }
    }

    private func refreshAssociations() async {
        let next = await SystemIntegration.allAssociationStatuses()
        guard !Task.isCancelled else { return }
        statuses = next
    }

    private enum ExtensionProbeResult: Sendable {
        case videoDecoder(MediaExtensionStatus)
        case reader(MediaExtensionStatus)
        case thumbnail(QuickLookExtensionStatus)
        case preview(QuickLookExtensionStatus)
        case spotlight(SpotlightImporterStatus)
    }

    /// Each row updates as its own probe finishes; the Spotlight probe can wait for indexing.
    private func refreshExtensions(showSpinners: Bool) async {
        if showSpinners {
            videoDecoderStatus = .checking
            readerStatus = .checking
            qlThumbnailStatus = .checking
            qlPreviewStatus = .checking
            spotlightStatus = .checking
        }
        await withTaskGroup(of: ExtensionProbeResult.self) { group in
            group.addTask { .videoDecoder(await SystemIntegration.probeVideoDecoderStatus()) }
            group.addTask { .reader(await SystemIntegration.probeReaderStatus()) }
            group.addTask { .thumbnail(await SystemIntegration.probeQuickLookThumbnailStatus()) }
            group.addTask { .preview(await SystemIntegration.probeQuickLookPreviewStatus()) }
            group.addTask { .spotlight(await SystemIntegration.probeSpotlightImporterStatus()) }
            for await result in group {
                guard !Task.isCancelled else { continue }
                switch result {
                case .videoDecoder(let status): videoDecoderStatus = status
                case .reader(let status): readerStatus = status
                case .thumbnail(let status): qlThumbnailStatus = status
                case .preview(let status): qlPreviewStatus = status
                case .spotlight(let status): spotlightStatus = status
                }
            }
        }
    }

    private func setAsDefault(_ format: FileAssociationFormat, kind: AssociationKind) {
        associationError = nil
        isUpdatingAssociations = true
        Task {
            do {
                try await SystemIntegration.setDefault(for: format)
            } catch {
                associationError = (kind, "Could not set VidCore as default for \(format.name): \(error.localizedDescription)")
            }
            await refreshAssociations()
            isUpdatingAssociations = false
        }
    }

    private func setAllAsDefault(_ kind: AssociationKind) {
        associationError = nil
        isUpdatingAssociations = true
        Task {
            var failed: [String] = []
            for format in kind.formats where statuses[format.id]?.isDefault != true {
                do {
                    try await SystemIntegration.setDefault(for: format)
                } catch {
                    failed.append(format.name)
                }
            }
            if !failed.isEmpty {
                associationError = (kind, "Could not update default app for: \(failed.joined(separator: ", ")).")
            }
            await refreshAssociations()
            isUpdatingAssociations = false
        }
    }
}

@available(macOS 15, *)
private struct ReaderCodecSettingsSection: View {
    @State private var settings: MCReaderCodecSettings?
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        Section {
            if let settings {
                softwareToggle("AV1", key: \.standardAV1, settings: settings)
                softwareToggle("VP9", key: \.standardVP9, settings: settings)
            }
            if failed {
                HStack {
                    Text("Couldn’t confirm the reader settings.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload") { Task { await refresh() } }
                        .disabled(saving)
                }
            }
        } header: {
            HStack {
                Text("Force Software Decoding")
                Spacer()
                // Reserve the spinner's space so quick saves don't shift the layout.
                ProgressView()
                    .controlSize(.mini)
                    .opacity(!failed && (settings == nil || saving) ? 1 : 0)
                    .accessibilityHidden(failed || (settings != nil && !saving))
            }
        } footer: {
            Text("Some apps can’t decode these formats in hardware. Force software decoding to open MKV and WebM there. Reopen files to apply.")
        }
        .task { await refresh() }
    }

    /// On forces the VidCore software decoder, i.e. the standard subtype is off.
    private func softwareToggle(_ name: String,
                                key: WritableKeyPath<MCReaderCodecSettings, Bool>,
                                settings: MCReaderCodecSettings) -> some View {
        Toggle(name, isOn: Binding(get: { !settings[keyPath: key] }, set: { isOn in
            let value = !isOn
            guard !saving, !failed, value != settings[keyPath: key] else { return }
            var next = settings
            next[keyPath: key] = value
            saving = true
            Task { await refresh(applying: next) }
        }))
        .disabled(saving || failed)
    }

    private func refresh(applying change: MCReaderCodecSettings? = nil) async {
        saving = true
        defer { saving = false }
        do {
            settings = try await SystemIntegration.readerSettings(applying: change)
            failed = false
        } catch {
            settings = nil
            failed = true
        }
    }
}
