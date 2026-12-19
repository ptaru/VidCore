import SwiftUI
import VidCoreEngine

struct SubtitleSearchView: View {
    enum Presentation {
        case floatingCard
        case sheet

        static var platformDefault: Self {
            #if os(macOS)
            .floatingCard
            #else
            .sheet
            #endif
        }
    }

    @Bindable var viewModel: PlayerViewModel
    var maxCardHeight: CGFloat = 440
    var presentation: Presentation = .platformDefault

    var body: some View {
        switch presentation {
        case .floatingCard:
            SubtitleSearchContentView(viewModel: viewModel, showsCloseButton: true)
                .frame(height: maxCardHeight, alignment: .top)
                .playbackControlBackground(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        case .sheet:
            #if os(iOS)
            NavigationStack {
                SubtitleSearchContentView(viewModel: viewModel, showsCloseButton: false)
                    .navigationTitle("Search Subtitles")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") {
                                viewModel.closeSubtitleSearch()
                            }
                        }
                    }
            }
            #else
            SubtitleSearchContentView(viewModel: viewModel, showsCloseButton: true)
            #endif
        }
    }
}

private struct SubtitleSearchContentView: View {
    @Bindable var viewModel: PlayerViewModel
    let showsCloseButton: Bool
    @FocusState private var isFieldFocused: Bool
    @State private var scrollTargetID: Int?
    @State private var isFollowingNow = true
    @Namespace private var markerNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var search: SubtitleSearchModel { viewModel.subtitleSearch }
    private var searchableTracks: [SubtitleTrackInfo] { viewModel.player.searchableSubtitleTracks }
    private var range: ClosedRange<Double> { viewModel.player.playbackRange }
    private var duration: Double { max(0, range.upperBound - range.lowerBound) }
    private var activeDelay: Double {
        search.selectedTrackID.map { viewModel.player.subtitleDelay(forTrackID: $0) } ?? 0
    }

    var body: some View {
        @Bindable var searchModel = search
        let playbackPosition = search.playbackPosition(at: viewModel.currentTime, delay: activeDelay)
        let activeID: Int? = if case .active(let id) = playbackPosition { id } else { nil }

        VStack(spacing: 0) {
            searchHeader(searchModel: searchModel)

            if !searchableTracks.isEmpty {
                Divider()
                trackBar(playbackPosition: playbackPosition)
            }

            if search.isRecognizingOCR && !search.cues.isEmpty {
                Divider()
                ocrProgressStrip
            }

            if let progress = viewModel.player.speechSubtitleProgress,
                search.selectedTrackID != nil, search.selectedTrackID == viewModel.player.generatedSubtitleTrackID
            {
                Divider()
                generationStrip(progress)
            }

            Divider()

            resultsBody(activeID: activeID, playbackPosition: playbackPosition)
        }
        .onAppear {
            #if os(macOS)
            isFieldFocused = true
            #endif
            isFollowingNow = true
            scrollToNearestCueIfBrowsing()
        }
        .onChange(of: search.focusRequestToken) { _, _ in
            isFieldFocused = true
        }
        .onChange(of: isFieldFocused, initial: true) { _, focused in
            search.isFieldFocused = focused
        }
        .onDisappear { search.isFieldFocused = false }
        .onChange(of: playbackPosition) { _, newPosition in
            if isFollowingNow, search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let target = currentPlaybackScrollTarget(position: newPosition) {
                scrollTargetID = target
            }
        }
        .onChange(of: viewModel.player.generatedSubtitleCueCount) { _, _ in
            search.refreshGeneratedTrack(player: viewModel.player)
        }
        .onChange(of: viewModel.player.generatedSubtitleTrackID) { _, id in
            // Show the generated track as soon as it appears if the search has nothing better to show.
            if let id, search.cues.isEmpty || search.selectedTrackID == nil {
                search.selectTrack(id, player: viewModel.player, currentTime: viewModel.currentTime)
            }
        }
        .onChange(of: search.cues.count) { _, _ in
            if isFollowingNow {
                scrollToNearestCueIfBrowsing()
            }
        }
        .onChange(of: search.selectedMatchIndex) { _, newIndex in
            if let newIndex, search.matches.indices.contains(newIndex) {
                scrollTargetID = search.matches[newIndex].cue.id
            }
        }
        .onKeyPress(.escape) {
            viewModel.closeSubtitleSearch()
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !search.matches.isEmpty else { return .ignored }
            viewModel.findNextSubtitleMatch()
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !search.matches.isEmpty else { return .ignored }
            viewModel.findPreviousSubtitleMatch()
            return .handled
        }
        .onKeyPress(.return, phases: .down) { press in
            guard !search.matches.isEmpty else { return .ignored }
            if press.modifiers.contains(.shift) {
                viewModel.findPreviousSubtitleMatch()
            } else if let idx = search.selectedMatchIndex, search.matches.indices.contains(idx) {
                viewModel.seekToSubtitleCue(search.matches[idx].cue)
            } else {
                viewModel.findNextSubtitleMatch()
            }
            return .handled
        }
    }

    private func searchHeader(searchModel: SubtitleSearchModel) -> some View {
        @Bindable var model = searchModel
        #if os(iOS)
        let buttonSize: CGFloat = 28
        #else
        let buttonSize: CGFloat = 22
        #endif
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("Search subtitles…", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isFieldFocused)
                .onSubmit {
                    if let idx = search.selectedMatchIndex, search.matches.indices.contains(idx) {
                        viewModel.seekToSubtitleCue(search.matches[idx].cue)
                    } else {
                        viewModel.findNextSubtitleMatch()
                    }
                }

            statusBadge

            if !search.query.isEmpty {
                Button {
                    search.query = ""
                    isFieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear Search")
                .accessibilityLabel("Clear Search")
            }

            HStack(spacing: 2) {
                Button {
                    viewModel.findPreviousSubtitleMatch()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(search.matches.isEmpty)
                .help("Previous Match (⇧⌘G)")
                .accessibilityLabel("Previous Match")

                Button {
                    viewModel.findNextSubtitleMatch()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(search.matches.isEmpty)
                .help("Next Match (⌘G)")
                .accessibilityLabel("Next Match")
            }

            if showsCloseButton {
                Button {
                    viewModel.closeSubtitleSearch()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
                .accessibilityLabel("Close")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let label: String = if search.matches.isEmpty {
                "0"
            } else if let idx = search.selectedMatchIndex {
                "\(idx + 1) / \(search.matches.count)"
            } else {
                "\(search.matches.count)"
            }
            Text(label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(search.matches.isEmpty ? .tertiary : .secondary)
        } else if !search.cues.isEmpty {
            Text("\(search.cues.count) lines")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }

    private func trackBar(playbackPosition: SubtitlePlaybackPosition?) -> some View {
        HStack(spacing: 8) {
            if searchableTracks.count > 1 {
                Menu {
                    Picker("Subtitle Track", selection: Binding(
                        get: { search.selectedTrackID ?? searchableTracks.first?.id ?? 0 },
                        set: { newID in
                            search.selectTrack(newID, player: viewModel.player, currentTime: viewModel.currentTime)
                        }
                    )) {
                        ForEach(searchableTracks) { track in
                            Text(track.displayName).tag(track.id)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "captions.bubble")
                            .font(.caption)
                        Text(selectedTrackName)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: false, vertical: true)
            } else if let only = searchableTracks.first {
                Label(only.displayName, systemImage: "captions.bubble")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !search.cues.isEmpty {
                Button {
                    isFollowingNow = true
                    if let target = currentPlaybackScrollTarget(position: playbackPosition) {
                        scrollTargetID = target
                    }
                } label: {
                    Text("Now")
                        .font(.caption.weight(isFollowingNow ? .semibold : .medium))
                        .foregroundStyle(isFollowingNow ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            isFollowingNow ? Color.accentColor.opacity(0.16) : .clear,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .animation(.easeInOut(duration: 0.15), value: isFollowingNow)
                .help(isFollowingNow ? "Following playback (scroll to pause)" : "Jump to current playback position and follow")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var selectedTrackName: String {
        if let id = search.selectedTrackID,
           let track = searchableTracks.first(where: { $0.id == id }) {
            return track.displayName
        }
        return searchableTracks.first?.displayName ?? "Subtitles"
    }

    /// Shown while the selected track is still being generated: results grow as it goes.
    private func generationStrip(_ progress: SpeechSubtitleProgress) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(progress.followsPlayhead
                ? "Transcribing around the playhead · only heard parts are searchable"
                : "\(progress.notice.detail) · results grow as it goes")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Stop") {
                viewModel.player.cancelSubtitleGeneration()
            }
            .buttonStyle(.plain)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var ocrProgressStrip: some View {
        HStack(spacing: 8) {
            if let progress = search.ocrProgress, progress.total > 0 {
                ProgressView(value: Double(progress.completed), total: Double(progress.total))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                Text("Recognising… \(progress.completed)/\(progress.total)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.small)
                Text("Recognising subtitles…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
            }
            Button("Cancel") {
                search.cancelOCR(player: viewModel.player)
            }
            .buttonStyle(.plain)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func resultsBody(activeID: Int?, playbackPosition: SubtitlePlaybackPosition?) -> some View {
        if search.isLoading {
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Indexing subtitles…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        } else if search.isRecognizingOCR && search.cues.isEmpty {
            VStack(spacing: 10) {
                if let progress = search.ocrProgress, progress.total > 0 {
                    ProgressView(value: Double(progress.completed), total: Double(progress.total))
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(maxWidth: 200)
                    Text("Recognising subtitles… \(progress.completed) / \(progress.total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                        .controlSize(.small)
                    Text("Extracting subtitle images…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Cancel") {
                    search.cancelOCR(player: viewModel.player)
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        } else if let cost = search.pendingOCRCost {
            ocrPromptView(cost: cost)
        } else if let error = search.errorMessage {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        } else if searchableTracks.isEmpty {
            emptyTracksView
        } else if !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && search.matches.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "text.magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text("No matches for “\(search.query.trimmingCharacters(in: .whitespacesAndNewlines))”")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        } else if search.cues.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "captions.bubble")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text(viewModel.player.isGeneratingSubtitles
                    && search.selectedTrackID == viewModel.player.generatedSubtitleTrackID
                    ? "Nothing heard yet. Lines appear here as speech is transcribed."
                    : "This subtitle track has no dialogue lines.")
                    .multilineTextAlignment(.center)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        } else {
            resultsList(activeID: activeID, playbackPosition: playbackPosition)
        }
    }

    private func ocrPromptView(cost: SubtitleOCRReadCost) -> some View {
        let isSlow: Bool = if case .slowScan = cost { true } else { false }
        let detail: String = switch cost {
        case .fast:
            "Recognise text on-device so you can search and jump through these bitmap subtitles. Results are cached for next time."
        case .slowScan(let reason):
            "\(reason) Recognised text is cached for next time."
        }
        return VStack(spacing: 10) {
            Image(systemName: isSlow ? "exclamationmark.triangle" : "text.viewfinder")
                .font(.title3)
                .foregroundStyle(isSlow ? AnyShapeStyle(.yellow) : AnyShapeStyle(.secondary))
            Text("Bitmap Subtitles")
                .font(.caption.weight(.semibold))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
            Button(isSlow ? "Scan & Recognise" : "Recognise Subtitles") {
                search.startOCR(player: viewModel.player, currentTime: viewModel.currentTime)
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private var emptyTracksView: some View {
        VStack(spacing: 10) {
            Image(systemName: "captions.bubble")
                .font(.title3)
                .foregroundStyle(.tertiary)
            Text("No subtitle tracks")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Add Subtitle Files…") {
                Task { await viewModel.openExternalSubtitleFiles() }
            }
            .controlSize(.small)
            .disabled(!viewModel.player.canSwitchTracks || viewModel.player.isLoadingExternalSubtitles)
            if viewModel.player.isGeneratingSubtitles {
                // Around the playhead nothing may be heard yet; say so rather than "no subtitles".
                Text("Generating subtitles from speech…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if viewModel.player.canGenerateSubtitles {
                Button("Generate from Speech") {
                    SpeechSubtitleSettings.generate(with: viewModel.player)
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private func resultsList(activeID: Int?, playbackPosition: SubtitlePlaybackPosition?) -> some View {
        let delay = activeDelay
        let showingMatches = !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let matchPosition: SubtitlePlaybackPosition? = showingMatches
            ? SubtitleSearch.playbackPosition(in: search.matchCues, at: viewModel.currentTime - delay)
            : nil
        let effectivePosition = showingMatches ? matchPosition : playbackPosition

        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if showingMatches {
                        let lastID = search.matches.last?.cue.id
                        ForEach(search.matches) { match in
                            let index = search.matchIndices[match.id]
                            SubtitleSearchResultRow(
                                cue: match.cue,
                                highlightRanges: match.ranges,
                                displayTime: match.cue.startTime + delay - range.lowerBound,
                                duration: duration,
                                isSelected: search.selectedMatchIndex == index,
                                isCurrentlyPlaying: match.cue.id == activeID
                            ) {
                                search.selectedMatchIndex = index
                                viewModel.seekToSubtitleCue(match.cue)
                            }
                            .overlay(alignment: .top) {
                                if case .between(let beforeID) = matchPosition, beforeID == match.cue.id {
                                    playheadLine
                                        .offset(y: index == 0 ? 0 : -1)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if case .between(nil) = matchPosition, match.cue.id == lastID {
                                    playheadLine
                                        .offset(y: 1)
                                }
                            }
                            .id(match.cue.id)
                        }
                    } else {
                        let lastID = search.cues.last?.id
                        ForEach(search.cues) { cue in
                            SubtitleSearchResultRow(
                                cue: cue,
                                highlightRanges: [],
                                displayTime: cue.startTime + delay - range.lowerBound,
                                duration: duration,
                                isSelected: false,
                                isCurrentlyPlaying: cue.id == activeID
                            ) {
                                viewModel.seekToSubtitleCue(cue)
                            }
                            .overlay(alignment: .top) {
                                if case .between(let beforeID) = playbackPosition, beforeID == cue.id {
                                    playheadLine
                                        .offset(y: cue.id == search.cues.first?.id ? 0 : -1)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if case .between(nil) = playbackPosition, cue.id == lastID {
                                    playheadLine
                                        .offset(y: 1)
                                }
                            }
                            .id(cue.id)
                        }
                    }
                }
                .padding(6)
                .animation(
                    reduceMotion
                        ? .easeInOut(duration: 0.15)
                        : .spring(response: 0.28, dampingFraction: 0.86),
                    value: effectivePosition
                )
            }
            .modifier(UserScrollDetector {
                if isFollowingNow {
                    isFollowingNow = false
                }
            })
            .onChange(of: scrollTargetID) { _, target in
                guard let target else { return }
                withAnimation(.easeInOut(duration: 0.15)) {
                    proxy.scrollTo(target, anchor: .center)
                }
                scrollTargetID = nil
            }
        }
    }

    private var playheadLine: some View {
        Capsule()
            .fill(Color.accentColor.opacity(0.85))
            .frame(height: 1.5)
            .padding(.horizontal, 8)
            .allowsHitTesting(false)
            .matchedGeometryEffect(id: "playheadMarker", in: markerNamespace)
            .transition(.opacity)
    }

    private func currentPlaybackScrollTarget(position: SubtitlePlaybackPosition?) -> Int? {
        switch position {
        case .active(let id): id
        case .between(let beforeID): beforeID ?? search.cues.last?.id
        case nil: search.nearestCueID(to: viewModel.currentTime, delay: activeDelay)
        }
    }

    private func scrollToNearestCueIfBrowsing() {
        guard search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let position = search.playbackPosition(at: viewModel.currentTime, delay: activeDelay)
        if let target = currentPlaybackScrollTarget(position: position) {
            scrollTargetID = target
        }
    }
}

private struct UserScrollDetector: ViewModifier {
    let onUserScroll: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            content.onScrollPhaseChange { _, newPhase in
                if newPhase == .interacting {
                    onUserScroll()
                }
            }
        } else {
            content
        }
    }
}

private struct SubtitleSearchResultRow: View {
    let cue: SubtitleSearchCue
    let highlightRanges: [Range<String.Index>]
    let displayTime: Double
    let duration: Double
    let isSelected: Bool
    let isCurrentlyPlaying: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Text(TimelineAnchor.formatTime(max(0, displayTime), duration: duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isCurrentlyPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .padding(.top, 2)

                Text(attributedCueText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.accentColor.opacity(0.24)
        }
        if isHovering {
            return Color.primary.opacity(0.08)
        }
        if isCurrentlyPlaying {
            return Color.primary.opacity(0.05)
        }
        return .clear
    }

    private var attributedCueText: AttributedString {
        if highlightRanges.isEmpty {
            return AttributedString(cue.text)
        }
        let source = cue.searchableText
        var attributed = AttributedString(source)
        for range in highlightRanges {
            if let lower = AttributedString.Index(range.lowerBound, within: attributed),
               let upper = AttributedString.Index(range.upperBound, within: attributed) {
                attributed[lower..<upper].font = .system(size: 12.5, weight: .semibold)
                attributed[lower..<upper].backgroundColor = .accentColor.opacity(0.32)
            }
        }
        return attributed
    }
}
