import Foundation
import VidCoreEngine
import SwiftUI

// The shared disc controller and Now Playing commands use the same view-model
// surface on both platforms. The phone session owns the current document.
typealias PlayerViewModel = PhoneSession

extension PhoneSession {
    var url: URL { file ?? Bundle.main.bundleURL }
    var didCleanup: Bool { file == nil }
    var selectedPlaylistID: String? { player.decoder?.selectedPlaylistID }
    var currentTime: Double { airPlay.isActive ? airPlay.currentTime : player.currentTime }
    var duration: Double { player.duration }
    var videoInfo: VideoInfo? { player.videoInfo }
    var volume: Double {
        get { player.volume }
        set {
            let clamped = max(0, min(newValue, 1))
            player.volume = clamped
            airPlay.setVolume(clamped)
            Preferences.recordVolume(clamped)
        }
    }
    var volumeSlider: Double {
        get { VolumeCurve.slider(fromGain: player.volume) }
        set { volume = VolumeCurve.gain(fromSlider: newValue) }
    }
    func toggleMute() {
        let key = ObjectIdentifier(self)
        if player.volume > 0 {
            PhoneVolumeMemory.preMuteSlider[key] = volumeSlider
            volume = 0
        } else {
            let restore = PhoneVolumeMemory.preMuteSlider.removeValue(forKey: key) ?? 1.0
            volumeSlider = restore > 0 ? restore : 1.0
        }
    }
    var playbackState: PlaybackState { player.state }
    var playbackRate: Double {
        get { airPlay.isActive ? airPlay.playbackRate : player.playbackRate }
        set {
            player.playbackRate = newValue
            airPlay.setRate(newValue)
            publishPlayback()
        }
    }
    var isPlaying: Bool { airPlay.isActive ? airPlay.isPlaying : player.isPlayingOrResuming }
    var chapters: [MediaChapter] { player.chapters }
    var nextChapter: MediaChapter? { chapters.first { $0.startTime > currentTime + 0.05 } }
    var previousChapter: MediaChapter? { chapters.last { $0.startTime < currentTime - 2 } ?? chapters.first }
    func play(manually: Bool = false) {
        if airPlay.isActive {
            airPlay.play()
        } else if !playAfterScrub() {
            player.play()
        }
        publishPlayback()
    }
    func pause(manually: Bool = false) {
        if airPlay.isActive {
            airPlay.pause()
        } else {
            player.pause()
        }
        publishPlayback()
    }
    func togglePlayPause() {
        if airPlay.isActive {
            airPlay.togglePlayPause()
        } else if !playAfterScrub() {
            player.togglePlayPause()
        }
        publishPlayback()
    }
    /// Transport skip: target taken and shown in the tap itself, seek follows; rapid taps accumulate.
    func skip(by delta: Double) {
        guard let generation = beginSkip(by: delta) else { return }
        Task { await finishSkip(generation) }
    }

    func seek(by delta: Double) async {
        guard let generation = beginSkip(by: delta) else { return }
        await finishSkip(generation)
    }

    private func beginSkip(by delta: Double) -> UInt64? {
        guard discMenu.allows(.timeSearch), duration > 0, duration.isFinite else { return nil }
        let range = player.playbackRange
        skipGeneration &+= 1
        pendingSkipTarget = min(max((pendingSkipTarget ?? currentTime) + delta, range.lowerBound), range.upperBound)
        return skipGeneration
    }

    private func finishSkip(_ generation: UInt64) async {
        // A later tap has moved the target and started its own seek.
        guard skipGeneration == generation, let target = pendingSkipTarget else { return }
        if airPlay.isActive {
            await airPlay.seek(to: target)
        } else {
            await player.seek(to: target)
        }
        if skipGeneration == generation { pendingSkipTarget = nil }
        publishPlayback()
    }

    func seek(to time: Double) async {
        if airPlay.isActive {
            await airPlay.seek(to: time)
        } else {
            await player.seek(to: time)
        }
        publishPlayback()
    }
    func seek(to chapter: MediaChapter) async {
        if discMenu.isRunning && !airPlay.isActive {
            await discMenu.playChapter(chapter, in: chapters, currentTime: currentTime)
        } else if airPlay.isActive {
            await airPlay.seek(to: chapter.startTime)
        } else {
            await player.seek(to: chapter.startTime)
        }
        publishPlayback()
    }
    func publishPlayback() {
        if file != nil { NowPlayingManager.shared.update(from: self) }
    }
}

struct DiscOverlay: View {
    let overlay: CGImage
    let menu: DiscMenuController
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { proxy in
            Image(decorative: overlay, scale: 1).resizable().contentShape(Rectangle())
                .onContinuousHover(coordinateSpace: .local) { phase in
                    guard case .active(let location) = phase,
                          let point = Self.normalised(location, in: proxy.size) else { return }
                    menu.hover(point)
                }
                .onTapGesture(coordinateSpace: .local) { location in
                    guard let point = Self.normalised(location, in: proxy.size) else { return }
                    menu.click(point)
                }
        }
        // A hardware keyboard drives the menu like a remote, as on the Mac.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.upArrow) { send(.up) }
        .onKeyPress(.downArrow) { send(.down) }
        .onKeyPress(.leftArrow) { send(.left) }
        .onKeyPress(.rightArrow) { send(.right) }
        .onKeyPress(.return) { send(.activate) }
        .onKeyPress(.space) { send(.activate) }
        .onKeyPress(.escape) {
            guard menu.can(.`return`) else { return .ignored }
            return send(.`return`)
        }
        .onKeyPress(characters: .decimalDigits, phases: .down) { press in
            guard press.modifiers.isEmpty, let digit = Int(press.characters) else { return .ignored }
            menu.selectButton(number: digit == 0 ? 10 : digit)
            return .handled
        }
    }

    private func send(_ action: HDMVMenuAction) -> KeyPress.Result {
        menu.send(action)
        return .handled
    }

    private static func normalised(_ point: CGPoint, in size: CGSize) -> CGPoint? {
        guard size.width > 0, size.height > 0 else { return nil }
        let x = point.x / size.width
        let y = point.y / size.height
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }
}

/// Disc glass notice: refusal, failure with retry, or continue-title prompt.
struct DiscNoticeCapsule: View {
    let session: PhoneSession

    var body: some View {
        if let notice = session.discMenu.notice {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    icon(for: notice.kind)
                    text(for: notice)
                    actions(for: notice)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        icon(for: notice.kind)
                        text(for: notice)
                    }
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        actions(for: notice)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .playbackControlBackground(in: Capsule())
            .frame(maxWidth: 360)
            .frame(maxHeight: .infinity, alignment: .top).padding(.top, 54)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func icon(for kind: DiscNotice.Kind) -> some View {
        switch kind {
        case .refused:
            Image(systemName: "nosign")
                .foregroundStyle(.secondary)
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .continueTitle:
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(Color.accentColor)
        }
    }

    private func text(for notice: DiscNotice) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(notice.title)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
            if let detail = notice.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
    }

    private func actions(for notice: DiscNotice) -> some View {
        HStack(spacing: 8) {
            switch notice.kind {
            case .refused:
                closeButton("Dismiss")
            case .failure:
                Button("Restart Disc") {
                    session.discMenu.dismissNotice()
                    Task { await session.discMenu.restart(for: session) }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
                closeButton("Dismiss")
            case .continueTitle(let id, _):
                Button("Continue") {
                    session.discMenu.dismissNotice()
                    Task { await session.selectDiscTitle(id) }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
                closeButton("Stay in menu")
            }
        }
        .fixedSize()
    }

    private func closeButton(_ label: String) -> some View {
        Button { session.discMenu.dismissNotice() } label: {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}
