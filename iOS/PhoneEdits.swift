import Foundation
import Observation
import VidCoreEngine

extension PhoneSession {
    // MARK: Edits and Undo

    /// The trimmed span, nil for whole file. Edits stay in memory; the file is untouched.
    var editRange: ClosedRange<Double>? { player.editRange }

    var geometryOverrides: VideoGeometryOverrides {
        get { player.geometryOverrides }
        set { player.geometryOverrides = newValue }
    }

    /// Whether file-changing edits differ from the last save; delays undo but don't count.
    var isEdited: Bool { !currentEdits.changesSameOutput(as: cleanEdits) }

    /// Whether to show and ask about unsaved edits; false when edit tracking is off in Settings.
    var warnsAboutEdits: Bool {
        // Reading `defaultsRevision` observes changes to the Settings preference.
        _ = defaultsRevision
        return file?.isFileURL == true && isEdited && Preferences.warnAboutUnsavedEdits
    }

    /// The edits now. An open trim bar counts as the trim it opened with.
    var currentEdits: PlayerEdits {
        PlayerEdits(
            editRange: isTrimming ? editRangeBeforeTrim : player.editRange,
            geometry: player.geometryOverrides,
            picture: PlayerEdits.editable(player.pictureAdjustments),
            videoTrackID: player.selectedVideoTrackID,
            delays: PlayerEdits.Delays(
                audio: player.audioDelay, subtitle: player.subtitleDelay,
                secondarySubtitle: player.secondarySubtitleDelay))
    }

    /// Whether saving needs re-encoding: picture or framing changes beyond rotation and flips.
    var saveNeedsReencoding: Bool {
        let edits = currentEdits
        return edits.picture != baselineEdits.picture
            || edits.geometry.orientation != edits.geometry
    }

    var canExport: Bool {
        file?.isFileURL == true && !discMenuActive && !isSwitchingDiscTitle && videoInfo != nil && duration.isFinite && duration > 0
    }

    var canSave: Bool { isEdited && canExport }

    /// Records edits as undo steps; continuous changes settle into one step, discrete ones call `commitEdits()`.
    func observeEdits() {
        withObservationTracking {
            _ = currentEdits
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.scheduleEditCommit()
                self.observeEdits()
            }
        }
    }

    func startObservingEditsIfNeeded() {
        guard !editsObservationStarted else { return }
        editsObservationStarted = true
        observeEdits()
    }

    func scheduleEditCommit() {
        editCommitTask?.cancel()
        editCommitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.commitEdits()
        }
    }

    func cancelEditCommit() {
        editCommitTask?.cancel()
        editCommitTask = nil
    }

    func commitEdits() {
        cancelEditCommit()
        // The switch's intermediate state is not an edit; check again once it lands.
        if isRestoringVideoTrack {
            scheduleEditCommit()
            return
        }
        let current = currentEdits
        guard current != committedEdits else { return }
        registerUndo(restoring: committedEdits, actionName: PlayerEdits.actionName(from: committedEdits, to: current))
        committedEdits = current
    }

    func registerUndo(restoring edits: PlayerEdits, actionName: String) {
        undoManager.registerUndo(withTarget: self) { session in
            MainActor.assumeIsolated { session.restoreEdits(edits, actionName: actionName) }
        }
        undoManager.setActionName(actionName)
    }

    /// Applies `edits` for Undo/Redo and registers the way back.
    private func restoreEdits(_ edits: PlayerEdits, actionName: String) {
        cancelEditCommit()
        let current = currentEdits
        if isTrimming { endTrim(applying: nil, commits: false) }
        player.setEditRange(edits.editRange)
        player.geometryOverrides = edits.geometry
        player.pictureAdjustments = edits.applying(to: player.pictureAdjustments)
        player.audioDelay = edits.delays.audio
        player.subtitleDelay = edits.delays.subtitle
        player.secondarySubtitleDelay = edits.delays.secondarySubtitle
        if edits.videoTrackID != player.selectedVideoTrackID,
           let index = player.videoTracks.firstIndex(where: { $0.id == edits.videoTrackID }) {
            isRestoringVideoTrack = true
            Task { [weak self] in
                await self?.player.selectVideoTrack(at: index)
                guard let self else { return }
                self.isRestoringVideoTrack = false
                // A track of another length may have clamped the trim; that is part of the switch.
                self.committedEdits = self.currentEdits
            }
        }
        committedEdits = edits
        registerUndo(restoring: current, actionName: actionName)
    }

    /// Takes the current state as the unedited original and drops undo history (new file).
    func rebaselineEdits() {
        cancelEditCommit()
        let edits = currentEdits
        baselineEdits = edits
        committedEdits = edits
        cleanEdits = edits
        undoManager.removeAllActions(withTarget: self)
    }

    /// Clears edit history when the player closes, so old undo steps can't edit a closed player.
    func clearEditHistoryAfterClose() {
        cancelEditCommit()
        isRestoringVideoTrack = false
        undoManager.removeAllActions(withTarget: self)
        let edits = currentEdits
        baselineEdits = edits
        committedEdits = edits
        cleanEdits = edits
    }

    /// Removes the trim as an undoable edit.
    func revertTrim() {
        guard !isTrimming, player.editRange != nil else { return }
        player.setEditRange(nil)
        commitEdits()
    }

    func rotateClockwise() {
        var next = geometryOverrides
        next.rotationQuarterTurns += 1
        geometryOverrides = next
        commitEdits()
    }

    func rotateCounterclockwise() {
        var next = geometryOverrides
        next.rotationQuarterTurns -= 1
        geometryOverrides = next
        commitEdits()
    }

    func toggleFlipHorizontal() {
        var next = geometryOverrides
        next.flipHorizontal.toggle()
        geometryOverrides = next
        commitEdits()
    }

    func toggleFlipVertical() {
        var next = geometryOverrides
        next.flipVertical.toggle()
        geometryOverrides = next
        commitEdits()
    }

    func resetVideoGeometry() {
        geometryOverrides = VideoGeometryOverrides()
        commitEdits()
    }

    /// Asks before an action that replaces media drops unsaved edits; true if none or discarded.
    func confirmDiscardingEdits(for action: String) async -> Bool {
        guard warnsAboutEdits else { return true }
        guard editPrompt == nil else { return false }
        let name = file?.lastPathComponent ?? "this file"
        let choice = await presentEditPrompt(EditPrompt(
            title: "Discard your changes to “\(name)”?",
            message: "Your trim and picture changes will be lost by \(action). Save first to keep them.",
            allowsSave: true))
        switch choice {
        case .discard:
            return true
        case .save:
            presentSavePanel()
            return false
        case .cancel:
            return false
        }
    }

    func discardEditHistory() {
        if isTrimming { endTrim(applying: nil, commits: false) }
        rebaselineEdits()
    }

    // MARK: Unsaved changes prompts

    func presentEditPrompt(_ prompt: EditPrompt) async -> EditPromptChoice {
        if editPrompt != nil { resolveEditPrompt(.cancel) }
        return await withCheckedContinuation { continuation in
            editPromptContinuation = continuation
            editPrompt = prompt
            editPromptPresented = true
        }
    }

    func resolveEditPrompt(_ choice: EditPromptChoice) {
        guard editPrompt != nil || editPromptContinuation != nil else { return }
        editPromptPresented = false
        editPrompt = nil
        let continuation = editPromptContinuation
        editPromptContinuation = nil
        continuation?.resume(returning: choice)
    }

    /// Closing a confirmation dialog without a button choice cancels its pending action.
    func dismissEditPromptPresentation() {
        editPromptPresented = false
        guard let prompt = editPrompt else { return }
        let id = prompt.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, self.editPrompt?.id == id else { return }
            self.resolveEditPrompt(.cancel)
        }
    }

    func cancelEditPrompt() {
        resolveEditPrompt(.cancel)
    }

    func askToSaveChanges() async -> EditPromptChoice {
        guard warnsAboutEdits else { return .cancel }
        let name = file?.lastPathComponent ?? "VidCore"
        return await presentEditPrompt(EditPrompt(
            title: "Do you want to save the changes made to “\(name)”?",
            message: "Your changes will be lost if you don’t save them. The original file is never modified.",
            allowsSave: true))
    }

    /// Closes the document, asking first when there are unsaved edits.
    func requestClose() {
        if openingNetwork { closeDocument?(); return }
        guard !busy, editPrompt == nil else { return }
        guard warnsAboutEdits else {
            closeDocument?()
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let choice = await self.askToSaveChanges()
            switch choice {
            case .save:
                self.presentSavePanel()
            case .discard:
                self.discardEditHistory()
                self.closeDocument?()
            case .cancel:
                break
            }
        }
    }

    func presentSavePanel() {
        guard !busy else { return }
        if isTrimming { endTrim(applying: nil, commits: false) }
        guard canSave else { return }
        commitEdits()
        pause()
        requestSavePanel?()
    }

    /// Marks the edits clean only when the finished save wrote them.
    func markSaved(edits: PlayerEdits, baseline: PlayerEdits, duration: Double, exported: ExportSettings) {
        guard edits.matches(exported: exported, baseline: baseline, duration: duration) else { return }
        cleanEdits = edits
    }

    // MARK: Live Settings

    func currentAppliedDefaults() -> AppliedDefaults {
        AppliedDefaults(
            processing: effectiveBaseProcessing,
            deinterlace: Preferences.deinterlacing,
            subtitles: Preferences.subtitleAppearance(secondary: false),
            secondarySubtitles: Preferences.subtitleAppearance(secondary: true))
    }

    /// Applies the current Settings defaults to newly loaded media and starts from them.
    func resetDefaultsForLoadedMedia() {
        let defaults = currentAppliedDefaults()
        player.pictureAdjustments.processing = defaults.processing
        player.pictureAdjustments.deinterlace = defaults.deinterlace
        player.subtitleAppearance = defaults.subtitles
        player.secondarySubtitleAppearance = defaults.secondarySubtitles
        appliedDefaults = defaults
    }

    func observeDefaultsIfNeeded() {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Settings writes come in bursts (one per key); apply them once.
                guard let self, !self.defaultsChangePending else { return }
                self.defaultsChangePending = true
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.defaultsChangePending = false
                    self.applyDefaultsChange()
                }
            }
        }
    }

    func applyDefaultsChange() {
        let profiles = Preferences.processingProfiles
        if let id = activeProfileID, !profiles.contains(where: { $0.id == id }) {
            activeProfileID = nil
        }
        let new = currentAppliedDefaults()
        let old = appliedDefaults
        appliedDefaults = new
        defaultsRevision &+= 1

        var picture = player.pictureAdjustments
        picture.processing = SettingsMerge.merge(picture.processing, from: old.processing, to: new.processing)
        picture.deinterlace = SettingsMerge.merge(picture.deinterlace, from: old.deinterlace, to: new.deinterlace)
        if picture != player.pictureAdjustments {
            // Not an edit: move the undo and saved snapshots along so it isn't recorded as one.
            shiftEditSnapshots(from: old, to: new)
            player.pictureAdjustments = picture
        }
        let subtitles = SettingsMerge.merge(player.subtitleAppearance, from: old.subtitles, to: new.subtitles)
        if subtitles != player.subtitleAppearance { player.subtitleAppearance = subtitles }
        let secondary = SettingsMerge.merge(
            player.secondarySubtitleAppearance, from: old.secondarySubtitles, to: new.secondarySubtitles)
        if secondary != player.secondarySubtitleAppearance { player.secondarySubtitleAppearance = secondary }
    }

    /// Moves saved, loaded and newest-undo snapshots with a defaults change, so Settings options
    /// don't count as edits.
    func shiftEditSnapshots(from old: AppliedDefaults, to new: AppliedDefaults) {
        func editableProcessing(_ processing: VideoProcessingSettings) -> VideoProcessingSettings {
            var picture = VideoPictureAdjustments()
            picture.processing = processing
            return PlayerEdits.editable(picture).processing
        }
        let oldProcessing = editableProcessing(old.processing)
        let newProcessing = editableProcessing(new.processing)
        func shift(_ edits: inout PlayerEdits) {
            edits.picture.processing = SettingsMerge.merge(
                edits.picture.processing, from: oldProcessing, to: newProcessing)
            edits.picture.deinterlace = SettingsMerge.merge(
                edits.picture.deinterlace, from: old.deinterlace, to: new.deinterlace)
        }
        shift(&baselineEdits)
        shift(&committedEdits)
        shift(&cleanEdits)
    }
}
