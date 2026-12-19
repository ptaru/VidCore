import Foundation
import Observation
import VidCoreEngine

@Observable
@MainActor
final class SubtitleSearchModel {
    var isPresented = false
    /// Incremented on every open request so Cmd+F re-focuses the search field even when already open.
    var focusRequestToken = 0
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            matches = []
            selectedMatchIndex = nil
            recomputeMatches(anchorTime: lastAnchorTime, debounce: true)
        }
    }
    var selectedTrackID: Int?
    private(set) var cues: [SubtitleSearchCue] = [] { didSet { searchTask?.cancel() } }
    private(set) var matches: [SubtitleSearchMatch] = [] {
        didSet {
            matchCues = matches.map(\.cue)
            matchIndices = Dictionary(uniqueKeysWithValues: matches.enumerated().map { ($0.element.id, $0.offset) })
        }
    }
    private(set) var matchCues: [SubtitleSearchCue] = []
    private(set) var matchIndices: [Int: Int] = [:]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    var selectedMatchIndex: Int?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var pendingOCRCost: SubtitleOCRReadCost?
    private(set) var isRecognizingOCR = false
    private(set) var ocrProgress: (completed: Int, total: Int)?

    @ObservationIgnored var isPointerOverPanel = false
    /// Mirrors the search field's focus so player shortcuts work while the panel is open but not being typed in.
    @ObservationIgnored var isFieldFocused = false
    @ObservationIgnored private var cueCache: [Int: [SubtitleSearchCue]] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var lastAnchorTime: Double = 0

    func open(player: MediaPlayer, currentTime: Double) {
        lastAnchorTime = currentTime
        if !isPresented { recomputeMatches(anchorTime: currentTime) }
        isPresented = true
        focusRequestToken &+= 1
        refreshTracksIfNeeded(player: player, currentTime: currentTime)
    }

    func close() {
        searchTask?.cancel()
        isPresented = false
        isFieldFocused = false
        isPointerOverPanel = false
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        isRecognizingOCR = false
    }

    func reset() {
        loadTask?.cancel()
        loadTask = nil
        searchTask?.cancel()
        isPresented = false
        isPointerOverPanel = false
        isLoading = false
        isRecognizingOCR = false
        ocrProgress = nil
        pendingOCRCost = nil
        errorMessage = nil
        query = ""
        selectedTrackID = nil
        cues = []
        matches = []
        selectedMatchIndex = nil
        cueCache.removeAll()
    }

    func refreshTracksIfNeeded(player: MediaPlayer, currentTime: Double) {
        lastAnchorTime = currentTime
        let searchable = player.searchableSubtitleTracks
        guard !searchable.isEmpty else {
            selectedTrackID = nil
            cues = []
            matches = []
            selectedMatchIndex = nil
            isLoading = false
            errorMessage = nil
            return
        }

        if let current = selectedTrackID, searchable.contains(where: { $0.id == current }) {
            if cues.isEmpty && !isLoading && !isRecognizingOCR && pendingOCRCost == nil {
                selectTrack(current, player: player, currentTime: currentTime)
            }
            return
        }

        let preferredID = defaultTrackID(for: player, searchable: searchable)
        if let preferredID {
            selectTrack(preferredID, player: player, currentTime: currentTime)
        }
    }

    func selectTrack(_ trackID: Int, player: MediaPlayer, currentTime: Double) {
        lastAnchorTime = currentTime
        selectedTrackID = trackID
        errorMessage = nil
        pendingOCRCost = nil
        isRecognizingOCR = false
        ocrProgress = nil
        loadTask?.cancel()
        loadTask = nil

        if let cached = cueCache[trackID] {
            isLoading = false
            cues = cached
            recomputeMatches(anchorTime: currentTime)
            return
        }

        let isBitmap = player.searchableSubtitleTracks.first(where: { $0.id == trackID })?.isBitmap == true
        if isBitmap {
            if let diskCached = player.cachedOCRSubtitleCues(forTrackID: trackID) {
                cueCache[trackID] = diskCached
                isLoading = false
                cues = diskCached
                recomputeMatches(anchorTime: currentTime)
                return
            }
            cues = []
            matches = []
            selectedMatchIndex = nil
            isLoading = true
            loadTask = Task { [weak self] in
                let cost = await player.subtitleOCRReadCost(forTrackID: trackID)
                guard !Task.isCancelled, let self, self.selectedTrackID == trackID else { return }
                self.isLoading = false
                self.pendingOCRCost = cost
            }
            return
        }

        cues = []
        matches = []
        selectedMatchIndex = nil
        isLoading = true

        loadTask = Task { [weak self] in
            do {
                let extracted = try await player.extractSubtitleSearchCues(forTrackID: trackID)
                guard !Task.isCancelled, let self, self.selectedTrackID == trackID else { return }
                self.cueCache[trackID] = extracted
                self.cues = extracted
                self.isLoading = false
                self.recomputeMatches(anchorTime: currentTime)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.selectedTrackID == trackID else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Re-reads the generated track as generation adds to it, keeping the selected match where it was.
    func refreshGeneratedTrack(player: MediaPlayer) {
        guard let trackID = player.generatedSubtitleTrackID else { return }
        cueCache[trackID] = nil
        guard selectedTrackID == trackID, !isLoading else { return }
        let selectedStart = selectedMatchIndex.flatMap { matches.indices.contains($0) ? matches[$0].cue.startTime : nil }
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let extracted = try? await player.extractSubtitleSearchCues(forTrackID: trackID),
                !Task.isCancelled, let self, self.selectedTrackID == trackID
            else { return }
            self.cueCache[trackID] = extracted
            self.cues = extracted
            self.recomputeMatches(anchorTime: self.lastAnchorTime, preserving: selectedStart)
        }
    }

    func startOCR(player: MediaPlayer, currentTime: Double) {
        guard let trackID = selectedTrackID, !isRecognizingOCR else { return }
        lastAnchorTime = currentTime
        pendingOCRCost = nil
        errorMessage = nil
        isRecognizingOCR = true
        ocrProgress = nil
        loadTask?.cancel()

        loadTask = Task { [weak self] in
            do {
                for try await progress in player.recognizeBitmapSubtitleCues(forTrackID: trackID) {
                    guard !Task.isCancelled, let self, self.selectedTrackID == trackID else { return }
                    self.ocrProgress = (progress.completed, progress.total)
                    self.cues = progress.cues
                    self.recomputeMatches(anchorTime: self.lastAnchorTime, debounce: !progress.isFinished)
                    if progress.isFinished {
                        self.cueCache[trackID] = progress.cues
                        self.isRecognizingOCR = false
                        self.ocrProgress = nil
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.selectedTrackID == trackID else { return }
                self.isRecognizingOCR = false
                self.ocrProgress = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelOCR(player: MediaPlayer) {
        loadTask?.cancel()
        loadTask = nil
        isRecognizingOCR = false
        ocrProgress = nil
        if cues.isEmpty, let trackID = selectedTrackID {
            Task { [weak self] in
                let cost = await player.subtitleOCRReadCost(forTrackID: trackID)
                guard let self, self.selectedTrackID == trackID, self.cues.isEmpty, !self.isRecognizingOCR else { return }
                self.pendingOCRCost = cost
            }
        }
    }

    func stepMatch(_ delta: Int) -> SubtitleSearchCue? {
        guard !matches.isEmpty else { return nil }
        let count = matches.count
        let next: Int
        if let current = selectedMatchIndex {
            next = (current + delta % count + count) % count
        } else {
            next = delta >= 0 ? 0 : count - 1
        }
        selectedMatchIndex = next
        return matches[next].cue
    }

    func playbackPosition(at currentTime: Double, delay: Double) -> SubtitlePlaybackPosition? {
        SubtitleSearch.playbackPosition(in: cues, at: currentTime - delay)
    }

    func activeCueID(at currentTime: Double, delay: Double) -> Int? {
        guard case .active(let id) = playbackPosition(at: currentTime, delay: delay) else { return nil }
        return id
    }

    func nearestCueID(to currentTime: Double, delay: Double) -> Int? {
        guard let index = SubtitleSearch.nearestCueIndex(in: cues, to: currentTime - delay) else { return nil }
        return cues[index].id
    }

    func seekTime(for cue: SubtitleSearchCue, delay: Double, playbackRange: ClosedRange<Double>) -> Double {
        min(max(cue.startTime + delay, playbackRange.lowerBound), playbackRange.upperBound)
    }

    private func recomputeMatches(anchorTime: Double, debounce: Bool = false, preserving start: Double? = nil) {
        searchTask?.cancel()
        guard !query.isEmpty, !cues.isEmpty else {
            matches = []
            selectedMatchIndex = nil
            return
        }
        searchTask = Task { [weak self, query, cues] in
            if debounce {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            let results = await Self.search(query, cues)
            guard !Task.isCancelled, let self else { return }
            matches = results
            selectedMatchIndex = start.flatMap { time in
                results.firstIndex { abs($0.cue.startTime - time) < 0.01 }
            } ?? SubtitleSearch.nearestCueIndex(in: matchCues, to: anchorTime)
        }
    }

    @concurrent private static func search(_ query: String, _ cues: [SubtitleSearchCue]) async -> [SubtitleSearchMatch] {
        var results: [SubtitleSearchMatch] = []
        for offset in stride(from: 0, to: cues.count, by: 256) {
            guard !Task.isCancelled else { return [] }
            let batch = cues[offset..<min(offset + 256, cues.count)]
            results += SubtitleSearch.search(query, in: Array(batch))
        }
        return results
    }

    private func defaultTrackID(for player: MediaPlayer, searchable: [SubtitleTrackInfo]) -> Int? {
        let all = player.subtitleTracks
        let textTracks = searchable.filter { !$0.isBitmap }
        if all.indices.contains(player.selectedSubtitleTrackIndex) {
            let id = all[player.selectedSubtitleTrackIndex].id
            if textTracks.contains(where: { $0.id == id }) { return id }
        }
        if all.indices.contains(player.selectedSecondarySubtitleTrackIndex) {
            let id = all[player.selectedSecondarySubtitleTrackIndex].id
            if textTracks.contains(where: { $0.id == id }) { return id }
        }
        if let firstText = textTracks.first?.id {
            return firstText
        }
        if all.indices.contains(player.selectedSubtitleTrackIndex) {
            let id = all[player.selectedSubtitleTrackIndex].id
            if searchable.contains(where: { $0.id == id }) { return id }
        }
        if all.indices.contains(player.selectedSecondarySubtitleTrackIndex) {
            let id = all[player.selectedSecondarySubtitleTrackIndex].id
            if searchable.contains(where: { $0.id == id }) { return id }
        }
        return searchable.first?.id
    }
}
