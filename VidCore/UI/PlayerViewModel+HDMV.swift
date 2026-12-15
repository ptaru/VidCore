import CoreGraphics
import Foundation
import Observation
import VidCoreEngine

/// What the disc's navigation currently offers, published to the UI after each update.
struct DiscNavigationState: Equatable, Sendable {
    var isDVD = false
    var inMenu = false
    var titleNumber = 0
    var chapterNumber = 0
    var popupMenuAvailable = false
    /// Actions the disc accepts right now (menu calls, Resume, Return, button moves).
    var available: Set<HDMVMenuAction> = []
    /// Playback operations the disc currently allows.
    var allowed: Set<HDMVUserOperation> = []
}

struct DiscNotice: Equatable, Identifiable {
    enum Kind: Equatable {
        /// The disc refused an action; dismisses itself.
        case refused
        /// Disc navigation stopped; offers to restart it.
        case failure
        /// Reopened a disc; offers to continue the title last watched there.
        case continueTitle(id: String, time: Double)
    }

    let id = UUID()
    let kind: Kind
    let title: String
    let detail: String?
}

private actor DiscMenuSession {
    struct Update: Sendable {
        let playlist: String?
        let seek: Double?
        let audioPID: Int
        let subtitlePID: Int
        let overlayChanged: Bool
        let overlay: CGImage?
        let state: DiscNavigationState
        let failure: String?
    }

    private static let menuActions: [HDMVMenuAction] = [
        .topMenu, .popup, .rootMenu, .`return`, .resume, .audioMenu, .subtitleMenu, .angleMenu,
        .chapterMenu, .up, .down, .left, .right, .activate,
    ]
    private static let operations: [HDMVUserOperation] = [
        .timeSearch, .chapterSearch, .nextChapter, .previousChapter, .audioChange, .subtitleChange,
        .angleChange,
    ]

    // The navigators are not thread-safe; this actor is their only owner.
    private let nav: any DiscNavigating
    private let isDVD: Bool
    private var playlistRevision = 0
    private var seekRevision = 0
    private var overlayRevision = 0

    init(folder: URL) throws {
        do {
            nav = try HDMVNavigation(folder: folder)
            isDVD = false
        } catch let hdmvError {
            do {
                nav = try DVDNavigation(url: folder)
                isDVD = true
            } catch {
                throw hdmvError
            }
        }
    }

    func update(at time: Double) -> Update {
        nav.advance(toTime: time)
        let result = Update(
            playlist: playlistRevision == nav.playlistRevision ? nil : nav.playlistID,
            seek: seekRevision == nav.seekRevision ? nil : nav.seekTime,
            audioPID: Int(nav.audioPID),
            subtitlePID: Int(nav.subtitlePID),
            overlayChanged: overlayRevision != nav.overlayRevision,
            overlay: nav.overlay,
            state: state(),
            failure: nav.failure
        )
        playlistRevision = nav.playlistRevision
        seekRevision = nav.seekRevision
        overlayRevision = nav.overlayRevision
        return result
    }

    func state() -> DiscNavigationState {
        DiscNavigationState(
            isDVD: isDVD,
            inMenu: nav.inMenu,
            titleNumber: nav.titleNumber,
            chapterNumber: nav.chapterNumber,
            popupMenuAvailable: nav.popupMenuAvailable,
            available: Set(Self.menuActions.filter { nav.canPerform($0) }),
            allowed: Set(Self.operations.filter { nav.isOperationAllowed($0) })
        )
    }

    func send(_ action: HDMVMenuAction) -> Bool { nav.send(action) }
    func selectButton(number: Int) -> Bool { nav.selectButtonNumber(number) }
    func playChapter(_ chapter: Int, operation: HDMVUserOperation) -> Bool {
        nav.playChapter(chapter, operation: operation)
    }
    func selectAudio(pid: Int) -> Bool { nav.selectAudioPID(Int32(pid)) }
    func selectSubtitle(pid: Int) -> Bool { nav.selectSubtitlePID(Int32(pid)) }
    func selectAngle(_ angle: Int) -> Bool { nav.selectAngle(angle) }
    func hover(_ point: CGPoint) { nav.hover(x: point.x, y: point.y) }
    func click(_ point: CGPoint) { nav.click(x: point.x, y: point.y) }
    func notifyPlaybackFinished() { nav.notifyPlaybackFinished() }
}

/// Runs a disc's own navigation (Blu-ray HDMV or DVD) for a player. While it runs, the disc
/// decides what plays; chapter, seek, track and angle controls go through it to follow or refuse.
@MainActor
@Observable
final class DiscMenuController {
    /// Disc navigation state; nil when no navigation is running.
    private(set) var state: DiscNavigationState?
    var notice: DiscNotice?

    @ObservationIgnored private var session: DiscMenuSession?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var restore: (playlist: String?, time: Double, playing: Bool)?
    @ObservationIgnored private var pendingHover: CGPoint?
    @ObservationIgnored private var hoverTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var angle = 1

    var isRunning: Bool { session != nil }

    func can(_ action: HDMVMenuAction) -> Bool { state?.available.contains(action) ?? false }

    // MARK: - Starting and stopping

    /// Opens a disc into its own navigation, as a player would on insertion.
    func startIfSupported(for viewModel: PlayerViewModel) async -> Bool {
        guard task == nil, !viewModel.didCleanup else { return false }
        let folder = viewModel.url
        let isDir = (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let ext = folder.pathExtension.lowercased()
        guard isDir || ext == "iso" || ext == "img" else {
            return false
        }
        guard let session = await Task.detached(operation: { try? DiscMenuSession(folder: folder) }).value,
              !Task.isCancelled, !viewModel.didCleanup, task == nil
        else { return false }

        restore = (nil, 0, true)
        viewModel.discMenuActive = true
        begin(session: session, for: viewModel, openMenu: false)
        return true
    }

    /// Starts navigation from titles played directly, going straight to the disc's menu rather
    /// than replaying First Play.
    func start(for viewModel: PlayerViewModel) {
        launch(for: viewModel, openMenu: true)
    }

    /// Starts the disc again from First Play.
    func restart(for viewModel: PlayerViewModel) async {
        let running = task
        stop()
        await running?.value
        guard !viewModel.didCleanup else { return }
        if restore == nil {
            restore = (viewModel.selectedPlaylistID, viewModel.currentTime, viewModel.isPlaying)
        }
        launch(for: viewModel, openMenu: false)
    }

    private func launch(for viewModel: PlayerViewModel, openMenu: Bool) {
        guard task == nil else { return }
        let folder = viewModel.url
        if restore == nil {
            restore = (viewModel.selectedPlaylistID, viewModel.currentTime, viewModel.isPlaying)
        }
        task = Task { [weak self, weak viewModel] in
            do {
                let session = try await Task.detached { try DiscMenuSession(folder: folder) }.value
                guard !Task.isCancelled, let self, let viewModel else { return }
                self.task = nil
                self.begin(session: session, for: viewModel, openMenu: openMenu)
            } catch is CancellationError {
                return
            } catch {
                self?.task = nil
                guard !Task.isCancelled, let self else { return }
                self.showFailure(error.localizedDescription)
            }
        }
    }

    private func begin(session: DiscMenuSession, for viewModel: PlayerViewModel, openMenu: Bool) {
        self.session = session
        angle = 1
        task = Task { [weak self, weak viewModel] in
            guard let self, let viewModel else { return }
            // Blu-ray starts at First Play; going straight to the top menu skips warnings, as a
            // player's Menu button does. DVD navigation already opens at its menu.
            if openMenu, await session.state().isDVD == false {
                _ = await session.send(.topMenu)
            }
            await self.run(session: session, for: viewModel)
        }
    }

    func cancel() async {
        let running = task
        stop()
        await running?.value
        restore = nil
    }

    /// Stops navigation and returns to what was playing before it started.
    func leave(for viewModel: PlayerViewModel) async {
        let running = task
        stop()
        await running?.value
        guard !Task.isCancelled else { return }
        await restorePlayback(for: viewModel)
    }

    func stop() {
        task?.cancel()
        task = nil
        hoverTask?.cancel()
        hoverTask = nil
        pendingHover = nil
        session = nil
        state = nil
    }

    // MARK: - The navigation loop

    private func run(session: DiscMenuSession, for viewModel: PlayerViewModel) async {
        defer { if self.session === session { task = nil } }
        let folder = viewModel.url
        var hasLoadedMenuPlaylist = false
        var notifiedFinished = false
        var audioPID = -1
        var subtitlePID = -1
        do {
            while !Task.isCancelled {
                let update = await session.update(at: hasLoadedMenuPlaylist ? viewModel.currentTime : 0)
                if let failure = update.failure {
                    throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: failure])
                }
                if state != update.state { state = update.state }
                if let playlist = update.playlist {
                    let preserveFrame = hasLoadedMenuPlaylist
                    viewModel.discMenuActive = true
                    hasLoadedMenuPlaylist = true
                    notifiedFinished = false
                    await viewModel.player.close(preservingLastFrame: preserveFrame)
                    guard !Task.isCancelled else { return }
                    try await viewModel.player.load(
                        url: folder, playlistID: angleVariant(of: playlist, for: viewModel),
                        preservingLastFrame: preserveFrame)
                    guard !Task.isCancelled else { return }
                    viewModel.discMenuOverlay = nil
                    viewModel.play()
                    NowPlayingManager.shared.update(from: viewModel)
                }
                if hasLoadedMenuPlaylist, let decoder = viewModel.player.decoder {
                    let streams = decoder.discStreamsByPID
                    if (update.playlist != nil || audioPID != update.audioPID),
                       let stream = streams[update.audioPID],
                       let index = viewModel.player.audioTracks.firstIndex(where: { $0.streamIndex == stream }) {
                        await viewModel.player.selectAudioTrack(at: index)
                    }
                    if update.playlist != nil || subtitlePID != update.subtitlePID {
                        let index = streams[update.subtitlePID].flatMap { stream in
                            viewModel.player.subtitleTracks.firstIndex { $0.streamIndex == stream }
                        } ?? -1
                        await viewModel.player.selectSubtitleTrack(at: index)
                    }
                    audioPID = update.audioPID
                    subtitlePID = update.subtitlePID
                }
                if let seek = update.seek, hasLoadedMenuPlaylist, abs(seek - viewModel.currentTime) > 0.1 {
                    await viewModel.player.seek(to: seek)
                }
                if update.overlayChanged {
                    let wasMenu = viewModel.discMenuOverlay != nil
                    viewModel.discMenuOverlay = update.overlay
                    if wasMenu != (update.overlay != nil) {
                        NowPlayingManager.shared.update(from: viewModel)
                    }
                }
                viewModel.discPopupMenuAvailable = update.state.popupMenuAvailable
                if viewModel.discMenuOverlay != nil,
                   viewModel.playbackState == .finished,
                   viewModel.duration > 1.0 {
                    await viewModel.player.seek(to: 0)
                    viewModel.play()
                } else if viewModel.discMenuOverlay == nil,
                          hasLoadedMenuPlaylist,
                          viewModel.playbackState == .finished,
                          !notifiedFinished {
                    notifiedFinished = true
                    await session.notifyPlaybackFinished()
                } else if viewModel.playbackState != .finished {
                    notifiedFinished = false
                }
                try await Task.sleep(for: .milliseconds(33))
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, self.session === session else { return }
            self.session = nil
            state = nil
            showFailure(error.localizedDescription)
            if viewModel.discMenuActive {
                await restorePlayback(for: viewModel)
            }
        }
    }

    private func angleVariant(of playlist: String, for viewModel: PlayerViewModel) -> String {
        guard angle > 1 else { return playlist }
        return viewModel.discTitles.first { $0.playlistName == playlist && $0.angle == angle }?.id ?? playlist
    }

    private func restorePlayback(for viewModel: PlayerViewModel) async {
        guard let previous = restore else { return }
        restore = nil
        await viewModel.player.close()
        guard !viewModel.didCleanup else { return }
        do {
            try await viewModel.player.load(url: viewModel.url, playlistID: previous.playlist)
            if !viewModel.didCleanup {
                if previous.time > 0 { await viewModel.player.seek(to: previous.time) }
                if previous.playing { viewModel.play() }
            }
            NowPlayingManager.shared.update(from: viewModel)
        } catch {
            showFailure(error.localizedDescription)
        }
        viewModel.discMenuOverlay = nil
        viewModel.discMenuActive = false
        viewModel.discPopupMenuAvailable = false
    }

    // MARK: - Notices

    func showRefusal(_ title: String = "Not available on this disc") {
        noticeTask?.cancel()
        let notice = DiscNotice(kind: .refused, title: title, detail: nil)
        self.notice = notice
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self, self.notice?.id == notice.id else { return }
            self.notice = nil
        }
    }

    /// Offers to continue the title last watched on this disc.
    func offerContinue(title id: String, at time: Double) {
        noticeTask?.cancel()
        let position = Duration.seconds(time).formatted(.time(pattern: .hourMinuteSecond))
        let notice = DiscNotice(kind: .continueTitle(id: id, time: time),
                                title: "Continue \(id)?", detail: "From \(position)")
        self.notice = notice
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, self.notice?.id == notice.id else { return }
            self.notice = nil
        }
    }

    private func showFailure(_ message: String) {
        noticeTask?.cancel()
        notice = DiscNotice(kind: .failure, title: "The disc menu stopped", detail: message)
    }

    func dismissNotice() {
        noticeTask?.cancel()
        notice = nil
    }

    // MARK: - Menu input

    /// Sends a menu action, showing a notice if refused; button moves and activation stay silent.
    func send(_ action: HDMVMenuAction) {
        guard let session else { return }
        let isButtonInput: Bool = switch action {
        case .up, .down, .left, .right, .activate: true
        default: false
        }
        Task {
            if !(await session.send(action)), !isButtonInput { showRefusal() }
            await refreshState()
        }
    }

    func selectButton(number: Int) {
        guard let session else { return }
        Task {
            if !(await session.selectButton(number: number)) { showRefusal() }
        }
    }

    func hover(_ point: CGPoint) {
        guard session != nil else { return }
        pendingHover = point
        guard hoverTask == nil else { return }
        hoverTask = Task { [weak self] in
            defer { self?.hoverTask = nil }
            while let next = self?.pendingHover {
                self?.pendingHover = nil
                guard let session = self?.session else { break }
                await session.hover(next)
            }
        }
    }

    func click(_ point: CGPoint) {
        guard let session else { return }
        Task { await session.click(point) }
    }

    private func refreshState() async {
        guard let session else { return }
        let fresh = await session.state()
        if self.session === session, state != fresh { state = fresh }
    }

    // MARK: - Playback controls routed through the disc

    /// Whether the disc allows an operation now; with no navigation running all are allowed, refusals show a notice.
    func allows(_ operation: HDMVUserOperation) -> Bool {
        guard let state else { return true }
        if state.allowed.contains(operation) { return true }
        showRefusal()
        return false
    }

    /// Plays a chapter through disc logic as next, previous or search depending on where it lies.
    func playChapter(_ chapter: MediaChapter, in chapters: [MediaChapter], currentTime: Double) async {
        guard let index = chapters.firstIndex(where: { $0.startTime == chapter.startTime }) else { return }
        let current = chapters.lastIndex { $0.startTime <= currentTime + 0.05 } ?? 0
        let operation: HDMVUserOperation = index == current + 1 ? .nextChapter
            : index <= current && index >= current - 1 ? .previousChapter : .chapterSearch
        guard allows(operation) else { return }
        await playChapter(index + 1, operation: operation)
    }

    func playChapter(_ chapter: Int, operation: HDMVUserOperation) async {
        guard let session else { return }
        if !(await session.playChapter(chapter, operation: operation)) { showRefusal() }
    }

    /// Tells the disc about an audio/subtitle choice before switching; false (with a notice) if
    /// refused. Tracks not on the disc, such as added files, need no permission.
    func approveTrack(streamIndex: Int?, audio: Bool, viewModel: PlayerViewModel) async -> Bool {
        guard let session else { return true }
        let pid: Int
        if let streamIndex {
            guard let match = viewModel.player.decoder?.discStreamsByPID.first(where: { $0.value == streamIndex })
            else { return true }
            pid = match.key
        } else {
            pid = -1
        }
        if !allows(audio ? .audioChange : .subtitleChange) { return false }
        let accepted = audio ? await session.selectAudio(pid: pid) : await session.selectSubtitle(pid: pid)
        if !accepted { showRefusal() }
        return accepted
    }

    /// Switches angle through the disc, then loads that angle at the same position.
    func selectAngle(_ title: MediaDecoder.DiscTitle, viewModel: PlayerViewModel) async {
        guard let session, allows(.angleChange) else { return }
        guard await session.selectAngle(title.angle) else {
            showRefusal()
            return
        }
        angle = title.angle
        let position = viewModel.currentTime
        let playing = viewModel.isPlaying
        await viewModel.player.close(preservingLastFrame: true)
        guard !viewModel.didCleanup else { return }
        do {
            try await viewModel.player.load(url: viewModel.url, playlistID: title.id, preservingLastFrame: true)
            await viewModel.player.seek(to: position)
            if playing { viewModel.play() }
        } catch {
            showFailure(error.localizedDescription)
        }
    }
}
