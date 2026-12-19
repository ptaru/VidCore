import CoreMedia
import Foundation

public struct PlayerDebugStats: Sendable {
    public var packetQueueCount: Int = 0
    public var packetQueueMax: Int = 0
    public var frameQueueCount: Int = 0
    public var frameQueueMax: Int = 0
    public var droppedFrames: Int {
        get { videoPresentation.droppedFrames }
        set { videoPresentation.droppedFrames = newValue }
    }
    public var videoPresentation = VideoRendererStatistics()
    public var renderPath: String = ""
    public var displayPeakNits: Float = 0
    public var spatialAudio: TrueHDSpatialStatistics?
    public var audioBackend: String = "Unknown"
    public var audioPacketQueueCount: Int = 0
    public var audioPacketQueueMax: Int = 0
    public var audioDiagnostics = AudioRendererDiagnostics()
    public var lastVideoPTS: Double = 0
    public var httpStatistics: [String: Double]?
    public var decoderName: String = "Unknown"
    public var syncRate: Double = 0.0
    /// Rolling content bitrates (bits per second) over the last ~2 s of decoded packets.
    public var videoBitrate: Double?
    public var audioBitrate: Double?
    public var lastSeek: SeekTiming?
    /// The latest picture-surface gesture, kept after it ends.
    public var surfaceScrub: SurfaceScrubStatistics?
}

public struct SurfaceScrubStatistics: Sendable, Equatable {
    /// Signed film seconds per second, smoothed.
    public var speed: Double
    /// The speed limit from the measured decoding rate.
    public var limit: Double
    /// Whether the position is waiting for decoded pictures.
    public var held: Bool
    /// Film seconds a glide still has to travel.
    public var glide: Double?
}

extension MediaPlayer {
    public var videoPresentationStatistics: VideoRendererStatistics {
        var result = renderer?.statistics ?? VideoRendererStatistics()
        let counts = decoder?.decodeCounts
        result.decodedFrames = counts?.total ?? 0
        result.directSoftwareFrames = counts?.directSoftware ?? 0
        result.metalAV1GrainFrames = counts?.metalAV1Grain ?? 0
        result.softwareDecode = decoder?.softwareDecode ?? SoftwareDecodeSummary()
        return result
    }

    public func refreshDebugStats(videoPTS: Double? = nil) async {
        if let videoPTS = videoPTS {
            lastVideoPTS = videoPTS
        }
        monitorProcessingLoad()
        guard isDebugOverlayVisible else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastStatsUpdateTime < 0.2 {
            return
        }
        lastStatsUpdateTime = now

        let queueCount = await packetQueue.count
        let queueMax = packetQueue.maxSize
        let audioQueue = await worker.audioQueueStats()
        let bitrates = await worker.bitrateStats()
        let spatialAudio = await worker.spatialStatistics()
        let rendererStats = videoPresentationStatistics
        let audioBackend: String
        let audioDiag: AudioRendererDiagnostics
        if let system = audioOutput as? SystemAudioRenderer, let format = system.bitstream.activeFormatName {
            audioBackend = "Bitstream (\(format))"
            audioDiag = await system.diagnostics()
        } else if let system = audioOutput as? SystemAudioRenderer {
            audioBackend = await system.spatialLayout.map { "\(spatialAudio?.codec ?? "Spatial") (\($0.name) APAC)" } ?? decoder?.compressedAudioFormat.map {
                "System (\(Self.fourCC($0.description)) passthrough)"
            } ?? "System"
            audioDiag = await system.diagnostics()
        } else {
            audioBackend = "AudioEngine"
            audioDiag = AudioRendererDiagnostics()
        }
        let syncRate = playbackClock.rate
        let decoderName = decoder?.videoInfo.decoderName ?? "Unknown"

        debugStats.httpStatistics = decoder?.demuxerActor.httpStatistics
        debugStats.packetQueueCount = queueCount
        debugStats.packetQueueMax = queueMax
        debugStats.audioPacketQueueCount = audioQueue.count
        debugStats.audioPacketQueueMax = audioQueue.max
        debugStats.audioDiagnostics = audioDiag
        debugStats.frameQueueCount = rendererStats.queuedFrames
        debugStats.frameQueueMax = rendererStats.queueCapacity
        debugStats.videoPresentation = rendererStats
        debugStats.renderPath = rendererStats.renderMode
        debugStats.displayPeakNits = rendererStats.displayPeakNits
        debugStats.audioBackend = audioBackend
        debugStats.spatialAudio = spatialAudio
        debugStats.lastVideoPTS = lastVideoPTS
        debugStats.syncRate = syncRate
        debugStats.lastSeek = lastSeekTiming
        debugStats.decoderName = decoderName
        debugStats.videoBitrate = bitrates.video
        debugStats.audioBitrate = bitrates.audio
    }

    nonisolated static func fourCC(_ description: CMAudioFormatDescription) -> String {
        let id = CMFormatDescriptionGetMediaSubType(description)
        let bytes = [24, 16, 8, 0].map { UInt8((id >> $0) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii) ?? "\(id)"
    }
}
