import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

// The Mac's track menus, subtitle controls and video adjustments compile into this target
// with AppKit calls substituted. This file gives `PhoneSession` (aliased as `PlayerViewModel`)
// the members those views read and stands in for the Mac-only types.

/// Settings shared views read on Mac; on iOS they use the same keys as `ProcessingProfiles`.
enum Preferences {
    static var processing: VideoProcessingSettings { load("defaultProcessing") ?? .init() }
    static var processingProfiles: [VideoProcessingProfile] { load("processingProfiles") ?? [] }

    static var resumePlayback: Bool {
        UserDefaults.standard.object(forKey: "resumePlayback") as? Bool ?? true
    }

    /// Off makes the player plain: edits never mark the file edited or ask to be saved.
    static var warnAboutUnsavedEdits: Bool {
        UserDefaults.standard.bool(forKey: "warnAboutUnsavedEdits")
    }

    static var includeSubtitlesInScreenshots: Bool {
        UserDefaults.standard.object(forKey: "includeSubtitlesInScreenshots") as? Bool ?? true
    }

    static var airPlayWarmFallback: Bool {
        UserDefaults.standard.object(forKey: "airPlayWarmFallback") as? Bool ?? true
    }

    static var airPlayLadder: AirPlayLadder {
        get { load("airPlayLadder") ?? .standard }
        set { save(newValue, key: "airPlayLadder") }
    }

    static var deinterlacing: VideoDeinterlaceSettings {
        load("defaultDeinterlacing") ?? .init()
    }

    static func setDeinterlacing(_ value: VideoDeinterlaceSettings) {
        save(value, key: "defaultDeinterlacing")
    }

    static func subtitleAppearance(secondary: Bool) -> SubtitleAppearance {
        let key = secondary ? "defaultSecondarySubtitleAppearance" : "defaultPrimarySubtitleAppearance"
        if let stored: SubtitleAppearance = load(key) { return stored }
        var fallback = SubtitleAppearance()
        if secondary { fallback.position = 1 }
        return fallback
    }

    static func setSubtitleAppearance(_ value: SubtitleAppearance, secondary: Bool) {
        save(value, key: secondary ? "defaultSecondarySubtitleAppearance" : "defaultPrimarySubtitleAppearance")
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Mac Settings presents sheets through this; on iOS the shared views use their own `.sheet`.
struct PresentSettingsSheetAction {
    @MainActor func callAsFunction(@ViewBuilder _ content: () -> some View) {}
}

/// Imports a shader, LUT or Core ML model; replaces the Mac's "Open … Folder" buttons.
struct ImportAddOnAction {
    let run: @MainActor (PhoneImport) -> Void
    @MainActor func callAsFunction(_ kind: PhoneImport) { run(kind) }
}

extension EnvironmentValues {
    @Entry var presentSettingsSheet: PresentSettingsSheetAction?
    @Entry var importAddOn: ImportAddOnAction?
    /// The player is too short for a regular-width popover above the controls: a short iPad window,
    /// or the half below a tabletop iPhone Duo's fold. Menus and panels then present as sheets,
    /// which size to the space and keep clear of the fold.
    @Entry var prefersSheets = false
}

extension PhoneSession {
    // MARK: Trim bar

    var canBeginTrim: Bool {
        guard !isTrimming, !discMenuActive, !busy, !player.isSwitchingVideoTrack,
              (videoInfo?.width ?? 0) > 0, duration.isFinite, duration > 0 else { return false }
        switch playbackState {
        case .ready, .playing, .paused, .finished: return true
        default: return false
        }
    }

    /// Opens the trim bar on the whole file, starting from the current trim.
    func beginTrim() {
        guard canBeginTrim else { return }
        endVideoScrub()
        pause()
        editRangeBeforeTrim = player.editRange
        player.setEditRange(nil)
        isTrimming = true
    }

    /// Closes the trim bar, applying `range` as an undoable edit, or restoring the previous trim when nil.
    func endTrim(applying range: ClosedRange<Double>?, commits: Bool = true) {
        guard isTrimming else { return }
        let previous = editRangeBeforeTrim
        player.setEditRange(range ?? previous)
        editRangeBeforeTrim = nil
        isTrimming = false
        if commits { commitEdits() }
    }

    func beginScrub() {
        guard !isScrubbing, !player.isSwitchingVideoTrack else { return }
        trackpadScrubber.clear()
        isScrubbing = true
        player.startScrub()
    }

    func scrub(to time: Double) {
        guard isScrubbing else { return }
        player.scrub(to: time)
    }

    func endScrub() {
        Task { @MainActor in
            await player.endScrub()
            isScrubbing = false
        }
    }

    // MARK: Video tracks

    var videoTracks: [VideoTrackInfo] { player.videoTracks }
    var selectedVideoTrackIndex: Int { player.selectedVideoTrackIndex }
    var isSwitchingVideoTrack: Bool { player.isSwitchingVideoTrack }
    var dolbyVisionFallback: DolbyVisionFallbackReason? {
        guard playbackState != .seeking, playbackState != .scrubbing, !isSwitchingVideoTrack else { return nil }
        return (player.renderer as? VideoPresentationTarget)?.dolbyVisionFallback
    }
    func selectVideoTrack(at index: Int) async {
        await player.selectVideoTrack(at: index)
        commitEdits()
    }

    // MARK: Audio tracks

    var audioTracks: [AudioTrackInfo] { player.audioTracks }
    var selectedAudioTrackIndex: Int { player.selectedAudioTrackIndex }
    func selectAudioTrack(at index: Int) async {
        let stream = player.audioTracks.indices.contains(index) ? player.audioTracks[index].streamIndex : nil
        guard await discMenu.approveTrack(streamIndex: stream, audio: true, viewModel: self) else { return }
        await player.selectAudioTrack(at: index)
    }

    /// Selects a subtitle track, telling the disc's navigation about primary choices.
    func selectSubtitleTrack(at index: Int, secondary: Bool = false) async {
        if !secondary {
            let stream = player.subtitleTracks.indices.contains(index) ? player.subtitleTracks[index].streamIndex : nil
            guard await discMenu.approveTrack(streamIndex: stream, audio: false, viewModel: self) else { return }
        }
        await player.selectSubtitleTrack(at: index, secondary: secondary)
    }

    var audioDelay: Double {
        get { player.audioDelay }
        set {
            guard newValue != player.audioDelay else { return }
            player.audioDelay = newValue
            commitEdits()
        }
    }
    var subtitleDelay: Double {
        get { player.subtitleDelay }
        set {
            guard newValue != player.subtitleDelay else { return }
            player.subtitleDelay = newValue
            commitEdits()
        }
    }
    var externalAudioOffset: Double? { player.externalAudioOffset }
    var externalAudioOffsetBinding: Binding<Double> {
        Binding(get: { self.player.externalAudioOffset ?? 0 }, set: { self.player.setExternalAudioOffset($0) })
    }
    func adjustExternalAudioOffset(by delta: Double) {
        guard let offset = externalAudioOffset else { return }
        player.setExternalAudioOffset(((offset + delta) * 1000).rounded() / 1000)
    }
    func adjustAudioDelay(by delta: Double) {
        audioDelay = ((audioDelay + delta) * 1000).rounded() / 1000
    }
    func adjustSubtitleDelay(by delta: Double, secondary: Bool = false) {
        let delay = secondary ? player.secondarySubtitleDelay : subtitleDelay
        let adjusted = ((delay + delta) * 1000).rounded() / 1000
        if secondary {
            guard adjusted != player.secondarySubtitleDelay else { return }
            player.secondarySubtitleDelay = adjusted
            commitEdits()
        } else {
            subtitleDelay = adjusted
        }
    }

    // MARK: Subtitles

    var selectedSubtitleTrackIndex: Int { player.selectedSubtitleTrackIndex }

    func openSubtitleSearch() {
        subtitleSearch.open(player: player, currentTime: currentTime)
    }

    func closeSubtitleSearch() {
        subtitleSearch.close()
    }

    func findNextSubtitleMatch() {
        guard let cue = subtitleSearch.stepMatch(1) else { return }
        seekToSubtitleCue(cue)
    }

    func findPreviousSubtitleMatch() {
        guard let cue = subtitleSearch.stepMatch(-1) else { return }
        seekToSubtitleCue(cue)
    }

    func seekToSubtitleCue(_ cue: SubtitleSearchCue) {
        let delay = subtitleSearch.selectedTrackID.map { player.subtitleDelay(forTrackID: $0) } ?? 0
        let target = subtitleSearch.seekTime(for: cue, delay: delay, playbackRange: player.playbackRange)
        Task { await seek(to: target) }
    }

    // MARK: Adding files: the player's file importer stands in for NSOpenPanel.

    func openExternalAudioFiles() async { requestImport?(.audio) }
    func openExternalSubtitleFiles(secondary: Bool = false) async {
        requestImport?(secondary ? .secondarySubtitles : .subtitles)
    }
    func openExternalSubtitleFolder(secondary: Bool = false) async {
        requestImport?(secondary ? .secondarySubtitleFolder : .subtitleFolder)
    }

    // MARK: Processing profiles

    /// The profile settings picked for this file, before changes made while it plays.
    var effectiveBaseProcessing: VideoProcessingSettings {
        if let id = activeProfileID,
           let profile = Preferences.processingProfiles.first(where: { $0.id == id }) {
            return profile.settings
        }
        return Preferences.processing
    }

    /// Switches to a specific profile, or nil for the default, dropping changes made since.
    func selectProcessingProfile(_ profile: VideoProcessingProfile?) {
        activeProfileID = profile?.id
        let base = effectiveBaseProcessing
        appliedDefaults.processing = base
        player.pictureAdjustments.processing = base
    }

    // MARK: Disc titles

    var discTitles: [MediaDecoder.DiscTitle] { player.decoder?.discTitles ?? [] }
    var supportsDiscMenu: Bool { player.decoder?.supportsDiscMenu ?? false }
    var selectedDiscTitle: MediaDecoder.DiscTitle? { discTitles.first { $0.id == selectedTitleID } }
    var isSwitchingDiscTitle: Bool { busy }
    func selectDiscTitle(_ id: String) async {
        guard let file, id != selectedTitleID, !busy else { return }
        if warnsAboutEdits {
            // Let the title sheet finish dismissing before the prompt appears.
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            guard await confirmDiscardingEdits(for: "switching titles") else { return }
            discardEditHistory()
        }
        let previous = selectedTitleID
        let position = airPlay.isActive ? airPlay.currentTime : player.currentTime
        let wasPlaying = isPlaying
        let wasInDiscMenu = discMenuActive || discMenu.isRunning
        if wasInDiscMenu {
            // A menu clip's position is not a title position; skip saving it in tearDown.
            suppressNextPositionSave = true
        } else if let source = selectedDiscTitle {
            PhonePlaybackHistory.shared.savePosition(
                position, duration: duration, for: file, title: source.titleName)
        }
        await open(file, titleID: id)
        guard self.file == nil, let previous else { return }
        // Loading the requested title failed: return to the previous playlist and position.
        let failure = error
        suppressNextPositionSave = true
        await open(file, titleID: previous)
        if self.file != nil {
            error = nil
            if position > 0 { await player.seek(to: position) }
            if wasPlaying { play() }
        } else if let failure {
            error = failure
        }
    }
}
