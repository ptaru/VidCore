import Foundation

/// Short disposable history behind a paused local movie's freshly sought picture, without
/// moving the playback demuxer. Only the main actor publishes; dropping the owner cancels the read.
@MainActor
final class SurfaceHistory {
    private weak var owner: MediaDecoder?
    private var task: Task<Void, Never>?
    private weak var destination: SurfaceScrub?
    private var frames: [VideoFrame] = []

    init?(decoder: MediaDecoder, time: Double, presentation: VideoTrackInfo.Presentation,
          cached: [VideoFrame]) {
        guard time.isFinite, time > 0.05, decoder.url.isFileURL,
            decoder.selectedPlaylistID == nil, decoder.videoDecoderActor != nil else { return nil }
        owner = decoder
        if !cached.isEmpty {
            frames = cached
            return
        }
        let url = decoder.url
        let stream = decoder.selectedVideoStreamIndex
        task = Task(priority: .userInitiated) { [weak self] in
            let result = await Self.prepare(url: url, stream: stream, time: time, presentation: presentation)
            guard !Task.isCancelled, let self else { return }
            if let destination {
                destination.window.insert(result)
            } else if !result.isEmpty {
                frames = result
            }
            task = nil
        }
    }

    deinit { task?.cancel() }

    func seedIfPending(_ preroll: [VideoFrame]) {
        if frames.isEmpty { frames = preroll }
    }

    func attach(to surface: SurfaceScrub, decoder: MediaDecoder) {
        guard owner === decoder else { return }
        destination = surface
        surface.window.insert(frames)
        frames.removeAll()
    }

    @concurrent private static func prepare(
        url: URL, stream: Int, time: Double, presentation: VideoTrackInfo.Presentation
    ) async -> [VideoFrame] {
        guard !Task.isCancelled else { return [] }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let location = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isRegularFileKey]),
            location.volumeIsLocal == true, location.isRegularFile == true else { return [] }
        guard !Task.isCancelled,
            let reader = try? MediaDecoder(url: url, videoStreamIndex: stream, presentation: presentation)
        else { return [] }
        defer { reader.close() }
        guard let source = SurfaceScrubDecoder(reader) else { return [] }
        return await withTaskCancellationHandler {
            let deadline = ContinuousClock.now + .milliseconds(600)
            var history = SurfaceWindow(time: time, fps: reader.videoInfo.frameRate)
            let floor = max(0, time - 0.85)
            var seek: Double? = floor
            while !Task.isCancelled, ContinuousClock.now < deadline {
                guard let batch = try? await source.read(seekingTo: seek, historyFloor: floor) else { break }
                seek = nil
                history.insert(batch.frames.filter { $0.presentationTime >= floor && $0.presentationTime <= time },
                               byteLimit: 96 * 1024 * 1024)
                if batch.ended || batch.frames.contains(where: { $0.presentationTime >= time + history.step }) {
                    break
                }
            }
            return history.frames
        } onCancel: {
            reader.requestDemuxAbort()
        }
    }
}

extension MediaPlayer {
    func prepareSurfaceHistory(at time: Double? = nil, cached: [VideoFrame] = []) {
        guard let decoder, renderer is VideoPresentationTarget, !isSwitchingVideoTrack,
            videoTracks.indices.contains(selectedVideoTrackIndex) else { return }
        surfaceHistory = SurfaceHistory(
            decoder: decoder, time: time ?? currentTime,
            presentation: videoTracks[selectedVideoTrackIndex].presentation, cached: cached
        )
    }
}
