import MediaCore
import SwiftUI
import VidCoreEngine

struct LyricsView: View {
    let song: SongLyrics
    let model: PlayerViewModel
    @Binding var position: Double?
    @AppStorage(LyricsSettingsSection.romaniseKey) private var romanises = false
    /// Kept with the text it came from, so one song's spelling never appears under another's.
    @State private var romanised: (source: SongLyrics.Text, lines: [String?])?

    var body: some View {
        let source = romanises ? song.text : nil
        let lines = romanised.flatMap { $0.source == source ? $0.lines : nil }
        content(romanised: lines)
            .task(id: source) {
                guard let source, romanised?.source != source else { return }
                let lines = await source.romanised()
                guard !Task.isCancelled else { return }
                romanised = (source, lines)
            }
    }

    @ViewBuilder
    private func content(romanised: [String?]?) -> some View {
        switch song {
        case .timed(let timed):
            let delay = model.lyrics.delay
            let time = (position ?? model.displayedTime) - delay
            LyricsLines(lines: timed.lines, romanised: romanised, delay: delay, active: timed.activeIndex(at: time),
                        highlighted: timed.activeLines(at: time), scrubbing: position != nil,
                        model: model, position: $position)
        case .plain(let text):
            ScrollView {
                Text(plain(text, romanised: romanised))
                    .font(.title2.bold()).lineSpacing(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical)
            }
        case .instrumental:
            EmptyView()
        }
    }

    private func plain(_ text: String, romanised: [String?]?) -> AttributedString {
        guard let romanised else { return AttributedString(text) }
        var result = AttributedString()
        for (index, line) in SongLyrics.Text.plainLines(text).enumerated() {
            if index > 0 { result.append(AttributedString("\n")) }
            result.append(AttributedString(line))
            guard romanised.indices.contains(index), let latin = romanised[index] else { continue }
            var part = AttributedString("\n" + latin)
            part.font = .body.weight(.medium)
            part.foregroundColor = .secondary
            result.append(part)
        }
        return result
    }
}

extension SongLyrics {
    /// The text to romanise. Timed lines share the song's storage, so comparing them is cheap.
    enum Text: Equatable, Sendable {
        case timed([SynchronisedLyrics.Line])
        case plain(String)

        static func plainLines(_ text: String) -> [String] {
            text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        }

        @concurrent func romanised() async -> [String?] {
            switch self {
            case .timed(let lines): LyricsRomanisation.lines(lines.map(\.text))
            case .plain(let text): LyricsRomanisation.lines(Self.plainLines(text))
            }
        }
    }

    var text: Text? {
        switch self {
        case .timed(let song): .timed(song.lines)
        case .plain(let text): .plain(text)
        case .instrumental: nil
        }
    }

    var canRomanise: Bool {
        switch self {
        case .timed(let song): song.lines.contains { LyricsRomanisation.applies(to: $0.text) }
        case .plain(let text): LyricsRomanisation.applies(to: text)
        case .instrumental: false
        }
    }
}

private struct LyricGap: View {
    /// Gap progress; nil outside it or with no next line hides the dots but keeps their space so lyrics don't jump.
    let progress: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { index in
                let filled = min(1, max(0, (progress ?? 0) * 3 - Double(index)))
                Text(verbatim: "•")
                    .scaleEffect(reduceMotion ? 1 : 1 + 0.6 * filled)
                    .opacity(0.35 + 0.65 * filled)
            }
        }
        // Audio time arrives about ten times a second; this joins the steps up.
        .animation(.linear(duration: 0.12), value: progress)
        .opacity(progress == nil ? 0 : 1)
        .animation(.easeInOut(duration: 0.25), value: progress == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Instrumental break")
        .accessibilityHidden(progress == nil)
    }
}

// Only a gap or a line with word timings needs to redraw within a line boundary.
private struct LyricText: View {
    let line: SynchronisedLyrics.Line
    /// When the next line starts; nil after the last one.
    let nextTime: Double?
    let delay: Double
    let current: Bool
    let model: PlayerViewModel
    @Binding var position: Double?

    var body: some View {
        if line.text.isEmpty {
            LyricGap(progress: gapProgress)
        } else if current && !line.words.isEmpty {
            Text(highlightedWords(at: time))
        } else {
            Text(verbatim: line.text)
        }
    }

    private var time: Double { (position ?? model.displayedTime) - delay }

    private var gapProgress: Double? {
        guard current, let nextTime, nextTime > line.time else { return nil }
        return min(1, max(0, (time - line.time) / (nextTime - line.time)))
    }

    private func highlightedWords(at time: Double) -> AttributedString {
        var result = AttributedString()
        // Mark the sung word without dimming any part of the active line.
        for (index, word) in line.words.enumerated() {
            var part = AttributedString(word.text)
            let next = index + 1 < line.words.count ? line.words[index + 1].time : .infinity
            if time >= word.time && time < (word.end ?? next) {
                part.underlineStyle = Text.LineStyle(pattern: .solid, color: .white.opacity(0.65))
            }
            result.append(part)
        }
        return result
    }
}

private struct LyricsLines: View {
    let lines: [SynchronisedLyrics.Line]
    /// Matches `lines`; nil while off or not ready.
    let romanised: [String?]?
    let delay: Double
    let active: Int?
    let highlighted: Set<Int>
    let scrubbing: Bool

    // Keep the text's own contrast even when the source doesn't support seeking.
    private struct LyricButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
        }
    }

    private struct Focus: Equatable {
        let index: Int?
        let scrubbing: Bool
        /// Adding or removing the second lines moves every line, so the current one is found again.
        let romanised: Bool
    }
    let model: PlayerViewModel
    @Binding var position: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .title) private var lyricSize: CGFloat = 34
    @ScaledMetric(relativeTo: .headline) private var compactLyricSize: CGFloat = 20
    @State private var browsing = false
    @State private var scrolling = false

    private let focusHeight: CGFloat = 0.28
    private let blurMargin: CGFloat = 16

    private var focusAnimation: Animation? {
        guard !reduceMotion else { return nil }
        return scrubbing ? .smooth(duration: 0.22) : .easeInOut(duration: 0.38)
    }

    private func focusDistance(_ index: Int) -> Int {
        guard #available(macOS 15, iOS 18, *), let active, !browsing,
              !reduceTransparency, contrast == .standard else { return 0 }
        return min(4, abs(index - active))
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(lines.indices, id: \.self) { index in
                            let line = lines[index]
                            let current = highlighted.contains(index)
                            let distance = current ? 0 : focusDistance(index)
                            Button {
                                // Land just inside the line, as taking the delay off again can round below its start.
                                let start = delay == 0 ? line.time : max(0, line.time + delay + 0.001)
                                model.skip(by: start - model.displayedTime)
                            } label: {
                                let size = proxy.size.width >= 300 ? lyricSize : compactLyricSize
                                VStack(alignment: .leading, spacing: 4) {
                                    LyricText(line: line, nextTime: index + 1 < lines.count ? lines[index + 1].time : nil,
                                              delay: delay, current: current, model: model, position: $position)
                                        .font(.system(size: size, weight: .bold))
                                    if let romanised, romanised.indices.contains(index), let latin = romanised[index] {
                                        Text(verbatim: latin)
                                            .font(.system(size: size * 0.6, weight: .semibold))
                                            .opacity(0.8)
                                            // VoiceOver already speaks the original line.
                                            .accessibilityHidden(true)
                                    }
                                }
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                    .foregroundStyle(Color.white)
                                    // Sung lines carry nothing new, so they blur more than the lines still to come.
                                    .blur(radius: distance == 0 ? 0 : (0.9 + CGFloat(distance) * 0.85) * (index < (active ?? 0) ? 1.6 : 1))
                                    .opacity(current ? 1 : distance == 0 ? 0.72 : 0.55 - Double(distance) * 0.10)
                                    // Bring the new line into full focus immediately, then fade it on exit.
                                    .animation(current ? nil : focusAnimation, value: distance)
                                    .animation(current ? nil : focusAnimation, value: current)
                                    .scaleEffect(current || reduceMotion ? 1 : 0.95, anchor: .leading)
                                    .animation(focusAnimation, value: current)
                            }
                            .buttonStyle(LyricButtonStyle())
                            .disabled(!model.player.canSeek)
                            .accessibilityAddTraits(current ? .isSelected : [])
                            .id(index)
                        }
                    }
                    .padding(.horizontal, blurMargin)
                    .padding(.top, proxy.size.height * focusHeight)
                    .padding(.bottom, proxy.size.height * (1 - focusHeight))
                }
                .scrollIndicators(.hidden)
                .modifier(LyricsBrowsing(browsing: $browsing, scrolling: $scrolling))
                .onChange(of: Focus(index: active, scrubbing: scrubbing, romanised: romanised != nil), initial: true) { old, new in
                    guard scrubbing || !scrolling else { return }
                    browsing = false
                    // Let the last scroll finish when release commits the same line.
                    if old.scrubbing && !new.scrubbing && old.index == new.index { return }
                    withAnimation(old == new ? nil : focusAnimation) {
                        scroll.scrollTo(new.index ?? 0, anchor: UnitPoint(x: 0.5, y: focusHeight))
                    }
                }
            }
        }
        .mask {
            // Confine the edge fade so wrapped lines stay white at the playback anchor.
            LinearGradient(stops: [
                .init(color: .clear, location: 0), .init(color: .white, location: 0.10),
                .init(color: .white, location: 0.90), .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
        // Widen both the scroll viewport and its fade mask without shifting the text.
        .padding(.horizontal, -blurMargin)
        .accessibilityLabel("Synchronised lyrics")
    }
}

private struct LyricsBrowsing: ViewModifier {
    @Binding var browsing: Bool
    @Binding var scrolling: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15, iOS 18, *) {
            content.onScrollPhaseChange { _, phase in
                // Keep lyrics legible until playback advances after a manual scroll.
                scrolling = phase == .interacting || phase == .decelerating
                if scrolling { browsing = true }
            }
        } else {
            content
        }
    }
}
