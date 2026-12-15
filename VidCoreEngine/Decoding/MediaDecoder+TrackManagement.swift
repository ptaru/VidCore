import Foundation

extension MediaDecoder {
    public func getAudioTracks() -> [AudioTrackInfo] {
        return videoInfo.audioTracks
    }

    /// Stream index, or -1 if no audio is selected or the decoder is closed.
    public func selectedAudioStreamIndex() async -> Int {
        if checkIsClosed() {
            return -1
        }

        return Int(await demuxerActor.selectedAudioStreamIndex())
    }

    /// Reinitialises the audio decoder for the new codec; false on error or when closed/unavailable.
    public func switchAudioTrack(to streamIndex: Int) async -> Bool {
        guard !checkIsClosed() else {
            return false
        }

        let index = Int32(streamIndex)
        guard let configuration = await demuxerActor.getAudioDecoderConfig(forStream: index) else {
            return false
        }
        let config = configuration.values
        if let decoderActor = self.decoderActor {
            guard await decoderActor.switchAudioStream(configuration) else { return false }
        } else {
            guard let dec = try? FFmpegDecoder(demuxerConfig: config) else { return false }
            self.decoderActor = DecoderActor(decoder: dec)
        }
        guard await demuxerActor.selectAudioStream(index) else { return false }
        let passthrough = Self.makeAudioPassthrough(config: config)
        let external = withLock { () -> ExternalAudioSource? in
            audioPassthrough = passthrough
            audioStreamConfig = config
            defer { externalAudio = nil }
            return externalAudio
        }
        await external?.close()
        return true
    }

    public func getSubtitleTracks() -> [SubtitleTrackInfo] {
        return videoInfo.subtitleTracks
    }

    /// The stream index, or -1 if none is selected or the decoder is closed.
    public func selectedSubtitleStreamIndex() async -> Int {
        if checkIsClosed() {
            return -1
        }

        return Int(await demuxerActor.selectedSubtitleStreamIndex())
    }

    func selectSubtitleStreams(primary: Int, secondary: Int) async -> Bool {
        guard !checkIsClosed() else { return false }
        var selections: [Int: SubtitleTrackDecoder] = [:]
        let previous = withLock { subtitleDecoders }
        for index in [primary, secondary] where index >= 0 {
            if let existing = previous[index] {
                selections[index] = existing
                continue
            }
            guard let track = videoInfo.subtitleTracks.first(where: { $0.streamIndex == index }),
                let config = await demuxerActor.getSubtitleDecoderConfig(forStream: Int32(index)),
                let decoder = try? SubtitleTrackDecoder(
                    track: track, config: config, videoInfo: videoInfo, fonts: subtitleFonts)
            else { return false }
            selections[index] = decoder
        }

        guard !Task.isCancelled,
            await demuxerActor.selectSubtitleStreams(primary: Int32(primary), secondary: Int32(secondary))
        else { return false }
        return withLock {
            guard !isClosed else { return false }
            subtitleDecoders = selections
            return true
        }
    }
}
