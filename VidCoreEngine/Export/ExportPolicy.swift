import Foundation

// Rules turning a request into runnable export settings, shared by the export sheet and CLI.

extension ExportContainer {
    public var codecs: [ExportVideoCodec] {
        switch self {
        case .gif: []
        case .mp4: [.hevc, .h264, .copy]
        case .mov, .mkv: [.hevc, .h264, .proRes422HQ, .copy]
        }
    }

    /// Container for `url`'s extension, or Matroska for formats exports can't write.
    public static func forSaving(_ url: URL) -> ExportContainer {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v": .mp4
        case "mov", "qt": .mov
        default: .mkv
        }
    }

    /// Whether the container can store a stream of `codec` (an FFmpeg codec name).
    public func holds(codecNamed codec: String) -> Bool {
        guard let muxerName else { return true }
        return FFmpegMuxer.format(muxerName, supportsCodecNamed: codec)
    }
}

extension ExportSettings {
    /// Output heights offered besides the source size.
    public static let offeredHeights = [480, 720, 1080, 1440, 2160]

    /// Drops a trim selection covering the entire video, which exports identically to the whole file.
    public static func effectiveTrimSelection(_ selection: ClosedRange<Double>?, duration: Double) -> ClosedRange<Double>? {
        guard let selection else { return nil }
        if selection.lowerBound <= 0 && selection.upperBound >= duration { return nil }
        return selection
    }

    /// The settings as an export runs them: at `range`, and for copy without picture
    /// adjustments (a copy can't apply them), but keeping rotation/flips for the display matrix.
    public func effective(range: ClosedRange<Double>?) -> ExportSettings {
        var settings = self
        settings.range = range
        if settings.videoCodec == .copy {
            settings.picture = VideoPictureAdjustments()
            settings.geometry = settings.geometry.orientation
        }
        return settings
    }

    /// Dynamic range choices valid for `source`, container and codec; empty when only SDR is possible.
    public func dynamicRanges(for source: ExportSource) -> [ExportDynamicRange] {
        guard source.isHDR, container != .gif, videoCodec != .copy, videoCodec != .h264 else { return [] }
        var ranges: [ExportDynamicRange] = [.automatic, .sdr, .hdr10]
        if videoCodec == .hevc, container == .mp4 || container == .mkv, source.canExportDolbyVision {
            ranges.append(.dolbyVision)
        }
        return ranges
    }

    public mutating func conformCodecToContainer() {
        if container != .gif, !container.codecs.contains(videoCodec) { videoCodec = .hevc }
    }

    public mutating func conformDynamicRange(to source: ExportSource?) {
        guard let source else {
            dynamicRange = .automatic
            return
        }
        if !dynamicRanges(for: source).contains(dynamicRange) { dynamicRange = .automatic }
    }

    /// Why these settings can't export `source`, in words, without repeats.
    public func problemMessages(for source: ExportSource) -> [String] {
        problems(for: source) { $0.holds(codecNamed: $1) }
            .map(\.message)
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    /// Processing context for exporting `source` at `geometry`; nil source means SDR with no scaling.
    public func processingContext(for source: ExportSource?, geometry: VideoDisplayGeometry) -> VideoProcessingContext {
        let isGIF = container == .gif
        guard let source else {
            return VideoProcessingContext(
                isAllOptions: false, isExport: true, isHDR: false, isPQ: false,
                isGIF: isGIF, isUpscaling: false, isDownscaling: false)
        }
        let outputSize = ExportVideoPlan.size(size, source: source, geometry: geometry)
        return VideoProcessingContext(
            isAllOptions: false,
            isExport: true,
            isNativeDolbyVision: false,
            isHDR: source.isHDR,
            isPQ: source.isPQ || source.doviProfile == 5,
            isDoViProfile5: source.doviProfile == 5,
            isExportingToSDR: color(for: source) == .sdr,
            isGIF: isGIF,
            isUpscaling: outputSize.width > source.width || outputSize.height > source.height,
            isDownscaling: outputSize.width < source.width || outputSize.height < source.height,
            sourceWidth: source.width,
            isExternalDisplay: false
        )
    }

    /// Suggested output name: the source name with the container extension, marked so it never matches the source.
    public func suggestedName(for sourceURL: URL) -> String {
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let ext = container.fileExtension
        if range != nil { return "\(base) (Trimmed).\(ext)" }
        return sourceURL.pathExtension.caseInsensitiveCompare(ext) == .orderedSame
            ? "\(base) (Export).\(ext)" : "\(base).\(ext)"
    }
}

extension ExportSource {
    /// Describes Dolby Vision reconstruction for `color`, or nil when nothing changes; `hasFullEnhancementLayer` is nil when unknown.
    public func reconstructionNote(color: ExportColor, hasFullEnhancementLayer: Bool?) -> String? {
        Self.reconstructionNote(color: color, doviProfile: doviProfile, hasFullEnhancementLayer: hasFullEnhancementLayer)
    }

    public static func reconstructionNote(color: ExportColor, doviProfile: Int?, hasFullEnhancementLayer: Bool?) -> String? {
        guard color != .sdr || doviProfile != nil, let doviProfile else { return nil }
        let target = color == .dolbyVision ? "Dolby Vision 8.1" : color == .sdr ? "SDR" : "HDR10"
        switch (doviProfile, hasFullEnhancementLayer) {
        case (5, _): return "Profile 5 pictures are converted to BT.2020 PQ for \(target)."
        case (7, true?): return "The full enhancement layer (FEL) is baked into every \(target) picture."
        case (7, false?): return "The enhancement layer is minimal (MEL) and carries no picture detail; the base layer is used as is."
        case (7, nil): return "A full enhancement layer (FEL), if the file has one, is baked into every \(target) picture."
        default: return nil
        }
    }
}

extension ExportOutcome {
    public var note: String? {
        guard startMovedEarlier >= 0.001 else { return nil }
        let seconds = startMovedEarlier.formatted(.number.precision(.fractionLength(0...2)))
        return "Starts \(seconds) s earlier than the selection, at the keyframe before it: copying can only cut at keyframes."
    }
}
