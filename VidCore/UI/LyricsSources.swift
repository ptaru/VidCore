import MediaCore
import SwiftUI
import UniformTypeIdentifiers
import VidCoreEngine

struct LyricsSettingsSection: View {
    static let key = "fetchSynchronisedLyrics"
    static let romaniseKey = "romaniseLyrics"
    @AppStorage(Self.romaniseKey) private var romanises = false
    @State private var clearFailed = false
    @Binding var enabled: Bool
    /// Shows the Add-ons settings, where separation models are downloaded; nil where there is no such tab.
    var openAddOns: (() -> Void)?

    var body: some View {
        Section {
            Toggle("Fetch synchronised lyrics", isOn: $enabled)
            Toggle(isOn: $romanises) {
                Text("Show romanised lyrics")
                Text("Adds the pronunciation in Latin letters below Indian-language, Korean, Japanese and Chinese lyrics.")
            }
            StemSeparationSettings(openAddOns: openAddOns)
            Button("Clear Cached Lyrics") {
                Task {
                    do { try await LyricsClient.shared.clearCache() }
                    catch { clearFailed = true }
                }
            }
            .alert("Couldn’t clear cached lyrics", isPresented: $clearFailed) {
                Button("OK", role: .cancel) {}
            }
        } header: {
            Text("Karaoke")
        } footer: {
            Text("Stem separation splits songs with a Core ML model so vocals can be turned down with the karaoke button or in the audio panel. VidCore checks sidecar files first, then embedded lyrics, even when online lookup is off. Online results are saved for offline playback. If enabled and no lyrics are available locally, VidCore sends the song’s title, artist, album (if available) and duration to LRCLIB. No audio or file paths are sent.")
        }
    }
}

@MainActor @Observable
final class PlaybackLyrics {
    private(set) var sources: [LyricsSource] = []
    private(set) var selected: LyricsSource.ID? {
        didSet { delay = song.map(delays.delay(for:)) ?? 0 }
    }
    /// Seconds the selected lyrics are shown late; negative shows them early.
    private(set) var delay = 0.0
    @ObservationIgnored private let delays: LyricsDelayStore

    init(delays: LyricsDelayStore = LyricsDelayStore()) { self.delays = delays }

    var hidden = false
    /// Content height the Mac window has to grow to before lyrics fit; nil when they already do.
    var heightNeeded: Double?
    var picking = false
    var loading = true
    var fetching = false
    var lookupFailed = false
    var manualLookup: UUID?
    /// Other LRCLIB matches; nil until searched.
    var alternatives: [LyricsCandidate]?
    var searching = false
    var searchFailed = false
    /// The typed search, shown once Find Other Matches hasn't helped.
    var manual: ManualSearch?
    private(set) var generation = UUID()
    private(set) var decoderID: ObjectIdentifier?

    struct ManualSearch {
        var text: String
        var searching = false
        var failed = false
        var results: [LyricsCandidate]?
    }

    var song: SongLyrics? {
        guard let source = sources.first(where: { $0.id == selected }) else { return nil }
        if case .instrumental = source.song { return nil }
        return source.song
    }
    var visible: Bool { song != nil && !hidden }
    /// Plain text has no timing to correct.
    var canDelay: Bool {
        if case .timed = song { true } else { false }
    }

    func setDelay(_ value: Double) {
        guard canDelay, let song else { return }
        // Rounding also turns a step back to the start into exactly zero.
        delay = min(60, max(-60, (value * 10).rounded() / 10))
        delays.set(delay, for: song)
    }

    func reset(for decoder: ObjectIdentifier?) {
        decoderID = decoder
        generation = UUID()
        sources = []
        selected = nil
        manualLookup = nil
        alternatives = nil
        searching = false
        searchFailed = false
        manual = nil
        loading = true
        fetching = false
        lookupFailed = false
    }

    func discovered(_ local: [LyricsSource]) {
        // A file chosen during discovery stays selected.
        for source in local where !sources.contains(where: { $0.id == source.id }) {
            sources.append(source)
        }
        if selected == nil { selected = sources.first?.id }
        loading = false
    }

    func select(_ source: LyricsSource) {
        sources.removeAll { $0.id == source.id }
        sources.append(source)
        show(source.id)
    }

    func show(_ id: LyricsSource.ID) {
        selected = id
        hidden = false
    }

    func choose(_ candidate: LyricsCandidate) {
        select(LyricsSource(id: .candidate(candidate.id), title: "LRCLIB · \(candidate.title)",
                            song: .timed(candidate.lyrics)))
    }

    func addOnline(_ result: SynchronisedLyrics, replacing previous: LyricsSource.ID?) {
        let online = LyricsSource(id: .online, title: "LRCLIB", song: .timed(result))
        sources.append(online)
        // A later user selection wins over an outstanding network request.
        if selected == previous {
            selected = .online
            if manualLookup != nil { hidden = false }
        }
    }
}

struct LyricsSourcesForm: View {
    let lyrics: PlaybackLyrics
    /// Nil without a title, artist and a usable duration.
    let track: LyricsTrack?
    let duration: Double
    @State private var picking = false
    @State private var manualRequest: UUID?
    @FocusState private var typing: Bool
    private var canLookUp: Bool { track != nil }
    private var canFetch: Bool {
        !lyrics.fetching && !lyrics.lookupFailed && !lyrics.sources.contains { $0.id == .online }
    }
    @AppStorage(LyricsSettingsSection.key) private var automatic = false
    @AppStorage(LyricsSettingsSection.romaniseKey) private var romanises = false

    private static let manualRow = "manual search"

    var body: some View {
        ScrollViewReader { scroll in
            form
                // The box and its results open below the panel's visible part.
                .onChange(of: lyrics.manual != nil) { _, shown in
                    if shown { revealManualSearch(scroll, focus: true) }
                }
                .onChange(of: lyrics.manual?.results?.count) { _, count in
                    if count != nil { revealManualSearch(scroll, focus: false) }
                }
        }
        .modifier(LyricsImporter(lyrics: lyrics, picking: $picking))
    }

    private func revealManualSearch(_ scroll: ScrollViewProxy, focus: Bool) {
        // New rows must be laid out before scrolling to them, and the field on screen before it can focus.
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            withAnimation(.easeInOut(duration: 0.25)) { scroll.scrollTo(Self.manualRow, anchor: .top) }
            guard focus else { return }
            try? await Task.sleep(for: .milliseconds(300))
            typing = true
        }
    }

    private var form: some View {
        Form {
            Section("Lyrics") {
                if lyrics.loading {
                    ProgressView("Looking for lyrics…")
                } else if lyrics.sources.isEmpty {
                    Text("No lyrics loaded").foregroundStyle(.secondary)
                }
                ForEach(lyrics.sources) { source in
                    sourceRow(source)
                }
                if lyrics.song != nil {
                    Toggle("Show lyrics", isOn: Binding(
                        get: { lyrics.visible }, set: { lyrics.hidden = !$0 }
                    ))
                    if lyrics.song?.canRomanise == true {
                        Toggle("Show romanised lyrics", isOn: $romanises)
                    }
                }
                Button { picking = true } label: {
                    IconRowLabel("Open Lyrics File…", systemImage: "plus.circle")
                }
            }
            if lyrics.canDelay {
                Section {
                    TrackDelayRow(
                        title: "Lyrics Delay",
                        delay: Binding(get: { lyrics.delay }, set: { lyrics.setDelay($0) }),
                        step: 0.1,
                        adjust: { lyrics.setDelay(lyrics.delay + $0) }
                    )
                    Button("Reset Delay") { lyrics.setDelay(0) }
                        .disabled(lyrics.delay == 0)
                } header: {
                    Text("Timing")
                } footer: {
                    Text("Increase the delay if the words appear too early. VidCore remembers it for these lyrics.")
                }
            }
            Section {
                Toggle("Fetch automatically", isOn: $automatic)
                if lyrics.fetching {
                    ProgressView("Looking up lyrics…")
                } else if !canLookUp {
                    Text("Lookup needs a title, artist and a duration between 1 second and 1 hour.")
                        .foregroundStyle(.secondary)
                    if lyrics.manual == nil { manualButton }
                }
                if canLookUp {
                    if let alternatives = lyrics.alternatives {
                        if alternatives.isEmpty {
                            Text("No other synchronised lyrics found.").foregroundStyle(.secondary)
                        }
                        ForEach(alternatives) { candidateRow($0) }
                        if lyrics.manual == nil { manualButton.fullWidthRowSeparator(canFetch) }
                    } else if lyrics.searching {
                        ProgressView("Searching LRCLIB…")
                    } else {
                        // Other matches take the place of a failed exact lookup.
                        if lyrics.lookupFailed, !lyrics.searchFailed {
                            Text("Couldn’t retrieve matching synchronised lyrics.").foregroundStyle(.secondary)
                        }
                        if lyrics.searchFailed {
                            Text("Couldn’t reach LRCLIB.").foregroundStyle(.secondary)
                        }
                        Button(action: search) {
                            IconRowLabel(lyrics.searchFailed ? "Search Again" : "Find Other Matches", systemImage: "magnifyingglass")
                        }
                        .disabled(lyrics.loading)
                        .fullWidthRowSeparator(canFetch)
                    }
                    if canFetch {
                        Button { lyrics.manualLookup = UUID() } label: {
                            IconRowLabel("Fetch from LRCLIB", systemImage: "arrow.down.circle")
                        }
                        .disabled(lyrics.loading)
                    }
                }
            } header: {
                Text("Online lyrics")
            } footer: {
                Text("Automatic lookup applies to all songs without local lyrics. If no cached match exists, VidCore sends the title, artist, album (if available) and duration to LRCLIB. Finding other matches sends the title and artist.")
            }
            if lyrics.manual != nil { manualSection }
        }
    }

    private var manualButton: some View {
        Button(action: openManualSearch) {
            IconRowLabel("Search Manually", systemImage: "character.cursor.ibeam")
        }
        .disabled(lyrics.loading)
    }

    @ViewBuilder
    private var manualSection: some View {
        let manual = lyrics.manual
        Section {
            HStack {
                TextField("Search LRCLIB", text: Binding(
                    get: { lyrics.manual?.text ?? "" }, set: { lyrics.manual?.text = $0 }
                ), prompt: Text("Title, artist or lyrics"))
                    .labelsHidden()
                    .focused($typing)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit(searchManually)
                Button("Search", systemImage: "magnifyingglass", action: searchManually)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(LyricsCandidate.searchURL(for: manual?.text ?? "") == nil || manual?.searching == true)
            }
            .id(Self.manualRow)
            if manual?.searching == true {
                ProgressView("Searching LRCLIB…")
            } else if manual?.failed == true {
                Text("Couldn’t reach LRCLIB.").foregroundStyle(.secondary)
            } else if let results = manual?.results {
                if results.isEmpty {
                    Text("No synchronised lyrics found. Try fewer words or another spelling.").foregroundStyle(.secondary)
                }
                ForEach(results) { candidateRow($0) }
            }
        } header: {
            Text("Manual search")
        } footer: {
            Text("Results closest to this song’s length come first. Only the text you type is sent to LRCLIB.")
        }
    }

    private func openManualSearch() {
        lyrics.manual = .init(text: track?.searchText ?? "")
    }

    private func searchManually() {
        guard let text = lyrics.manual?.text, LyricsCandidate.searchURL(for: text) != nil else { return }
        let generation = lyrics.generation, request = UUID()
        manualRequest = request
        lyrics.manual?.searching = true
        lyrics.manual?.failed = false
        Task {
            let results = await LyricsClient.shared.search(text: text, duration: duration)
            // A newer search or another song replaces this one.
            guard generation == lyrics.generation, manualRequest == request else { return }
            lyrics.manual?.searching = false
            lyrics.manual?.failed = results == nil
            lyrics.manual?.results = results
        }
    }

    private func search() {
        guard let track else { return }
        let generation = lyrics.generation
        lyrics.searching = true
        lyrics.searchFailed = false
        Task {
            let results = await LyricsClient.shared.search(track)
            guard generation == lyrics.generation else { return }
            lyrics.searching = false
            guard let results else { lyrics.searchFailed = true; return }
            lyrics.alternatives = results
            // Nothing to choose from, so go straight to typing.
            if results.isEmpty, lyrics.manual == nil { openManualSearch() }
        }
    }

    private func candidateRow(_ candidate: LyricsCandidate) -> some View {
        let selected = lyrics.selected == .candidate(candidate.id)
        let first = candidate.lyrics.lines.first { !$0.text.isEmpty }?.text ?? ""
        let details = [candidate.album,
                       candidate.duration > 0 ? TimelineAnchor.formatTime(candidate.duration, duration: candidate.duration) : nil,
                       first.isEmpty ? nil : first].compactMap { $0 }
        return Button {
            lyrics.choose(candidate)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "\(candidate.title) — \(candidate.artist)").foregroundStyle(.primary).lineLimit(1)
                    Text(verbatim: details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sourceRow(_ source: LyricsSource) -> some View {
        let selected = lyrics.selected == source.id
        let detail: String
        switch source.song {
        case .timed(let song):
            let first = song.lines.first { !$0.text.isEmpty }?.text ?? ""
            detail = "Synchronised · " + first
        case .plain(let text):
            detail = "Plain text · " + text.prefix(100)
        case .instrumental:
            detail = "Instrumental"
        }
        return Button {
            lyrics.show(source.id)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: source.title).foregroundStyle(.primary)
                    Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct LyricsImporter: ViewModifier {
    let lyrics: PlaybackLyrics
    @Binding var picking: Bool
    @State private var failed = false

    func body(content: Content) -> some View {
        let generation = lyrics.generation
        content
            .fileImporter(isPresented: $picking, allowedContentTypes: [
                UTType(filenameExtension: "lrc") ?? .plainText, .yaml
            ] + SynchronisedLyrics.subtitleExtensions.compactMap { UTType(filenameExtension: $0) }) { result in
                guard case .success(let url) = result else { failed = true; return }
                Task {
                    let song = await LyricsSidecar.open(url)
                    guard generation == lyrics.generation else { return }
                    guard let song else { failed = true; return }
                    lyrics.select(.file(url, song: song))
                }
            }
            .alert("Couldn’t read lyrics", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Choose a valid LRC or Lyricsfile 1.0 YAML file.")
            }
    }
}

extension PlayerViewModel {
    var lyricsTrack: LyricsTrack? {
        LyricsTrack(tags: player.decoder?.audioTags ?? [:], duration: duration)
    }
}

struct LyricsLookup: ViewModifier {
    let model: PlayerViewModel
    @Bindable var lyrics: PlaybackLyrics
    @AppStorage(LyricsSettingsSection.key) private var enabled = false

    private struct Request: Equatable {
        let decoder: ObjectIdentifier?
        let track: LyricsTrack?
        let manual: UUID?
    }

    func body(content: Content) -> some View {
        let decoder = model.player.decoder.map(ObjectIdentifier.init)
        let automatic = enabled && lyrics.sources.isEmpty
        let shouldLookup = decoder == lyrics.decoderID && !lyrics.loading && (automatic || lyrics.manualLookup != nil)
        let request = Request(decoder: decoder, track: shouldLookup ? model.lyricsTrack : nil,
                              manual: lyrics.manualLookup)
        content
            .modifier(LyricsImporter(lyrics: lyrics, picking: $lyrics.picking))
            .task(id: decoder) {
                // The iOS player discovers local lyrics before Now Playing first appears.
                guard decoder == nil || lyrics.decoderID != decoder else { return }
                lyrics.reset(for: decoder)
                guard model.isAudioOnly, decoder != nil else { return }
                let local = await SongLyrics.sources(for: model.url, tags: model.player.decoder?.audioTags ?? [:])
                guard !Task.isCancelled, !model.didCleanup else { return }
                lyrics.discovered(local)
            }
            .task(id: request) {
                lyrics.fetching = false
                guard let track = request.track, !lyrics.loading, request.manual == lyrics.manualLookup,
                      !lyrics.sources.contains(where: { $0.id == .online }) else { return }
                let previous = lyrics.selected
                let generation = lyrics.generation
                lyrics.fetching = true
                lyrics.lookupFailed = false
                let result = await LyricsClient.shared.lookup(track)
                guard !Task.isCancelled, !model.didCleanup, generation == lyrics.generation else { return }
                lyrics.fetching = false
                if let result { lyrics.addOnline(result, replacing: previous) }
                else { lyrics.lookupFailed = true }
            }
    }
}
