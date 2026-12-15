import CoreGraphics
import Foundation

extension MediaPlayer {
    public var subtitleTracks: [SubtitleTrackInfo] {
        (videoInfo?.subtitleTracks ?? []) + externalSubtitleTracks.map(\.metadata)
    }

    /// Text subtitle tracks AirPlay can offer (sidecars with cues, no bitmaps). Every track
    /// carries the primary delay so the receiver can switch between them.
    public var airPlaySubtitleTracks: [AirPlaySubtitleTrack] {
        let selected = subtitleTracks.indices.contains(selectedSubtitleTrackIndex)
            ? subtitleTracks[selectedSubtitleTrackIndex].id : nil
        func track(_ info: SubtitleTrackInfo, cues: [SubtitleTextCue]?) -> AirPlaySubtitleTrack {
            AirPlaySubtitleTrack(
                info: info, cues: cues, delay: subtitleDelay, isSelected: info.id == selected)
        }
        let embedded = (videoInfo?.subtitleTracks ?? []).filter { !$0.isBitmap }.map { track($0, cues: nil) }
        let sidecars = externalSubtitleTracks.filter { !$0.metadata.isBitmap && !$0.textCues.isEmpty }
            .map { track($0.metadata, cues: $0.textCues) }
        return embedded + sidecars
    }

    func discoverExternalSubtitles(for decoder: MediaDecoder) async {
        let directory = decoder.url.deletingLastPathComponent()
        let bookmark = BookmarkManager.shared.resolveBookmark(for: directory, logMissing: false)
        _ = await loadExternalSubtitles(
            from: bookmark ?? directory, for: decoder, activate: false, tryRelatedFiles: true)
    }

    public func loadExternalSubtitles(
        _ urls: [URL] = [], from directory: URL? = nil, for decoder: MediaDecoder,
        activate: Bool, secondary: Bool = false, tryRelatedFiles: Bool = false
    ) async -> [String] {
        guard self.decoder === decoder, !isLoadingExternalSubtitles else { return [] }
        isLoadingExternalSubtitles = true
        defer { isLoadingExternalSubtitles = false }

        let existing = Set(externalSubtitleTracks.compactMap { $0.metadata.sourceURL?.standardizedFileURL })
        let firstID = -2 - externalSubtitleTracks.count
        let work = Task.detached(priority: .userInitiated) {
            let accessing = directory?.startAccessingSecurityScopedResource() ?? false
            defer { if accessing { directory?.stopAccessingSecurityScopedResource() } }

            let files = directory.map {
                ExternalSubtitles.discover(for: decoder.url, in: $0, tryRelatedFiles: tryRelatedFiles)
            } ?? ExternalSubtitles.files(from: urls)
            var loaded: [ExternalSubtitleTrack] = []
            var failures: [String] = []
            var seen = existing
            for file in files {
                guard !Task.isCancelled else { break }
                let path = file.url.standardizedFileURL
                guard !seen.contains(path) else { continue }
                do {
                    let tracks = try await ExternalSubtitles.load(
                        file, videoInfo: decoder.videoInfo, firstID: firstID - loaded.count)
                    loaded.append(contentsOf: tracks)
                    seen.insert(path)
                    if let companion = file.companion { seen.insert(companion.standardizedFileURL) }
                } catch where file.relatedTo != nil {
                    // A guessed sidecar may be absent or inaccessible.
                    continue
                } catch {
                    failures.append("\(file.url.lastPathComponent) — \(error.localizedDescription)")
                }
            }
            return (loaded, failures)
        }

        let (loaded, failures) = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard self.decoder === decoder, !Task.isCancelled else { return [] }
        externalSubtitleTracks.append(contentsOf: loaded)

        let selected = secondary ? selectedSecondarySubtitleTrackIndex : selectedSubtitleTrackIndex
        if activate {
            let requested = ExternalSubtitles.files(from: urls).first?.url.standardizedFileURL
            let candidate = loaded.first?.metadata.id ?? externalSubtitleTracks.first {
                $0.metadata.sourceURL?.standardizedFileURL == requested
            }?.metadata.id
            if let candidate, let index = subtitleTracks.firstIndex(where: { $0.id == candidate }) {
                await selectSubtitleTrack(at: index, secondary: secondary)
            }
        } else if selected == -1, let first = loaded.first,
            let index = subtitleTracks.firstIndex(where: { $0.id == first.metadata.id })
        {
            if state == .loading {
                if secondary {
                    selectedSecondarySubtitleTrackIndex = index
                } else {
                    selectedSubtitleTrackIndex = index
                }
            } else {
                await selectSubtitleTrack(at: index, secondary: secondary)
            }
        }
        return failures
    }

    func subtitleTrack(at index: Int) -> SubtitleTrackInfo? {
        guard index >= 0 else { return nil }
        let embedded = videoInfo?.subtitleTracks ?? []
        if embedded.indices.contains(index) { return embedded[index] }
        return externalSubtitleTrack(at: index)?.metadata
    }

    private func externalSubtitleTrack(at index: Int) -> ExternalSubtitleTrack? {
        let externalIndex = index - (videoInfo?.subtitleTracks.count ?? 0)
        return externalSubtitleTracks.indices.contains(externalIndex) ? externalSubtitleTracks[externalIndex] : nil
    }

    func embeddedSubtitleStream(at index: Int) -> Int {
        guard let track = subtitleTrack(at: index), track.sourceURL == nil else { return -1 }
        return track.streamIndex
    }

    var hasRenderedSubtitles: Bool {
        subtitleRenderer(at: selectedSubtitleTrackIndex) != nil
            || subtitleRenderer(at: selectedSecondarySubtitleTrackIndex) != nil
    }

    private func subtitleRenderer(at index: Int) -> LibASSRenderer? {
        guard let track = subtitleTrack(at: index) else { return nil }
        if let external = externalSubtitleTrack(at: index) {
            return external.renderer
        }
        return decoder?.subtitleRenderer(forStream: track.streamIndex)
    }

    func subtitleLayers(at time: Double) -> [SubtitleRenderLayer] {
        let audioTime = time + audioDelay
        return [
            subtitleLayer(at: audioTime - subtitleDelay, index: selectedSubtitleTrackIndex,
                          appearance: subtitleAppearance),
            subtitleLayer(at: audioTime - secondarySubtitleDelay, index: selectedSecondarySubtitleTrackIndex,
                          appearance: secondarySubtitleAppearance),
        ]
    }

    private func subtitleLayer(
        at time: Double, index: Int, appearance: SubtitleAppearance
    ) -> SubtitleRenderLayer {
        guard let track = subtitleTrack(at: index) else {
            return SubtitleRenderLayer(appearance: appearance, time: time)
        }

        if let external = externalSubtitleTrack(at: index) {
            return SubtitleRenderLayer(
                frame: external.frame(at: time), renderer: external.renderer, appearance: appearance, time: time)
        }
        let frame = subtitles[track.streamIndex]?.reversed().lazy.filter {
            $0.startTime <= time && ($0.endTime.map { time < $0 } ?? true)
        }.max { $0.startTime < $1.startTime }
        return SubtitleRenderLayer(
            frame: frame, renderer: subtitleRenderer(at: index), appearance: appearance, time: time)
    }

    func cacheScrubSubtitles(_ frames: [SubtitleFrame]) {
        for frame in frames {
            guard let streamIndex = frame.streamIndex,
                subtitles[streamIndex]?.contains(frame) != true else { continue }
            workerDidDecodeSubtitle(frame)
        }
    }

    func updateSubtitles(for time: Double) {
        guard !isRebuildingSubtitles else { return }
        // Discard small backward clock corrections during continuous playback.
        if state == .playing, playbackDirection == .forward,
            time < lastSubtitleUpdateTime, lastSubtitleUpdateTime - time < 1
        {
            return
        }
        lastSubtitleUpdateTime = time

        let layers = subtitleLayers(at: time)
        if layers[0].renderer == nil, currentSubtitle != layers[0].frame {
            currentSubtitle = layers[0].frame
        }
        if layers[1].renderer == nil, currentSecondarySubtitle != layers[1].frame {
            currentSecondarySubtitle = layers[1].frame
        }
        guard layers.contains(where: { $0.renderer != nil }) else { return }

        pendingSubtitleRender = SubtitleRenderRequest(
            layers: layers, time: time, size: viewSize, scale: contentScale, info: videoInfo)
        if subtitleRenderTask == nil {
            subtitleRenderTask = Task { [weak self] in
                await self?.renderSubtitles()
            }
        }
    }

    private func renderSubtitles() async {
        while !Task.isCancelled, let request = pendingSubtitleRender {
            pendingSubtitleRender = nil
            let frames = await request.render()
            guard !Task.isCancelled else { return }
            // A stale ASS render must never replace a newer text or bitmap frame.
            if abs(currentTime - request.time) <= 0.25 {
                if request.layers[0].renderer != nil, currentSubtitle != frames[0] {
                    currentSubtitle = frames[0]
                }
                if request.layers[1].renderer != nil, currentSecondarySubtitle != frames[1] {
                    currentSecondarySubtitle = frames[1]
                }
            }
        }
        if !Task.isCancelled { subtitleRenderTask = nil }
    }

    func cancelSubtitleRendering() {
        subtitleRenderTask?.cancel()
        subtitleRenderTask = nil
        pendingSubtitleRender = nil
    }

    func refreshSubtitles() {
        cancelSubtitleRendering()
        lastSubtitleUpdateTime = -.infinity
        updateSubtitles(for: currentTime)
    }

    func clearSubtitleFrames() {
        cancelSubtitleRendering()
        subtitles.removeAll()
        currentSubtitle = nil
        currentSecondarySubtitle = nil
        lastSubtitleUpdateTime = -.infinity
    }

    func primeSubtitles(from decoder: MediaDecoder, replacing: Bool = false) async {
        let frames = await decoder.primeSubtitles()
        guard self.decoder === decoder, !Task.isCancelled else { return }
        if replacing {
            subtitles.removeAll()
            lastSubtitleUpdateTime = -.infinity
        }
        for frame in frames { workerDidDecodeSubtitle(frame) }
    }

    func rebuildSubtitles(afterSeeking decoder: MediaDecoder) async throws {
        try Task.checkCancellation()
        guard self.decoder === decoder else { throw CancellationError() }

        // Keep the overlay visible while the destination cues are being decoded.
        cancelSubtitleRendering()
        isRebuildingSubtitles = true
        defer { isRebuildingSubtitles = false }
        await decoder.resetSubtitleState()
        try Task.checkCancellation()
        guard self.decoder === decoder else { throw CancellationError() }
        await primeSubtitles(from: decoder, replacing: true)
        try Task.checkCancellation()
        guard self.decoder === decoder else { throw CancellationError() }
    }

    func updateDisplayLinkFrameRate() {
        let fps = hasRenderedSubtitles ? 60 : videoInfo?.frameRate ?? 0
        displayLink.setPreferredFrameRate(fps > 0 ? fps : nil)
    }
}

struct SubtitleRenderRequest: Sendable {
    let layers: [SubtitleRenderLayer]
    let time: Double
    let size: CGSize
    let scale: CGFloat
    let storageSize: CGSize
    let pixelAspect: Double

    init(layers: [SubtitleRenderLayer], time: Double, size: CGSize, scale: CGFloat, info: VideoInfo?) {
        self.layers = layers
        self.time = time
        self.size = size
        self.scale = scale
        self.storageSize = info?.subtitleStorageSize ?? size
        self.pixelAspect = info?.subtitlePixelAspectRatio ?? 1
    }

    @concurrent func render() async -> [SubtitleFrame?] {
        layers.map {
            $0.render(size: size, scale: scale, storageSize: storageSize, pixelAspect: pixelAspect)
        }
    }
}
