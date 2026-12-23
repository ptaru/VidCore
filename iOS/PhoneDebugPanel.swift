import SwiftUI
import UIKit
import VidCoreEngine

extension PlayerDebugSnapshot {
    @MainActor
    init(session: PhoneSession) {
        let player = session.player
        let airPlayActive = session.airPlay.isActive
        self.init(
            player: player,
            airPlay: session.airPlay.debugMetrics,
            currentTime: airPlayActive ? session.airPlay.currentTime : player.currentTime
        )
    }
}

/// On-picture diagnostics in `DebugSection.allCases` order; AirPlay hidden unless streaming.
struct PhoneDebugOverlay: View {
    let player: MediaPlayer
    let sections: [DebugSection]
    var airPlayController: PhoneAirPlayController?
    var airPlay: AirPlayDebugMetrics?
    var currentTime: Double?
    var topInset: CGFloat = PlayerControlsMetrics.topOverlayInset

    @MainActor
    init(session: PhoneSession, sections: Set<DebugSection>, topInset: CGFloat = PlayerControlsMetrics.topOverlayInset) {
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
        topInset: CGFloat = PlayerControlsMetrics.topOverlayInset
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

struct PhoneDebugPanel: View {
    let session: PhoneSession
    /// Called when the panel leaves the screen, whether by Done or an interactive dismissal.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    init(session: PhoneSession, onClose: (() -> Void)? = nil) {
        self.session = session
        self.onClose = onClose
    }

    var body: some View {
        let player = session.player
        let airPlay = session.airPlay
        let airPlayActive = airPlay.isActive
        let sections = PlayerDebugReport.sections(airPlayActive: airPlayActive)
        let metrics = airPlay.debugMetrics
        let frame = player.currentFrame ?? player.renderer?.thumbnailFrame
        let displayedTime = airPlayActive ? airPlay.currentTime : player.currentTime
        let report = PlayerDebugReport.reportText(
            for: sections, snapshot: PlayerDebugSnapshot(session: session))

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
                            let snapshot = PlayerDebugSnapshot(
                                player: player,
                                airPlay: airPlay.debugMetrics,
                                currentTime: airPlay.isActive ? airPlay.currentTime : player.currentTime
                            )
                            UIPasteboard.general.string = PlayerDebugReport.reportText(
                                for: section, snapshot: snapshot)
                        },
                        sections: sections,
                        isVideoOverlay: false,
                        airPlay: metrics
                    )
                } else {
                    PlayerDebugNoFrameView()
                        .foregroundStyle(.white)
                }
            }
            .navigationTitle(PlayerDebugReport.panelTitle(for: player.sourceURL))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    CopyButton(copiedTitle: "Copied All") {
                        PlayerDebugReport.reportText(
                            for: sections, snapshot: PlayerDebugSnapshot(session: session))
                    }

                    ShareLink(item: report) {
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
}
