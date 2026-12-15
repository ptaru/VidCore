import SwiftUI
import UIKit
import VidCoreEngine

/// Non-interactive on-picture diagnostics for the phone player, in `DebugSection.allCases`
/// order; AirPlay is hidden unless its session is streaming.
struct PhoneDebugOverlay: View {
    let player: MediaPlayer
    let sections: [DebugSection]
    var airPlayController: PhoneAirPlayController?
    var airPlay: AirPlayDebugMetrics?
    var currentTime: Double?
    var topInset: CGFloat = 54

    @MainActor
    init(session: PhoneSession, sections: Set<DebugSection>, topInset: CGFloat = 54) {
        player = session.player
        self.sections = DebugSection.allCases.filter { sections.contains($0) }
        airPlayController = session.airPlay
        airPlay = nil
        currentTime = nil
        self.topInset = topInset
    }

    init(
        player: MediaPlayer,
        sections: [DebugSection],
        currentTime: Double? = nil,
        airPlay: AirPlayDebugMetrics? = nil,
        topInset: CGFloat = 54
    ) {
        self.player = player
        self.sections = sections
        airPlayController = nil
        self.airPlay = airPlay
        self.currentTime = currentTime
        self.topInset = topInset
    }

    private var visibleSections: [DebugSection] {
        sections.filter { section in
            guard section == .airPlay, let airPlayController else { return true }
            return airPlayController.isActive
        }
    }

    private var resolvedCurrentTime: Double {
        if let currentTime { return currentTime }
        if let airPlayController, airPlayController.isActive {
            return airPlayController.currentTime
        }
        return player.currentTime
    }

    var body: some View {
        let sections = visibleSections
        if !sections.isEmpty, let frame = player.currentFrame ?? player.renderer?.thumbnailFrame {
            VidPlayerDebugOverlay(
                frame: frame,
                videoInfo: player.videoInfo,
                debugStats: player.debugStats,
                selectedAudioTrackIndex: player.selectedAudioTrackIndex,
                selectedSubtitleTrackIndex: player.selectedSubtitleTrackIndex,
                playbackRate: player.playbackRate,
                currentTime: resolvedCurrentTime,
                sections: sections,
                isVideoOverlay: true,
                videoOverlayTopInset: topInset,
                airPlay: airPlayController?.debugMetrics ?? airPlay
            )
        }
    }
}

/// The Mac Debug Info panel on the phone.
struct PhoneDebugPanel: View {
    let session: PhoneSession
    /// Called when the panel leaves the screen, whether by Done or an interactive dismissal.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var copiedAll = false
    @State private var shareItem: PhoneDebugShareItem?

    init(session: PhoneSession, onClose: (() -> Void)? = nil) {
        self.session = session
        self.onClose = onClose
    }

    /// Names the file so debug reports from several files can be told apart.
    static func title(for url: URL?) -> String {
        guard let url else { return "Statistics" }
        return "Statistics — \(url.lastPathComponent)"
    }

    var body: some View {
        let player = session.player
        let airPlay = session.airPlay
        let airPlayActive = airPlay.isActive
        let sections = PhoneDebugReport.sections(airPlayActive: airPlayActive)
        let metrics = airPlay.debugMetrics
        let frame = player.currentFrame ?? player.renderer?.thumbnailFrame
        let displayedTime = airPlayActive ? airPlay.currentTime : player.currentTime

        NavigationStack {
            ZStack {
                Color(white: 0.07).ignoresSafeArea()
                if let frame {
                    VidPlayerDebugOverlay(
                        frame: frame,
                        videoInfo: player.videoInfo,
                        debugStats: player.debugStats,
                        selectedAudioTrackIndex: player.selectedAudioTrackIndex,
                        selectedSubtitleTrackIndex: player.selectedSubtitleTrackIndex,
                        playbackRate: player.playbackRate,
                        currentTime: displayedTime,
                        onCopySection: { section in
                            let snapshot = PhoneDebugSnapshot(
                                player: player,
                                airPlay: airPlay.debugMetrics,
                                currentTime: airPlay.isActive ? airPlay.currentTime : player.currentTime
                            )
                            UIPasteboard.general.string = PhoneDebugReport.reportText(
                                for: section, snapshot: snapshot)
                        },
                        sections: sections,
                        isVideoOverlay: false,
                        airPlay: metrics
                    )
                } else {
                    Text("No frame")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .navigationTitle(Self.title(for: player.sourceURL))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        copyAll(sections: sections)
                    } label: {
                        Image(systemName: copiedAll ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel(copiedAll ? "Copied All" : "Copy All")

                    Button {
                        shareAll(sections: sections)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .tint(.accentColor)
            .preferredColorScheme(.dark)
            .onAppear {
                session.player.isDebugOverlayVisible = true
            }
            .task {
                await refreshDebugStats()
            }
        }
        .onDisappear { onClose?() }
        .sheet(item: $shareItem) { item in
            PhoneDebugActivityView(text: item.text)
        }
    }

    @MainActor
    private func refreshDebugStats() async {
        let player = session.player
        player.isDebugOverlayVisible = true
        await player.refreshDebugStats()
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            await player.refreshDebugStats()
        }
    }

    private func copyAll(sections: [DebugSection]) {
        let snapshot = PhoneDebugSnapshot(session: session)
        UIPasteboard.general.string = PhoneDebugReport.reportText(for: sections, snapshot: snapshot)
        copiedAll = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            if copiedAll { copiedAll = false }
        }
    }

    private func shareAll(sections: [DebugSection]) {
        let snapshot = PhoneDebugSnapshot(session: session)
        shareItem = PhoneDebugShareItem(
            text: PhoneDebugReport.reportText(for: sections, snapshot: snapshot))
    }
}

private struct PhoneDebugShareItem: Identifiable {
    let id = UUID()
    let text: String
}

private struct PhoneDebugActivityView: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
