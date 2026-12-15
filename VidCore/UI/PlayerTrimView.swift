import SwiftUI
import VidCoreEngine

struct PlayerTrimView: View {
    private enum DragTarget: Equatable {
        case start, end, playhead
    }

    private struct ThumbnailRequest: Equatable {
        let count: Int
        let decoder: ObjectIdentifier?
        var precision: Int? = nil
    }

    /// Zoomed span shown while a drag is held. Tiles sit on a fixed grid of `span / thumbnailCount`
    /// seconds, so scrolling slides them rather than reloading.
    private struct PrecisionWindow: Equatable {
        var range: ClosedRange<Double>
        let id: Int
        /// The full-range tile it fanned out from, shown until each precision tile loads.
        let sourceTile: Int

        var span: Double { range.upperBound - range.lowerBound }

        /// Where the window sits in the full filmstrip so scaled tiles line up.
        func anchor(in duration: Double) -> CGFloat {
            duration > span ? range.lowerBound / (duration - span) : 0
        }
    }

    let viewModel: PlayerViewModel
    private let duration: Double

    @State private var start = 0.0
    @State private var end: Double
    @State private var dragTarget: DragTarget?
    @State private var dragOffset: CGFloat = 0
    @State private var previewTime: Double?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewTaskID: UUID?
    @State private var thumbnails: [Int: CGImage] = [:]
    /// Last complete filmstrip, stretched to a new tile count until replacements load so resizing doesn't blank it.
    @State private var staleThumbnails: [Int: CGImage] = [:]
    @State private var staleThumbnailCount = 1
    @State private var thumbnailSource: ObjectIdentifier?
    @State private var loadingThumbnailCount = 0
    @State private var thumbnailCount = 1
    @State private var precisionWindow: PrecisionWindow?
    @State private var precisionThumbnails: [Int: CGImage] = [:]
    @State private var precisionFailures: Set<Int> = []
    @State private var precisionSessions = 0
    @State private var edgeScrollTask: Task<Void, Never>?
    @State private var edgeScrollTaskID: UUID?
    /// Edge scrolling waits until the pointer is clear of both edges since opening, so opening
    /// near an edge doesn't scroll away from the hold.
    @State private var edgeScrollArmed = false
    @State private var dragPointer: CGFloat = 0
    @State private var timelineWidth: CGFloat = 1
    @State private var holdLocation: CGFloat?
    @State private var holdTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private nonisolated static let filmstripHeight: CGFloat = 48
    private nonisolated static let preferredTileWidth = filmstripHeight * 16 / 9
    private nonisolated static let handleWidth: CGFloat = 16
    private static let playheadWidth: CGFloat = 2
    private static let precisionSpan = 8.0
    /// How long a drag must stay still before the strip zooms in.
    private static let precisionHoldDelay = Duration.seconds(3)
    private static let edgeZone: CGFloat = 28
    private static let selectionColor = Color(red: 1, green: 0.80, blue: 0.16)
    /// Extra reach around each handle, so a fingertip need not land on its 16 points.
    #if os(iOS)
    private static let handleSlop: CGFloat = 14
    #else
    private static let handleSlop: CGFloat = 0
    #endif
    #if os(macOS)
    private static let pendingTileBackground = Color(nsColor: .windowBackgroundColor)
    #else
    private static let pendingTileBackground = Color(uiColor: .systemBackground)
    #endif

    init(viewModel: PlayerViewModel, duration: Double) {
        self.viewModel = viewModel
        self.duration = duration
        _start = State(initialValue: viewModel.editRangeBeforeTrim?.lowerBound ?? 0)
        _end = State(initialValue: viewModel.editRangeBeforeTrim?.upperBound ?? duration)
    }

    var body: some View {
        Group {
            if isStacked {
                // A portrait iPhone is too narrow for the buttons either side of the strip.
                VStack(spacing: 8) {
                    filmstrip
                    HStack(spacing: 12) {
                        playButton
                        Spacer(minLength: 0)
                        cancelButton
                        trimButton
                    }
                }
            } else {
                HStack(spacing: 12) {
                    playButton
                    filmstrip
                    VStack(spacing: 6) {
                        trimButton
                        cancelButton
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .playbackControlBackground(in: RoundedRectangle(cornerRadius: 12))
        .environment(\.colorScheme, .dark)
        .task(id: ThumbnailRequest(
            count: thumbnailCount, decoder: viewModel.player.decoder.map(ObjectIdentifier.init)
        )) {
            await loadThumbnails(count: thumbnailCount)
        }
        .task(id: ThumbnailRequest(
            count: thumbnailCount, decoder: viewModel.player.decoder.map(ObjectIdentifier.init),
            precision: precisionWindow?.id
        )) {
            if precisionWindow != nil {
                await loadPrecisionThumbnails(count: thumbnailCount)
            }
        }
        .onChange(of: viewModel.currentTime) { _, time in
            if viewModel.isPlaying && time >= end { viewModel.pause() }
        }
        .onChange(of: viewModel.isScrubbing) { _, isScrubbing in
            if !isScrubbing, dragTarget == nil { previewTime = nil }
        }
        .onDisappear {
            previewTask?.cancel()
            holdTask?.cancel()
            edgeScrollTask?.cancel()
            if dragTarget != nil { viewModel.endScrub() }
        }
    }

    private var isStacked: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    private var playButton: some View {
        Button(action: togglePreview) {
            Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 30, weight: .semibold))
                .frame(width: 52, height: Self.filmstripHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .keyboardShortcut(.space, modifiers: [])
        .accessibilityLabel(viewModel.isPlaying ? "Pause Preview" : "Play Selection")
        .disabled(dragTarget != nil || viewModel.isScrubbing || previewTask != nil)
    }

    private var filmstrip: some View {
        VStack(spacing: 6) {
            GeometryReader { geometry in
                timeline(width: max(1, geometry.size.width - 2 * Self.handleWidth))
            }
            .frame(height: Self.filmstripHeight)
            .onGeometryChange(for: Int.self) { geometry in
                let width = max(0, geometry.size.width - 2 * Self.handleWidth)
                return max(1, Int(width / Self.preferredTileWidth))
            } action: { count in
                thumbnailCount = count
            }

            HStack(spacing: 8) {
                Text(timeLabel(previewTime ?? viewModel.currentTime))
                    .accessibilityLabel("Playhead")
                Spacer(minLength: 0)
                Text("\(timeLabel(start)) – \(timeLabel(end))")
                    .accessibilityLabel("Selection from \(timeLabel(start)) to \(timeLabel(end))")
            }
            .font(.system(.caption, design: .monospaced))
        }
    }

    private var trimButton: some View {
        Button {
            close(applying: start...end)
        } label: {
            Text("Trim").frame(minWidth: 50)
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
    }

    private var cancelButton: some View {
        Button(role: .cancel) {
            close(applying: nil)
        } label: {
            Text("Cancel").frame(minWidth: 50)
        }
        .keyboardShortcut(.cancelAction)
    }

    private func timeline(width: CGFloat) -> some View {
        let inset = Self.handleWidth
        let range = precisionWindow?.range ?? 0...duration
        let left = width * fraction(at: start, in: range)
        let right = width * fraction(at: end, in: range)
        let time = previewTime ?? viewModel.currentTime
        let playheadFraction = fraction(at: time, in: range)
        let tileWidth = width / CGFloat(thumbnailCount)
        let liveTileX: CGFloat
        if let precisionWindow {
            let tileDuration = precisionWindow.span / Double(thumbnailCount)
            let tile = min(max(floor(time / tileDuration), 0), Double(lastPrecisionTile(precisionWindow)))
            liveTileX = CGFloat((tile * tileDuration - range.lowerBound) / precisionWindow.span) * width
        } else {
            liveTileX = CGFloat(tileIndex(at: playheadFraction)) * tileWidth
        }
        let edgeFade = precisionWindow == nil ? 0 : Self.edgeZone
        // An end at the start or end of the file has nothing further to scroll to.
        let fadesLeading = range.lowerBound > 0
        let fadesTrailing = range.upperBound < duration
        let playhead = playheadFraction * width
        let playheadRadius = Self.playheadWidth / 2
        let overlapsHandle = (range.contains(start) && abs(playhead - left) <= playheadRadius)
            || (range.contains(end) && abs(playhead - right) <= playheadRadius)

        return ZStack(alignment: .topLeading) {
            ZStack {
                filmstripTiles(tileWidth: tileWidth)
                if let precisionWindow {
                    let anchor = precisionWindow.anchor(in: duration)
                    precisionTiles(precisionWindow, width: width)
                        .zIndex(1)
                        .transition(.modifier(
                            active: FilmstripSpread(scale: 0.02, anchor: anchor),
                            identity: FilmstripSpread(scale: 1, anchor: anchor)
                        ).combined(with: .opacity))
                }
            }
            .overlay(alignment: .leading) {
                TrimLiveTile(
                    player: viewModel.player, isPlaying: viewModel.isPlaying,
                    isSeeking: viewModel.isScrubbing || viewModel.playbackState == .seeking
                )
                .frame(width: tileWidth, height: Self.filmstripHeight)
                .offset(x: liveTileX)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .topLeading) {
                Rectangle().fill(.black.opacity(0.55)).frame(width: left, height: Self.filmstripHeight)
                Rectangle().fill(.black.opacity(0.55)).frame(width: width - right, height: Self.filmstripHeight)
                    .offset(x: right)
            }
            .mask {
                // In precision mode the ends fade out, hinting that the strip scrolls.
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: fadesLeading ? edgeFade : 0)
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: fadesTrailing ? edgeFade : 0)
                }
                .animation(precisionAnimation, value: [fadesLeading, fadesTrailing])
            }
            .clipShape(.rect(cornerRadius: 5))
            .offset(x: inset)
            .accessibilityHidden(true)

            if !overlapsHandle {
                Rectangle().fill(.red)
                    .frame(width: Self.playheadWidth, height: Self.filmstripHeight)
                    .offset(x: inset + playhead - playheadRadius)
            }

            selection(
                range: range, width: width, edgeFade: edgeFade,
                fadesLeading: fadesLeading, fadesTrailing: fadesTrailing
            )
        }
        .frame(width: width + 2 * Self.handleWidth, height: Self.filmstripHeight, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { gesture in
                if dragTarget == nil {
                    guard !viewModel.isScrubbing, previewTask == nil else { return }
                    let x = gesture.startLocation.x - inset
                    let slop = Self.handleSlop
                    // Between overlapping reaches, the nearer handle wins.
                    let nearerStart = abs(x - (left - inset / 2)) <= abs(x - (right + inset / 2))
                    if (left - inset - slop...left + slop).contains(x) && (nearerStart || x < right) {
                        dragTarget = .start
                        dragOffset = x - left
                    } else if (right - slop...right + inset + slop).contains(x) {
                        dragTarget = .end
                        dragOffset = x - right
                    } else {
                        if x < left {
                            dragTarget = .start
                        } else if x > right {
                            dragTarget = .end
                        } else {
                            dragTarget = .playhead
                        }
                        dragOffset = 0
                    }
                    viewModel.pause()
                    viewModel.beginScrub()
                }
                guard let dragTarget else { return }
                let pointer = gesture.location.x - inset
                let visibleRange = precisionWindow?.range ?? 0...duration
                let position = min(max((pointer - dragOffset) / width, 0), 1)
                let time = visibleRange.lowerBound + position * (visibleRange.upperBound - visibleRange.lowerBound)
                move(dragTarget, to: time)
                dragPointer = pointer
                timelineWidth = width
                if precisionWindow != nil, edgeDepth(pointer, width: width) == 0 { edgeScrollArmed = true }
                schedulePrecisionHold(at: pointer, width: width)
                updateEdgeScroll()
            }
            .onEnded { _ in
                guard dragTarget != nil else { return }
                holdTask?.cancel()
                holdTask = nil
                edgeScrollTask?.cancel()
                edgeScrollTask = nil
                holdLocation = nil
                dragTarget = nil
                if !viewModel.isScrubbing { previewTime = nil }
                if precisionWindow != nil {
                    withAnimation(precisionAnimation) {
                        precisionWindow = nil
                    }
                }
                viewModel.endScrub()
            }
        )
    }

    /// Yellow outline and handles. In precision mode they sit at their times even outside the
    /// window, so a trim end slides in through the faded edge as it scrolls into view.
    private func selection(
        range: ClosedRange<Double>, width: CGFloat, edgeFade: CGFloat,
        fadesLeading: Bool, fadesTrailing: Bool
    ) -> some View {
        let inset = Self.handleWidth
        let scale = width / (range.upperBound - range.lowerBound)
        // Keep far-off ends just past the strip rather than thousands of points away.
        let limit = width + 4 * inset
        let left = min(max(CGFloat(start - range.lowerBound) * scale, -limit), limit)
        let right = min(max(CGFloat(end - range.lowerBound) * scale, -limit), limit)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Self.selectionColor, lineWidth: 2)
                .frame(width: right - left + 2 * inset, height: Self.filmstripHeight)
                .offset(x: left)
            handle(.start)
                .offset(x: left)
                .accessibilityHidden(!range.contains(start))
            handle(.end)
                .offset(x: inset + right)
                .accessibilityHidden(!range.contains(end))
        }
        .frame(width: width + 2 * inset, height: Self.filmstripHeight, alignment: .topLeading)
        .mask {
            HStack(spacing: 0) {
                Color.clear.frame(width: fadesLeading ? inset : 0)
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: fadesLeading ? edgeFade : 0)
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: fadesTrailing ? edgeFade : 0)
                Color.clear.frame(width: fadesTrailing ? inset : 0)
            }
            .animation(precisionAnimation, value: [fadesLeading, fadesTrailing])
        }
    }

    private var precisionAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.24)
    }

    private func fraction(at time: Double, in range: ClosedRange<Double>) -> CGFloat {
        guard time.isFinite else { return 0 }
        return min(max((time - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
    }

    private func schedulePrecisionHold(at pointer: CGFloat, width: CGFloat) {
        guard precisionWindow == nil, duration > Self.precisionSpan,
              holdLocation.map({ abs(pointer - $0) >= 3 }) ?? true else { return }
        holdTask?.cancel()
        holdLocation = pointer
        holdTask = Task {
            do {
                try await Task.sleep(for: Self.precisionHoldDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, dragTarget != nil, let time = previewTime else { return }
            // Keep the held time at the same filmstrip coordinate as the scale changes.
            let anchor = fraction(at: time, in: 0...duration)
            let lower = min(max(time - anchor * Self.precisionSpan, 0), duration - Self.precisionSpan)
            let range = lower...(lower + Self.precisionSpan)
            dragOffset = pointer - fraction(at: time, in: range) * width
            precisionSessions += 1
            edgeScrollArmed = false
            withAnimation(precisionAnimation) {
                precisionWindow = PrecisionWindow(
                    range: range, id: precisionSessions, sourceTile: tileIndex(at: anchor)
                )
            }
        }
    }

    // MARK: - Edge Scrolling

    /// How far the pointer is into an end of the precision strip: negative at start, positive at
    /// end, zero elsewhere; past the end it keeps growing, up to 2.
    private func edgeDepth(_ pointer: CGFloat, width: CGFloat) -> Double {
        if pointer < Self.edgeZone {
            return -min(Double((Self.edgeZone - pointer) / Self.edgeZone), 2)
        }
        if pointer > width - Self.edgeZone {
            return min(Double((pointer - (width - Self.edgeZone)) / Self.edgeZone), 2)
        }
        return 0
    }

    /// Scrolls the precision window while the pointer is held at an end; the drag gesture only
    /// reports movement, so a held pointer needs its own clock.
    private func updateEdgeScroll() {
        guard edgeScrollTask == nil, edgeScrollArmed, let window = precisionWindow, let target = dragTarget,
              canEdgeScroll(window, dragging: target)
        else { return }
        let id = UUID()
        edgeScrollTaskID = id
        edgeScrollTask = Task {
            defer {
                if edgeScrollTaskID == id { edgeScrollTask = nil }
            }
            var last = ContinuousClock.now
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(16))
                } catch {
                    return
                }
                let now = ContinuousClock.now
                // A stalled main thread resumes with a small step, not a jump.
                let elapsed = min((now - last) / .seconds(1), 0.1)
                last = now
                guard let dragTarget, var window = precisionWindow,
                      canEdgeScroll(window, dragging: dragTarget) else { return }
                let depth = edgeDepth(dragPointer, width: timelineWidth)
                // Speeds up with depth: a full zone moves 1.5 windows a second.
                let velocity = window.span * 1.5 * depth * abs(depth)
                let span = window.span
                let lower = min(max(window.range.lowerBound + velocity * elapsed, 0), duration - span)
                window.range = lower...(lower + span)
                precisionWindow = window
                let position = min(max((dragPointer - dragOffset) / timelineWidth, 0), 1)
                move(dragTarget, to: lower + Double(position) * span)
            }
        }
    }

    private func canEdgeScroll(_ window: PrecisionWindow, dragging target: DragTarget) -> Bool {
        let depth = edgeDepth(dragPointer, width: timelineWidth)
        guard depth != 0 else { return false }
        let forward = depth > 0
        if forward ? window.range.upperBound >= duration - 1e-6 : window.range.lowerBound <= 1e-6 { return false }
        switch target {
        case .playhead:
            let time = previewTime ?? viewModel.currentTime
            return forward ? time < end : time > start
        case .start:
            return !forward || start < end - minimumTrimLength
        case .end:
            return forward || end > start + minimumTrimLength
        }
    }

    // MARK: - Precision Tiles

    private func lastPrecisionTile(_ window: PrecisionWindow) -> Int {
        let tileDuration = window.span / Double(thumbnailCount)
        return max(0, Int((duration / tileDuration).rounded(.up)) - 1)
    }

    private func visiblePrecisionTiles(_ window: PrecisionWindow) -> ClosedRange<Int> {
        let tileDuration = window.span / Double(thumbnailCount)
        let last = lastPrecisionTile(window)
        let first = min(max(Int(floor(window.range.lowerBound / tileDuration)), 0), last)
        let end = Int(ceil(window.range.upperBound / tileDuration)) - 1
        return first...min(max(end, first), last)
    }

    private func precisionTiles(_ window: PrecisionWindow, width: CGFloat) -> some View {
        let tileDuration = window.span / Double(thumbnailCount)
        let tileWidth = width / CGFloat(thumbnailCount)
        // Until they load, the spread tiles repeat the tile it fanned out from.
        let placeholder = thumbnail(at: window.sourceTile)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(visiblePrecisionTiles(window)), id: \.self) { tile in
                filmstripTile(precisionThumbnails[tile] ?? placeholder, width: tileWidth)
                    .offset(x: CGFloat((Double(tile) * tileDuration - window.range.lowerBound) / window.span) * width)
            }
        }
        .frame(width: width, height: Self.filmstripHeight, alignment: .topLeading)
        .clipped()
    }

    /// Next tile to load: visible ones nearest the playhead first, then those past the edges
    /// (ahead of a scroll first) so scrolled-in tiles are already there.
    private func nextPrecisionTile(_ window: PrecisionWindow) -> Int? {
        let tileDuration = window.span / Double(thumbnailCount)
        let visible = visiblePrecisionTiles(window)
        let margin = max(3, thumbnailCount / 2)
        let candidates = max(0, visible.lowerBound - margin)...min(
            lastPrecisionTile(window), visible.upperBound + margin
        )
        let center = (previewTime ?? (window.range.lowerBound + window.span / 2)) / tileDuration
        let direction = edgeDepth(dragPointer, width: timelineWidth).sign
        func priority(_ tile: Int) -> Double {
            let offset = Double(tile) + 0.5 - center
            guard !visible.contains(tile) else { return abs(offset) }
            let ahead = direction == .plus ? offset > 0 : offset < 0
            return Double(thumbnailCount) + abs(offset) + (ahead ? 0 : Double(margin))
        }
        return candidates
            .filter { precisionThumbnails[$0] == nil && !precisionFailures.contains($0) }
            .min { priority($0) < priority($1) }
    }

    private func tileIndex(at fraction: CGFloat) -> Int {
        min(max(Int(fraction * CGFloat(thumbnailCount)), 0), thumbnailCount - 1)
    }

    private func thumbnail(at index: Int) -> CGImage? {
        if let image = thumbnails[index] { return image }
        let stale = Int((Double(index) + 0.5) / Double(thumbnailCount) * Double(staleThumbnailCount))
        return staleThumbnails[stale]
    }

    private func filmstripTiles(tileWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<thumbnailCount, id: \.self) { index in
                filmstripTile(thumbnail(at: index), width: tileWidth)
            }
        }
    }

    private func filmstripTile(_ image: CGImage?, width: CGFloat) -> some View {
        Rectangle()
            .fill(.background.secondary)
            // The secondary fill is translucent; layer on window colour over black so pending tiles hide what's underneath.
            .background(Self.pendingTileBackground)
            .background(.black)
            .overlay {
                if let thumbnail = image {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "film")
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: width, height: Self.filmstripHeight)
            .clipped()
    }

    private func handle(_ target: DragTarget) -> some View {
        let isStart = target == .start
        return UnevenRoundedRectangle(
            topLeadingRadius: isStart ? 5 : 0,
            bottomLeadingRadius: isStart ? 5 : 0,
            bottomTrailingRadius: isStart ? 0 : 5,
            topTrailingRadius: isStart ? 0 : 5
        )
            .fill(Self.selectionColor)
            .overlay {
                HStack(spacing: 2) {
                    Rectangle().frame(width: 1, height: 14)
                    Rectangle().frame(width: 1, height: 14)
                }
                .foregroundStyle(.black.opacity(0.65))
            }
            .frame(width: Self.handleWidth, height: Self.filmstripHeight)
            .accessibilityLabel(isStart ? "Trim Start" : "Trim End")
            .accessibilityValue(timeLabel(isStart ? start : end))
            .accessibilityAdjustableAction { direction in
                guard dragTarget == nil, !viewModel.isScrubbing, previewTask == nil else { return }
                let step = min(1, duration / 20)
                let time = (isStart ? start : end) + (direction == .increment ? step : -step)
                viewModel.pause()
                viewModel.beginScrub()
                move(target, to: min(max(time, 0), duration))
                previewTime = nil
                viewModel.endScrub()
            }
    }

    private var minimumTrimLength: Double { min(0.1, duration) }

    private func move(_ target: DragTarget, to time: Double) {
        let targetTime: Double
        switch target {
        case .start:
            start = min(time, max(0, end - minimumTrimLength))
            targetTime = start
        case .end:
            end = max(time, min(duration, start + minimumTrimLength))
            targetTime = end
        case .playhead:
            targetTime = min(max(time, start), end)
        }
        previewTime = targetTime
        viewModel.scrub(to: targetTime)
    }

    private func togglePreview() {
        if viewModel.isPlaying {
            viewModel.pause()
        } else {
            let id = UUID()
            previewTaskID = id
            previewTask = Task {
                defer {
                    if previewTaskID == id { previewTask = nil }
                }
                if viewModel.currentTime < start || viewModel.currentTime >= end || viewModel.playbackState == .finished {
                    await viewModel.player.seek(to: start)
                }
                guard !Task.isCancelled else { return }
                viewModel.play()
            }
        }
    }

    private func close(applying range: ClosedRange<Double>?) {
        previewTask?.cancel()
        viewModel.pause()
        #if os(iOS)
        // Applying a trim is an undoable edit; cancelling it is not.
        viewModel.endTrim(applying: range, commits: range != nil)
        #else
        viewModel.endTrim(applying: range)
        #endif
    }

    private func loadThumbnails(count: Int) async {
        let source = viewModel.player.decoder.map(ObjectIdentifier.init)
        if source != thumbnailSource {
            staleThumbnails = [:]
        } else if !thumbnails.isEmpty, thumbnails.count == loadingThumbnailCount {
            staleThumbnails = thumbnails
            staleThumbnailCount = loadingThumbnailCount
        }
        thumbnailSource = source
        loadingThumbnailCount = count
        thumbnails = [:]
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        let url = viewModel.url
        let streamIndex = viewModel.player.decoder?.selectedVideoStreamIndex ?? -1
        let playlistID = viewModel.selectedPlaylistID
        let duration = duration
        let (images, output) = AsyncStream.makeStream(of: (Int, CGImage).self)
        let worker = Task.detached(priority: .utility) {
            defer { output.finish() }
            await TimelineThumbnails.withThumbnailDecoder(url: url, streamIndex: streamIndex, playlistID: playlistID) { decoder, capture in
                for index in 0..<count {
                    guard !Task.isCancelled else { break }
                    let time = duration * (Double(index) + 0.5) / Double(count)
                    if let frame = await TimelineThumbnails.thumbnailFrame(decoder, at: time), !Task.isCancelled,
                       let image = capture(frame) {
                        output.yield((index, image))
                    }
                }
            }
        }
        output.onTermination = { _ in worker.cancel() }
        for await (index, image) in images {
            guard !Task.isCancelled, thumbnailCount == count else { return }
            thumbnails[index] = image
        }
        if !Task.isCancelled, thumbnails.count == count { staleThumbnails = [:] }
    }

    /// Loads precision tiles one at a time while the window is open, asking `nextPrecisionTile`
    /// each time to follow scrolling.
    private func loadPrecisionThumbnails(count: Int) async {
        guard let session = precisionWindow?.id else { return }
        precisionThumbnails = [:]
        precisionFailures = []
        let url = viewModel.url
        let streamIndex = viewModel.player.decoder?.selectedVideoStreamIndex ?? -1
        let playlistID = viewModel.selectedPlaylistID
        let (requests, requestOutput) = AsyncStream.makeStream(of: Double.self)
        let (results, resultOutput) = AsyncStream.makeStream(of: CGImage?.self)
        let worker = Task.detached(priority: .userInitiated) {
            defer { resultOutput.finish() }
            await TimelineThumbnails.withThumbnailDecoder(url: url, streamIndex: streamIndex, playlistID: playlistID) { decoder, capture in
                // Tiles need only a little read-ahead, not the player's scrub cache.
                let scrubSession = decoder.makeScrubSession(maxCachedBytes: 128 * 1024 * 1024)
                for await time in requests {
                    guard !Task.isCancelled else { break }
                    var frame: VideoFrame?
                    if let scrubSession {
                        frame = await Self.precisionFrame(decoder, session: scrubSession, at: time)
                    }
                    if frame == nil, !Task.isCancelled {
                        frame = await TimelineThumbnails.thumbnailFrame(decoder, at: time)
                        scrubSession?.invalidate()
                    }
                    resultOutput.yield(frame.flatMap(capture))
                }
            }
        }
        defer {
            requestOutput.finish()
            worker.cancel()
        }
        var replies = results.makeAsyncIterator()
        while !Task.isCancelled {
            guard let window = precisionWindow, window.id == session, thumbnailCount == count else { return }
            guard let tile = nextPrecisionTile(window) else {
                // Everything near the window is loaded; check again as it scrolls.
                do {
                    try await Task.sleep(for: .milliseconds(33))
                } catch {
                    return
                }
                continue
            }
            let tileDuration = window.span / Double(count)
            requestOutput.yield((Double(tile) + 0.5) * tileDuration)
            guard let reply = await replies.next() else { return }
            guard !Task.isCancelled, precisionWindow?.id == session else { return }
            if let reply {
                precisionThumbnails[tile] = reply
            } else {
                precisionFailures.insert(tile)
            }
            // Keep a few windows' worth around a long scroll, not every tile it passed.
            if let current = precisionWindow {
                let visible = visiblePrecisionTiles(current)
                let kept = (visible.lowerBound - 3 * count)...(visible.upperBound + 3 * count)
                precisionThumbnails = precisionThumbnails.filter { kept.contains($0.key) }
            }
        }
    }

    nonisolated private static func precisionFrame(
        _ decoder: MediaDecoder, session: MediaDecoder.DecodedScrubSession, at time: Double
    ) async -> VideoFrame? {
        let deadline = ContinuousClock.now + .milliseconds(600)
        do {
            repeat {
                switch try await decoder.scrubPreview(to: time, session: session) {
                case .frame(let frame): return frame
                case .needsMore: break
                }
            } while ContinuousClock.now < deadline
        } catch {
            session.invalidate()
        }
        return nil
    }

    private func timeLabel(_ time: Double) -> String {
        Duration.seconds(time.isFinite ? max(0, time) : 0)
            .formatted(.time(pattern: .hourMinuteSecond(padHourToLength: 2, fractionalSecondsLength: 2)))
    }
}

private struct FilmstripSpread: ViewModifier {
    let scale: CGFloat
    let anchor: CGFloat

    func body(content: Content) -> some View {
        content.scaleEffect(x: scale, y: 1, anchor: UnitPoint(x: anchor, y: 0.5))
    }
}
