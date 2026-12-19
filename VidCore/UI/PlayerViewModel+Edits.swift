import AppKit
import Foundation
import Observation
import VidCoreEngine

extension PlayerViewModel {
    /// Records edits as undo steps; continuous changes settle into one step, discrete ones call `commitEdits()`.
    func observeEdits() {
        withObservationTracking {
            _ = currentEdits
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                scheduleEditCommit()
                observeEdits()
            }
        }
    }

    private func scheduleEditCommit() {
        editCommitTask?.cancel()
        editCommitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.commitEdits()
        }
    }

    func commitEdits() {
        editCommitTask?.cancel()
        editCommitTask = nil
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

    private func registerUndo(restoring edits: PlayerEdits, actionName: String) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { viewModel in
            MainActor.assumeIsolated { viewModel.restoreEdits(edits, actionName: actionName) }
        }
        undoManager.setActionName(actionName)
    }

    /// Applies `edits` for Undo/Redo and registers the way back.
    private func restoreEdits(_ edits: PlayerEdits, actionName: String) {
        editCommitTask?.cancel()
        editCommitTask = nil
        let current = currentEdits
        if isTrimming { endTrim(applying: nil, commits: false) }
        player.setEditRange(edits.editRange)
        player.geometryOverrides = edits.geometry
        player.pictureAdjustments = edits.applying(to: player.pictureAdjustments)
        player.audioDelay = edits.delays.audio
        player.subtitleDelay = edits.delays.subtitle
        player.secondarySubtitleDelay = edits.delays.secondarySubtitle
        if edits.videoTrackID != player.selectedVideoTrackID,
            let index = player.videoTracks.firstIndex(where: { $0.id == edits.videoTrackID })
        {
            isRestoringVideoTrack = true
            Task { [weak self] in
                await self?.player.selectVideoTrack(at: index)
                guard let self else { return }
                isRestoringVideoTrack = false
                // A track of another length may have clamped the trim; that is part of the switch.
                committedEdits = currentEdits
            }
        }
        committedEdits = edits
        registerUndo(restoring: current, actionName: actionName)
    }

    /// Takes the current state as the unedited original and drops undo history (new file).
    func rebaselineEdits() {
        editCommitTask?.cancel()
        editCommitTask = nil
        let edits = currentEdits
        baselineEdits = edits
        committedEdits = edits
        cleanEdits = edits
        undoManager?.removeAllActions(withTarget: self)
    }

    /// Moves the saved, loaded and newest-undo snapshots with a defaults change, so options
    /// taken from Settings don't count as edits.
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

    /// Asks before an action that replaces media drops unsaved edits; true if none or discarded.
    func confirmDiscardingEdits(for action: String) -> Bool {
        guard warnsAboutEdits else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard your changes to “\(url.lastPathComponent)”?"
        alert.informativeText = "Your trim and picture changes will be lost by \(action). Save first to keep them."
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Discard Changes")
        discard.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func discardEditHistory() {
        if isTrimming { endTrim(applying: nil, commits: false) }
        rebaselineEdits()
    }

    /// Whether saving needs re-encoding: picture or framing changes beyond rotation and flips.
    var saveNeedsReencoding: Bool {
        let edits = currentEdits
        return edits.picture != baselineEdits.picture
            || edits.geometry.orientation != edits.geometry
    }

    var canSave: Bool { isEdited && canExport }

    /// Saves edits to a new file then marks them saved. Trim with rotation/flips is stream-copied;
    /// other picture changes open export options to re-encode. `completion` gets success.
    func save(window: NSWindow?, completion: ((Bool) -> Void)? = nil) {
        guard !didCleanup, canSave, !isTrimming else {
            completion?(false)
            return
        }
        commitEdits()
        pause()
        let edits = currentEdits
        let baseline = baselineEdits
        let duration = duration
        var finished = false
        let complete: (Bool) -> Void = { proceed in
            guard !finished else { return }
            finished = true
            completion?(proceed)
        }
        let controller = ExportController(viewModel: self)
        savingController = controller
        controller.configureForSaving(copies: !saveNeedsReencoding, onStarted: { [weak self, weak controller] in
            self?.exportController = controller
        }, onFinished: { [weak self, weak controller] saved, exported, note in
            guard let self else { return }
            if savingController === controller { savingController = nil }
            if saved {
                if let exported, edits.matches(exported: exported, baseline: baseline, duration: duration) {
                    cleanEdits = edits
                }
                if note == nil {
                    if exportController === controller { exportController = nil }
                    complete(true)
                }
            } else {
                if let controller, case .editing = controller.phase, exportController === controller {
                    // A cancelled save closes its progress sheet; a failed one stays to explain why.
                    exportController = nil
                }
                complete(false)
            }
        }, onDismissed: {
            complete(true)
        })
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            // Re-encoding, or tracks the source can't copy, go through the export options.
            let started = await controller.save(window: window)
            guard let self else {
                complete(false)
                return
            }
            self.saveTask = nil
            guard !self.didCleanup, !Task.isCancelled else {
                if self.savingController === controller { self.savingController = nil }
                complete(false)
                return
            }
            if !started {
                if self.savingController === controller { self.savingController = nil }
                if self.exportController == nil { self.exportController = controller }
                complete(false)
            }
        }
    }
}
