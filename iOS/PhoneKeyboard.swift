import SwiftUI
import VidCoreEngine

extension View {
    /// Attaches the Mac player's hardware keyboard controls: Space toggles, arrows seek/drive disc menus,
    /// comma/period step frames, M mutes, `\` bypasses, ⌥⌘L loops, ⌥⌘/⌥⇧ adjust delays, ⌘S/⇧⌘S/⌥⌘C screenshots.
    ///
    /// - Parameters:
    ///   - isEnabled: Pass false while a sheet or panel has focus so key presses go there.
    ///   - onActivity: Called after a handled key so the player can show its controls again.
    func phonePlayerKeyboardShortcuts(
        session: PhoneSession,
        isEnabled: Bool = true,
        onSubtitleSearch: (() -> Void)? = nil,
        onSave: (() -> Void)? = nil,
        onExport: (() -> Void)? = nil,
        onTrim: (() -> Void)? = nil,
        onDebugInfo: (() -> Void)? = nil,
        onSettings: (() -> Void)? = nil,
        onActivity: (() -> Void)? = nil
    ) -> some View {
        PhonePlayerKeyboardShortcutHost(
            content: self,
            session: session,
            isEnabled: isEnabled,
            onSubtitleSearch: onSubtitleSearch,
            onSave: onSave,
            onExport: onExport,
            onTrim: onTrim,
            onDebugInfo: onDebugInfo,
            onSettings: onSettings,
            onActivity: onActivity
        )
    }
}

private struct PhonePlayerKeyboardShortcutHost<Content: View>: View {
    private enum KeySeekDirection: Hashable {
        case backward
        case forward

        func delta(isAudioOnly: Bool) -> Double {
            let seconds = Double(SkipInterval.arrowKeys.seconds(for: PlayerKind(isAudioOnly: isAudioOnly)))
            return self == .backward ? -seconds : seconds
        }
    }

    let content: Content
    let session: PhoneSession
    let isEnabled: Bool
    let onSubtitleSearch: (() -> Void)?
    let onSave: (() -> Void)?
    let onExport: (() -> Void)?
    let onTrim: (() -> Void)?
    let onDebugInfo: (() -> Void)?
    let onSettings: (() -> Void)?
    let onActivity: (() -> Void)?

    @FocusState private var isFocused: Bool
    @State private var heldSeekDirections: Set<KeySeekDirection> = []
    @State private var heldFrameStepDirections: Set<FrameStepDirection> = []
    @State private var isKeySeeking = false
    @State private var isKeyFrameStepping = false
    @State private var pendingSeekTarget: Double?
    @State private var seekGeneration: UInt64 = 0
    @State private var comparisonBeforeBypass: VideoComparisonMode?

    private var player: MediaPlayer { session.player }

    var body: some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused($isFocused)
            .onAppear {
                if isEnabled { isFocused = true }
            }
            .onChange(of: isEnabled) { _, enabled in
                if enabled {
                    isFocused = true
                } else {
                    isFocused = false
                    cancelHeldInput()
                }
            }
            .onChange(of: isFocused) { _, focused in
                if !focused { cancelHeldInput() }
            }
            .onChange(of: session.discMenuOverlay == nil) { _, playerVisible in
                if playerVisible, isEnabled, !isFocused { isFocused = true }
            }
            .onDisappear {
                cancelHeldInput()
            }
            .onKeyPress(.space, phases: .down) { press in
                guard isEnabled, !session.isTrimming,
                      press.modifiers.intersection([.command, .option, .control]).isEmpty else {
                    return .ignored
                }
                if session.discMenuOverlay != nil { return sendDiscKey(.activate) }
                session.togglePlayPause()
                onActivity?()
                return .handled
            }
            .onKeyPress(.leftArrow, phases: [.down, .repeat, .up]) { press in
                guard isEnabled else { return .ignored }
                if shortcutModifiers(press) == [.command, .option] {
                    guard !session.isTrimming else { return .ignored }
                    if press.phase == .down { seekChapter(forward: false) }
                    return .handled
                }
                if session.discMenuOverlay != nil {
                    if press.phase != .up { session.discMenu.send(.left) }
                    return .handled
                }
                return handleArrowKeyPress(press, direction: .backward)
            }
            .onKeyPress(.rightArrow, phases: [.down, .repeat, .up]) { press in
                guard isEnabled else { return .ignored }
                if shortcutModifiers(press) == [.command, .option] {
                    guard !session.isTrimming else { return .ignored }
                    if press.phase == .down { seekChapter(forward: true) }
                    return .handled
                }
                if session.discMenuOverlay != nil {
                    if press.phase != .up { session.discMenu.send(.right) }
                    return .handled
                }
                return handleArrowKeyPress(press, direction: .forward)
            }
            .onKeyPress(.upArrow) {
                guard isEnabled else { return .ignored }
                return sendDiscKey(.up)
            }
            .onKeyPress(.downArrow) {
                guard isEnabled else { return .ignored }
                return sendDiscKey(.down)
            }
            .onKeyPress(.return) {
                guard isEnabled else { return .ignored }
                return sendDiscKey(.activate)
            }
            .onKeyPress(.escape) {
                // Escape is the remote's Return: up a DVD menu level, or close a Blu-ray pop-up.
                guard isEnabled, session.discMenu.can(.`return`) else { return .ignored }
                session.discMenu.send(.`return`)
                return .handled
            }
            .onKeyPress(characters: .decimalDigits, phases: .down) { press in
                // Digits pick numbered menu buttons (⌘-digits stay system shortcuts).
                guard isEnabled, session.discMenuOverlay != nil, press.modifiers.isEmpty,
                      let digit = Int(press.characters) else { return .ignored }
                session.discMenu.selectButton(number: digit == 0 ? 10 : digit)
                return .handled
            }
            .onKeyPress("m", phases: .down) { press in
                guard isEnabled, hasNoCommandShortcutModifiers(press) else { return .ignored }
                session.toggleMute()
                onActivity?()
                return .handled
            }
            .onKeyPress(",", phases: [.down, .repeat, .up]) { press in
                handleCommaKeyPress(press)
            }
            .onKeyPress(".", phases: [.down, .repeat, .up]) { press in
                handleFrameStepKeyPress(press, direction: .forward)
            }
            .onKeyPress("\\", phases: [.down, .repeat, .up]) { press in
                handleBypassKeyPress(press)
            }
            .onKeyPress("f", phases: .down) { press in
                guard isEnabled, isCommandShortcut(press), let onSubtitleSearch else { return .ignored }
                onSubtitleSearch()
                onActivity?()
                return .handled
            }
            .onKeyPress("g", phases: .down) { press in
                guard isEnabled, !session.subtitleSearch.matches.isEmpty else { return .ignored }
                if isShiftCommandShortcut(press) {
                    session.findPreviousSubtitleMatch()
                    onActivity?()
                    return .handled
                }
                if isCommandShortcut(press) {
                    session.findNextSubtitleMatch()
                    onActivity?()
                    return .handled
                }
                return .ignored
            }
            .onKeyPress("s", phases: .down) { press in
                if isEnabled, isShiftCommandShortcut(press), !session.isTrimming {
                    Task { await session.capture(to: .share) }
                    onActivity?()
                    return .handled
                }
                guard isEnabled, isCommandShortcut(press), let onSave else { return .ignored }
                onSave()
                onActivity?()
                return .handled
            }
            .onKeyPress("c", phases: .down) { press in
                guard isEnabled, shortcutModifiers(press) == [.command, .option], !session.isTrimming else { return .ignored }
                Task { await session.capture(to: .copy) }
                onActivity?()
                return .handled
            }
            .onKeyPress("e", phases: .down) { press in
                guard isEnabled, isCommandShortcut(press), let onExport else { return .ignored }
                onExport()
                onActivity?()
                return .handled
            }
            .onKeyPress("t", phases: .down) { press in
                guard isEnabled, isCommandShortcut(press), let onTrim else { return .ignored }
                onTrim()
                onActivity?()
                return .handled
            }
            .onKeyPress("i", phases: .down) { press in
                guard isEnabled, isCommandShortcut(press), let onDebugInfo else { return .ignored }
                onDebugInfo()
                onActivity?()
                return .handled
            }
            .onKeyPress(phases: .down) { press in
                handleAdditionalShortcut(press)
            }
    }

    private func handleAdditionalShortcut(_ press: KeyPress) -> KeyPress.Result {
        guard isEnabled, !session.isTrimming else { return .ignored }
        let modifiers = shortcutModifiers(press)
        let key = press.key.character.lowercased()
        if modifiers == [.command, .shift], key == "s" {
            Task { await session.capture(to: .share) }
            onActivity?()
            return .handled
        }
        if modifiers == [.command, .option], key == "c" {
            Task { await session.capture(to: .copy) }
            onActivity?()
            return .handled
        }
        if modifiers == [.command, .option], key == "l" {
            guard player.duration.isFinite, player.duration > 0 else { return .handled }
            session.toggleLoop()
            onActivity?()
            return .handled
        }
        let isAudioDelay = modifiers == [.command, .option]
        let isSubtitleDelay = modifiers == [.option, .shift]
        guard isAudioDelay || isSubtitleDelay else { return .ignored }
        if isSubtitleDelay, session.isAudioOnly {
            // Songs show lyrics in place of subtitles.
            let lyrics = session.lyrics
            switch key {
            case "=", "+": lyrics.setDelay(lyrics.delay + 0.1)
            case "-", "_": lyrics.setDelay(lyrics.delay - 0.1)
            case "0", ")": lyrics.setDelay(0)
            default: return .ignored
            }
            onActivity?()
            return .handled
        }
        switch key {
        case "=", "+":
            if isAudioDelay { session.adjustAudioDelay(by: 0.05) } else { session.adjustSubtitleDelay(by: 0.1) }
        case "-", "_":
            if isAudioDelay { session.adjustAudioDelay(by: -0.05) } else { session.adjustSubtitleDelay(by: -0.1) }
        case "0", ")":
            if isAudioDelay { session.audioDelay = 0 } else { session.subtitleDelay = 0 }
        default:
            return .ignored
        }
        onActivity?()
        return .handled
    }

    private func shortcutModifiers(_ press: KeyPress) -> EventModifiers {
        press.modifiers.intersection([.command, .option, .control, .shift])
    }

    private func seekChapter(forward: Bool) {
        let chapter = forward ? session.nextChapter : session.previousChapter
        guard let chapter else { return }
        Task { await session.seek(to: chapter) }
        onActivity?()
    }

    private func sendDiscKey(_ action: HDMVMenuAction) -> KeyPress.Result {
        guard session.discMenuOverlay != nil else { return .ignored }
        session.discMenu.send(action)
        return .handled
    }

    private func handleArrowKeyPress(_ press: KeyPress, direction: KeySeekDirection) -> KeyPress.Result {
        switch press.phase {
        case .down, .repeat:
            guard press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
                return .ignored
            }
            heldSeekDirections.insert(direction)
            stepKeySeek(by: direction.delta(isAudioOnly: session.isAudioOnly))
            onActivity?()
            return .handled
        case .up:
            guard heldSeekDirections.remove(direction) != nil else { return .ignored }
            if heldSeekDirections.isEmpty {
                endKeySeek()
            }
            return .handled
        default:
            return .ignored
        }
    }

    private func stepKeySeek(by delta: Double) {
        guard !session.isScrubbing, !session.isTrackpadScrubbing, !isKeyFrameStepping,
              !player.isSwitchingVideoTrack,
              player.duration > 0, player.duration.isFinite,
              player.state != .idle, player.state != .loading
        else { return }

        if session.airPlay.isActive {
            // The receiver plays the stream; the paused local player must not move. Each step seeks
            // the receiver, continuing from the last target while keys repeat.
            guard session.discMenu.allows(.timeSearch) else { return }
            let range = player.playbackRange
            let target = min(max((pendingSeekTarget ?? session.currentTime) + delta, range.lowerBound), range.upperBound)
            pendingSeekTarget = target
            seekGeneration &+= 1
            let generation = seekGeneration
            let session = session
            Task { @MainActor in
                await session.seek(to: target)
                if seekGeneration == generation { pendingSeekTarget = nil }
            }
            return
        }

        if !isKeySeeking {
            guard session.discMenu.allows(.timeSearch) else { return }
            isKeySeeking = true
            seekGeneration &+= 1
            player.startScrub()
        }

        let base = pendingSeekTarget ?? player.currentTime
        let range = player.playbackRange
        let target = min(max(base + delta, range.lowerBound), range.upperBound)
        pendingSeekTarget = target
        player.scrub(to: target)
    }

    private func endKeySeek() {
        guard isKeySeeking else { return }
        isKeySeeking = false
        let generation = seekGeneration
        let target = player
        Task { @MainActor in
            await target.endScrub()
            if seekGeneration == generation {
                pendingSeekTarget = nil
            }
        }
    }

    private func cancelKeySeekIfNeeded() {
        heldSeekDirections.removeAll()
        endKeySeek()
    }

    private func handleFrameStepKeyPress(
        _ press: KeyPress, direction: FrameStepDirection
    ) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        switch press.phase {
        case .down, .repeat:
            guard press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
                return .ignored
            }
            heldFrameStepDirections.insert(direction)
            stepKeyFrame(direction)
            onActivity?()
            return .handled
        case .up:
            guard heldFrameStepDirections.remove(direction) != nil else { return .ignored }
            if heldFrameStepDirections.isEmpty {
                endKeyFrameStep()
            }
            return .handled
        default:
            return .ignored
        }
    }

    private func stepKeyFrame(_ direction: FrameStepDirection) {
        // Frame stepping previews the local decoder, which isn't what a receiver is showing.
        guard !session.isScrubbing, !session.isTrackpadScrubbing, !isKeySeeking,
              !player.isSwitchingVideoTrack, !session.airPlay.isActive
        else { return }
        isKeyFrameStepping = true
        player.stepFramePreview(direction)
    }

    private func endKeyFrameStep() {
        guard isKeyFrameStepping else { return }
        isKeyFrameStepping = false
        let target = player
        Task { @MainActor in
            await target.endFrameStepPreview()
        }
    }

    private func cancelFrameStepIfNeeded() {
        heldFrameStepDirections.removeAll()
        endKeyFrameStep()
    }

    private func handleCommaKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        if press.modifiers.contains(.command) {
            guard press.phase == .down, isCommandShortcut(press), let onSettings else {
                return .ignored
            }
            onSettings()
            onActivity?()
            return .handled
        }
        return handleFrameStepKeyPress(press, direction: .backward)
    }

    private func handleBypassKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        switch press.phase {
        case .down:
            guard press.modifiers.intersection([.command, .option, .control]).isEmpty else {
                return .ignored
            }
            if comparisonBeforeBypass == nil {
                comparisonBeforeBypass = player.pictureAdjustments.comparison
                player.pictureAdjustments.comparison = .bypass
            }
        case .repeat:
            break
        case .up:
            cancelBypassIfNeeded()
        default:
            break
        }
        onActivity?()
        return .handled
    }

    private func cancelBypassIfNeeded() {
        guard let previous = comparisonBeforeBypass else { return }
        comparisonBeforeBypass = nil
        if player.pictureAdjustments.comparison == .bypass {
            player.pictureAdjustments.comparison = previous
        }
    }

    private func isCommandShortcut(_ press: KeyPress) -> Bool {
        press.modifiers.contains(.command)
            && press.modifiers.intersection([.shift, .option, .control]).isEmpty
    }

    private func isShiftCommandShortcut(_ press: KeyPress) -> Bool {
        shortcutModifiers(press) == [.command, .shift]
    }

    private func hasNoCommandShortcutModifiers(_ press: KeyPress) -> Bool {
        press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty
    }

    private func cancelHeldInput() {
        cancelKeySeekIfNeeded()
        cancelFrameStepIfNeeded()
        cancelBypassIfNeeded()
    }
}
