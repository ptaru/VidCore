import CoreVideo
import SwiftUI
import VidCoreEngine

struct VidPlayerDebugOverlay: View {
    let frame: VideoFrame
    let videoInfo: VideoInfo?
    let debugStats: PlayerDebugStats?
    let selectedAudioTrackIndex: Int
    let selectedSubtitleTrackIndex: Int
    let playbackRate: Double
    let currentTime: Double
    var onCopySection: ((DebugSection) -> Void)? = nil
    var sections: [DebugSection] = DebugSection.allCases
    /// Compact non-interactive styling when overlaid directly on the video.
    var isVideoOverlay: Bool = false
    /// Top inset for the on-video overlay so it clears the window title bar.
    var videoOverlayTopInset: CGFloat = 12
    /// The AirPlay stream's diagnostics; nil when not streaming or not yet measured.
    var airPlay: AirPlayDebugMetrics? = nil

    @State private var expandedSections: Set<DebugSection> = Set(DebugSection.allCases)
    @State private var isAudioTracksExpanded = true
    @State private var isSubtitleTracksExpanded = true
    @State private var copiedSection: DebugSection?
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    var body: some View {
        Group {
            if isVideoOverlay {
                #if os(iOS)
                Group {
                    if verticalSizeClass == .compact {
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(sections, id: \.self) { section in
                                videoOverlayCard(section)
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(sections, id: \.self) { section in
                                videoOverlayCard(section)
                            }
                        }
                    }
                }
                .padding(.top, videoOverlayTopInset)
                .padding([.horizontal, .bottom], 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .allowsHitTesting(false)
                #else
                HStack(alignment: .top, spacing: 8) {
                    ForEach(sections, id: \.self) { section in
                        videoOverlayCard(section)
                    }
                }
                .padding(.top, videoOverlayTopInset)
                .padding([.horizontal, .bottom], 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .allowsHitTesting(false)
                #endif
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(sections, id: \.self) { section in
                            debugSection(section) {
                                sectionContent(for: section)
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .font(.system(size: isVideoOverlay ? 10 : 11, design: .monospaced))
        .foregroundColor(.white)
    }

    @ViewBuilder
    private func sectionContent(for section: DebugSection) -> some View {
        switch section {
        case .pipeline:
            pipelineTimingContent
        case .video:
            videoColorContent
        case .audio:
            audioSubtitleMetadataContent
        case .airPlay:
            AirPlayDebugRows(metrics: airPlay)
        }
    }

    private func videoOverlayCard(_ section: DebugSection) -> some View {
        DebugOverlayCard(title: section.title) {
            sectionContent(for: section)
        }
    }

    private var headerVerticalPadding: CGFloat {
        #if os(iOS)
        if !isVideoOverlay { return 3 }
        #endif
        return 7
    }

    private func debugSection<Content: View>(
        _ section: DebugSection,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isExpanded = expandedSections.contains(section)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    if isExpanded {
                        expandedSections.remove(section)
                    } else {
                        expandedSections.insert(section)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .frame(width: 10)
                        Text(section.title)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    #if os(iOS)
                    .padding(.vertical, isVideoOverlay ? 0 : 10)
                    #endif
                }
                .buttonStyle(.plain)

                if let onCopySection {
                    Button {
                        onCopySection(section)
                        copiedSection = section
                        Task {
                            try? await Task.sleep(for: .seconds(1))
                            if copiedSection == section { copiedSection = nil }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: copiedSection == section ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10))
                            if copiedSection == section {
                                Text("Copied")
                                    .font(.system(size: 10))
                            }
                        }
                        .foregroundColor(copiedSection == section ? .green : .secondary)
                        #if os(iOS)
                        .padding(.vertical, isVideoOverlay ? 0 : 10)
                        .padding(.horizontal, isVideoOverlay ? 0 : 8)
                        .contentShape(Rectangle())
                        #endif
                    }
                    .buttonStyle(.plain)
                    .help("Copy \(section.title)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, headerVerticalPadding)

            if isExpanded {
                Divider().background(Color.white.opacity(0.12))
                VStack(alignment: .leading, spacing: 5) {
                    content()
                }
                .padding(10)
            }
        }
        .background(Color.white.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var pipelineTimingContent: some View {
        if let info = videoInfo {
            debugRow("Container", info.containerName)
            if let http = debugStats?.httpStatistics {
                debugRow("HTTP", String(format: "%.0f requests · %.1f MB received",
                                        http["requests"] ?? 0, (http["receivedBytes"] ?? 0) / 1e6))
            }
            if let demuxer = info.demuxer {
                debugRow("Demuxer", demuxer.name,
                         color: demuxer.name == DemuxerSummary.nativeName ? .green : .white)
                if let index = demuxer.index { debugRow("Seek Index", index) }
                if let reason = demuxer.fallbackReason { debugRow("Native Fallback", reason, color: .orange) }
            }
            debugRow("Codec", info.codecName.uppercased())
            debugRow(
                "HW Path",
                info.isHardwareAccelerated ? "Active" : "Software",
                color: info.isHardwareAccelerated ? .green : .orange
            )
            if info.didSynthesizeExtradata {
                debugRow("Extradata", "Synthesised", color: .green)
            }
        }

        if let stats = debugStats {
            Group {
                debugRow("Decoder", stats.decoderName)
                if let row = Self.bitrateRow(stats.videoBitrate, nominal: videoInfo?.nominalVideoBitRate) {
                    debugRow("Video Bitrate", row)
                }
                if let row = Self.bitrateRow(stats.audioBitrate, nominal: videoInfo?.nominalAudioBitRate) {
                    debugRow("Audio Bitrate", row)
                }
                if let overall = videoInfo?.nominalContainerBitRate {
                    debugRow("File Bitrate", Self.formatBitrate(Double(overall)))
                }

                let pqPct =
                    Double(stats.packetQueueCount) / Double(max(1, stats.packetQueueMax)) * 100

                // Pad current count based on max value digits to prevent jumping
                let pqWidth = String(stats.packetQueueMax).count
                let pqLabel = String(
                    format: "%\(pqWidth)d/\(stats.packetQueueMax)", stats.packetQueueCount)

                debugBar("Packet Queue", percent: pqPct, label: pqLabel)

                let fqPct =
                    Double(stats.frameQueueCount) / Double(max(1, stats.frameQueueMax)) * 100
                let fqWidth = String(stats.frameQueueMax).count
                let fqLabel = String(
                    format: "%\(fqWidth)d/\(stats.frameQueueMax)", stats.frameQueueCount)
                debugBar("Frame Queue", percent: fqPct, label: fqLabel)
                debugRow(
                    "Dropped", "\(stats.droppedFrames)",
                    color: stats.droppedFrames > 0 ? .orange : .green
                )
                let video = stats.videoPresentation
                debugRow("Decoded / scheduled", "\(video.decodedFrames) / \(video.scheduledFrames)")
                let software = video.softwareDecode
                if video.directSoftwareFrames > 0 || software.totalFallbackFrames > 0 {
                    debugRow("Direct / converted", "\(video.directSoftwareFrames) / \(software.totalFallbackFrames)",
                             color: software.totalFallbackFrames > 0 ? .orange : .green)
                    if let reason = software.fallbackFrames.max(by: { $0.value < $1.value })?.key {
                        debugRow("Fallback", reason)
                    }
                    let copied = software.convertedBytes + software.packedBytes + software.cpuGrainBytes
                    debugRow("CPU bytes written", ByteCountFormatter.string(fromByteCount: copied, countStyle: .memory))
                    debugRow("Pool live / peak / surfaces",
                             "\(software.poolLive) / \(software.poolPeakLive) / \(software.poolSurfacesCreated)")
                }
                debugRow("Metal submitted / presented", "\(video.metalSubmittedFrames) / \(video.presentedFrames)")
                if video.nativeSubmittedFrames > 0 || video.nativeBackpressureSkips > 0 {
                    debugRow("Native submitted / inferred", "\(video.nativeSubmittedFrames) / \(video.nativeInferredPresentedFrames)")
                    debugRow("Native backpressure skips", "\(video.nativeBackpressureSkips)")
                }
                if video.reconstructedFrames > 0 || video.reconstructionFailures > 0 || video.reconstructionMisses > 0 {
                    debugRow("Reconstructed / failed", "\(video.reconstructedFrames) / \(video.reconstructionFailures)")
                    debugRow("Reconstruction misses", "\(video.reconstructionMisses)")
                }
                debugRow("Render Path", stats.renderPath)
                if let seek = stats.lastSeek {
                    debugRow("Last Seek", Self.formatSeek(seek))
                }
                if let scrub = stats.surfaceScrub {
                    debugRow("Surface Scrub", Self.formatScrub(scrub), color: scrub.held ? .orange : .white)
                }
                if !video.enhancement.isEmpty {
                    debugRow("VideoToolbox", video.enhancement)
                }
                if !video.processingChain.isEmpty {
                    debugRow("Processing", video.processingChain)
                }
                if video.renderGPUMilliseconds > 0 {
                    debugRow("GPU Time", String(format: "%.2f ms", video.renderGPUMilliseconds))
                }
                if video.neuralMilliseconds > 0 {
                    debugRow("Neural Time", String(format: "%.2f ms", video.neuralMilliseconds))
                }
                ForEach(Array(video.passTimings.enumerated()), id: \.offset) { _, pass in
                    debugRow("  \(pass.name)", String(format: "%.2f ms", pass.milliseconds))
                }
                if let peak = video.measuredPeakNits {
                    debugRow("Measured Peak", String(format: "%.0f nits", peak))
                }
                if video.processingQualityReduction > 0 {
                    debugRow("Quality", "Reduced \(video.processingQualityReduction) step\(video.processingQualityReduction == 1 ? "" : "s")", color: .orange)
                }
                if !video.failedShaders.isEmpty {
                    debugRow("Shader Errors", video.failedShaders.joined(separator: ", "), color: .red)
                }
                if let neuralError = video.neuralModelError {
                    debugRow("Neural Error", neuralError, color: .red)
                }
                if !video.gpuMemory.isEmpty {
                    debugRow("GPU Memory", video.gpuMemory)
                }
                if !video.unavailableStages.isEmpty {
                    debugRow("Fallbacks", video.unavailableStages.joined(separator: "\n"), color: .orange)
                }
                if stats.displayPeakNits > 100 {
                    debugRow("Display Peak", String(format: "%.0f nits", stats.displayPeakNits))
                }
            }
        }

        Divider().background(Color.white.opacity(0.15))

        Group {
            debugRow("PTS", String(format: "%.3fs", frame.presentationTime))
            debugRow("Clock", String(format: "%.3fs", currentTime))
            if let stats = debugStats {
                debugRow("Clock Rate", String(format: "%.2fx", stats.syncRate))
                debugRow("Last PTS", String(format: "%.3fs", stats.lastVideoPTS))
            }
            // Against the picture on screen: `frame` is the latest handed to the renderer, which
            // runs ahead of the screen by the queue's depth.
            let shown = debugStats?.videoPresentation.displayedPresentationTime ?? frame.presentationTime
            debugRow("Clock Drift", String(format: "%+.3fs", currentTime - shown))
            if let info = videoInfo {
                let frameVal = frame.presentationTime * info.frameRate
                let frameNumberStr = frameVal.isFinite ? "\(Int(frameVal.rounded()))" : "Unknown"
                debugRow("Frame #", frameNumberStr)
            }
            debugRow("Speed", String(format: "%.2fx", playbackRate))
        }
    }

    @ViewBuilder
    private var videoColorContent: some View {
        if let info = videoInfo {
            debugRow("Resolution", "\(info.width)×\(info.height)")
            debugRow("Frame Rate", String(format: "%.2f fps", info.frameRate))
            debugRow("Duration", String(format: "%.2fs", info.duration))
            debugRow("Aspect", String(format: "%.3f", info.displayAspectRatio))
        }

        let pixelInfo = pixelFormatInfo(from: frame.pixelBuffer)
        debugRow("Pixel Format", pixelInfo.format)
        debugRow("Bit Depth", pixelInfo.bitDepth)

        let presentation = debugStats?.videoPresentation
        if let presentation, showsScanSection(presentation) {
            Divider().background(Color.white.opacity(0.15))

            debugRow("Scan", scanDescription(presentation.fieldOrder))
            let telecine = telecineDescription(presentation)
            debugRow("Telecine", telecine.text, color: telecine.color)
            debugRow("Deinterlace", presentation.deinterlaceMode.label)
            if let combing = presentation.combingAverage {
                debugRow("Combing", String(format: "%.2f%% avg", combing * 100))
            }
        }

        Divider().background(Color.white.opacity(0.15))

        if let info = videoInfo {
            debugRow("Transfer", "\(info.transferFunctionName) (\(info.colorTransfer))")
            debugRow("Primaries", "\(info.colorPrimariesName) (\(info.colorPrimaries))")
            debugRow("Matrix", "\(info.colorSpaceName) (\(info.colorSpace))")
            debugRow("Range", "\(info.colorRangeName) (\(info.colorRange))")

            if frame.doviProfile > 0 {
                debugRow("Dolby Vision", "Profile \(frame.doviProfile)")
            }

            if info.isHDR || info.isDolbyVision {
                debugRow("HDR Mode", "Active", color: .green)
                if let maxCLL = info.maxContentLightLevel {
                    debugRow("MaxCLL", "\(maxCLL) nits")
                }
                if let maxFALL = info.maxFrameAverageLightLevel {
                    debugRow("MaxFALL", "\(maxFALL) nits")
                }
                debugRow("Content Peak", String(format: "%.0f nits", info.contentPeakNits))

                if frame.ambientLightMetadata != nil {
                    debugRow("Ambient Light", "Present", color: .green)
                }
            } else {
                debugRow("SDR", "Active")
            }
        }
    }

    @ViewBuilder
    private var audioSubtitleMetadataContent: some View {
        if let info = videoInfo {
            if let audioFormat = audioFormatSummary(from: info) {
                debugRow("Audio Format", audioFormat)
            }
        }
        if let stats = debugStats {
            let diag = stats.audioDiagnostics
            debugRow("Audio Path", stats.audioBackend)
            if let spatial = stats.spatialAudio {
                let selection = spatial.automaticLayout ? "Automatic" : "Manual"
                let rate = spatial.outputSampleRate.map { String(format: "%.1f kHz", $0 / 1000) } ?? "Unknown rate"
                debugRow("Output", "\(selection) · \(rate)")
                debugRow("APAC", "\(spatial.bitrate / 1000) kbps · \(spatial.encoderPrimingFrames) priming frames")
                debugRow("Active Objects", "\(spatial.activeObjects) / \(spatial.objects)")
                if let energy = spatial.heightEnergyPercent {
                    debugRow("Height Energy", String(format: "%.1f%%", energy))
                }
                if let peak = spatial.inputPeakDBFS {
                    debugRow("Input Peak", String(format: "%.2f dBFS", peak))
                }
                debugRow("Max Reduction", String(format: "%.2f dB", spatial.maximumReductionDB))
                debugRow("Concealment", String(format: "%.1f ms · %d events · %.1f ms longest",
                    Double(spatial.concealedFrames) / 48, spatial.recoveryEvents, Double(spatial.longestLossFrames) / 48))
            }
            debugRow("Audio Queue", "\(stats.audioPacketQueueCount) / \(stats.audioPacketQueueMax)")
            if diag.bufferedHeadroomMs > 0 {
                debugRow(
                    "Audio Headroom",
                    String(format: "%.0f ms", diag.bufferedHeadroomMs),
                    color: diag.bufferedHeadroomMs < 100 ? .orange : .white
                )
            }
            if diag.ptsDiscontinuities > 0 {
                debugRow(
                    "Audio Jumps",
                    String(format: "%d (last %+.1f ms)", diag.ptsDiscontinuities, diag.lastDiscontinuityMs),
                    color: .orange
                )
            }
            if diag.automaticFlushes > 0 {
                debugRow("Auto Flushes", "\(diag.automaticFlushes)", color: .red)
            }
        }

        if let info = videoInfo, !info.audioTracks.isEmpty {
            trackSectionHeader(
                title: "Audio Tracks (\(info.audioTracks.count))",
                isExpanded: isAudioTracksExpanded,
                onToggle: { isAudioTracksExpanded.toggle() }
            )
            if isAudioTracksExpanded {
                trackList(
                    items: info.audioTracks,
                    selectedIndex: selectedAudioTrackIndex,
                    displayName: { $0.displayName },
                    isDefault: { $0.isDefault }
                )
            }
            Divider().background(Color.white.opacity(0.15))
        } else if let info = videoInfo, info.audioTracks.isEmpty {
            debugRow("Audio", "None", color: .gray)
            Divider().background(Color.white.opacity(0.15))
        }

        if let info = videoInfo, !info.subtitleTracks.isEmpty {
            trackSectionHeader(
                title: "Subtitles (\(info.subtitleTracks.count))",
                isExpanded: isSubtitleTracksExpanded,
                onToggle: { isSubtitleTracksExpanded.toggle() }
            )
            if isSubtitleTracksExpanded {
                trackList(
                    items: info.subtitleTracks,
                    selectedIndex: selectedSubtitleTrackIndex,
                    displayName: { $0.detailedName },
                    isDefault: { $0.isDefault }
                )
            }
        } else if let info = videoInfo, info.subtitleTracks.isEmpty {
            debugRow("Subtitles", "None", color: .gray)
        }
    }

    private static func bitrateRow(_ live: Double?, nominal: Int?) -> String? {
        switch (live, nominal) {
        case let (live?, nominal?): "\(formatBitrate(live)) (nominal \(formatBitrate(Double(nominal))))"
        case let (live?, nil): formatBitrate(live)
        case let (nil, nominal?): "– (nominal \(formatBitrate(Double(nominal))))"
        case (nil, nil): nil
        }
    }

    private static func formatBitrate(_ bitsPerSecond: Double) -> String {
        bitsPerSecond >= 1_000_000
            ? String(format: "%.1f Mb/s", bitsPerSecond / 1_000_000)
            : String(format: "%.0f kb/s", bitsPerSecond / 1_000)
    }

    static func formatScrub(_ scrub: SurfaceScrubStatistics) -> String {
        var text = String(format: "%+.1f× of %.1f×", scrub.speed, scrub.limit)
        if scrub.held { text += ", held" }
        if let glide = scrub.glide { text += String(format: ", glide %.1f s", abs(glide)) }
        return text
    }

    static func formatSeek(_ seek: SeekTiming) -> String {
        var parts: [String] = []
        if seek.path == .buffered { parts.append("buffered") }
        if seek.waitMilliseconds >= 1 { parts.append(String(format: "wait %.0f", seek.waitMilliseconds)) }
        if let anchor = seek.anchorMilliseconds { parts.append(String(format: "anchor %.0f", anchor)) }
        if let enhancement = seek.enhancementAnchorMilliseconds {
            parts.append(String(format: "EL %.0f", enhancement))
        }
        if let decode = seek.decodeMilliseconds {
            let skipped = seek.skippedFrames ?? 0
            parts.append(skipped > 0
                ? String(format: "decode %.0f (%d fr, %d skipped)", decode, seek.decodedFrames ?? 0, skipped)
                : String(format: "decode %.0f (%d fr)", decode, seek.decodedFrames ?? 0))
        }
        if let resume = seek.resumeMilliseconds { parts.append(String(format: "resume %.0f", resume)) }
        return String(format: "%.0f ms · ", seek.firstFrameMilliseconds) + parts.joined(separator: ", ")
    }

    private func debugRow(_ label: String, _ value: String, color: Color = .white) -> some View {
        DebugRow(label: label, value: value, color: color)
    }

    private func debugBar(_ label: String, percent: Double, label valueLabel: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.gray.opacity(0.3))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(percent > 80 ? Color.green : percent > 40 ? Color.yellow : Color.red)
                        .frame(width: g.size.width * CGFloat(min(max(percent, 0), 100) / 100.0))
                }
            }
            .frame(width: 60, height: 6)

            Text(valueLabel)
                .foregroundColor(.white)
        }
    }

    private func trackSectionHeader(title: String, isExpanded: Bool, onToggle: @escaping () -> Void)
        -> some View
    {
        Button(action: onToggle) {
            HStack {
                Text(title)
                    .fontWeight(.semibold)
                    .foregroundColor(.white.opacity(0.9))
                Spacer()
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
            #if os(iOS)
            .padding(.vertical, isVideoOverlay ? 0 : 10)
            #endif
        }
        .buttonStyle(.plain)
    }

    private func trackList<Item: Identifiable>(
        items: [Item],
        selectedIndex: Int,
        displayName: @escaping (Item) -> String,
        isDefault: @escaping (Item) -> Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let isSelected = index == selectedIndex
                HStack(spacing: 6) {
                    Text(isSelected ? "●" : "○")
                        .foregroundColor(isSelected ? .green : .secondary)
                        .font(.system(size: 8))
                    let name = displayName(item)
                    Text(name)
                        .foregroundColor(isSelected ? .green : .white)
                        .fontWeight(isSelected ? .bold : .regular)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .textSelection(.enabled)
                        .help(name)
                    if isDefault(item) {
                        Text("Default")
                            .font(.system(size: 9))
                            .foregroundColor(.yellow)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.yellow.opacity(0.2))
                            .cornerRadius(2)
                    }
                    Spacer()
                }
                .padding(.leading, 8)
                .padding(.vertical, 1)
            }
        }
    }

    /// Whether the stream is doing anything interesting with interlacing; hidden for plain progressive.
    private func showsScanSection(_ stats: VideoRendererStatistics) -> Bool {
        stats.isInterlaced || stats.isSoftTelecine || stats.isHardTelecine
            || stats.deinterlaceMode == .forced
    }

    private func scanDescription(_ fieldOrder: VideoFieldOrder) -> String {
        switch fieldOrder {
        case .progressive: return "Progressive"
        case .topFirst: return "Interlaced (TFF)"
        case .bottomFirst: return "Interlaced (BFF)"
        }
    }

    private func telecineDescription(_ stats: VideoRendererStatistics) -> (text: String, color: Color) {
        // Only automatic deinterlacing measures combing, so other modes cannot tell.
        guard stats.deinterlaceMode == .automatic else { return ("—", .gray) }
        if stats.isHardTelecine {
            return ("Hard (field match)", .green)
        }
        if stats.isSoftTelecine {
            return ("Soft (repeat flags)", .green)
        }
        return ("None", .gray)
    }

    private func audioFormatSummary(from info: VideoInfo) -> String? {
        var parts: [String] = []
        if let codec = info.audioCodecName, !codec.isEmpty {
            parts.append(codec.uppercased())
        }
        if let rate = info.audioSampleRate, rate > 0 {
            parts.append("\(rate) Hz")
        }
        if let channels = info.audioChannels, channels > 0 {
            parts.append("\(channels)ch")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    private func pixelFormatInfo(from pixelBuffer: CVPixelBuffer?) -> (
        format: String, bitDepth: String
    ) {
        guard let pixelBuffer = pixelBuffer else {
            return ("Compressed (A/V Layer)", "See Codec")
        }

        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)

        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            return ("NV12", "8-bit")
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return ("NV12 Full", "8-bit")
        case kCVPixelFormatType_420YpCbCr8Planar:
            return ("I420", "8-bit")
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            return ("P010", "10-bit")
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return ("P010 Full", "10-bit")
        case kCVPixelFormatType_32BGRA:
            return ("BGRA", "8-bit")
        case kCVPixelFormatType_64RGBALE:
            return ("RGBA16", "16-bit")
        case kCVPixelFormatType_4444AYpCbCr16:
            return ("YUV444-16", "16-bit")
        default:
            let chars = [
                Character(UnicodeScalar((format >> 24) & 0xFF)!),
                Character(UnicodeScalar((format >> 16) & 0xFF)!),
                Character(UnicodeScalar((format >> 8) & 0xFF)!),
                Character(UnicodeScalar(format & 0xFF)!),
            ]
            return (String(chars), "Unknown")
        }
    }

}

/// A toggle per debug section, then Show All / Hide All, for the menu bar and video context menu.
/// AirPlay's is listed only while streaming.
struct DebugOverlayToggles: View {
    @Binding var sections: Set<DebugSection>
    let isAirPlayActive: Bool

    private var listed: [DebugSection] {
        DebugSection.allCases.filter { $0 != .airPlay || isAirPlayActive }
    }

    var body: some View {
        ForEach(listed, id: \.self) { section in
            Toggle(section.title, isOn: Binding(
                get: { sections.contains(section) },
                set: { enabled in
                    if enabled {
                        sections.insert(section)
                    } else {
                        sections.remove(section)
                    }
                }
            ))
        }

        Divider()

        Button(sections.isEmpty ? "Show All" : "Hide All") {
            sections = sections.isEmpty ? Set(listed) : []
        }
    }
}

struct DebugRow: View {
    let label: String
    let value: String
    var color: Color = .white

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            Text(value)
                .foregroundColor(color)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

struct DebugOverlayCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .fontWeight(.bold)
                .foregroundColor(.white)
                .padding(.bottom, 2)
            content
        }
        .padding(8)
        .frame(width: 280, alignment: .topLeading)
        .background(Color.black.opacity(0.72))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

enum DebugSection: String, CaseIterable, Equatable, Hashable {
    // Raw values are the `--debug-overlay` names, matched lowercased.
    case pipeline, video, audio
    case airPlay = "airplay"

    var title: String {
        switch self {
        case .pipeline: "Pipeline & Timing"
        case .video: "Video & Colour"
        case .audio: "Audio, Subtitles & Metadata"
        case .airPlay: "AirPlay"
        }
    }

    /// Parses launch arguments such as `--debug-overlay`, `--debug-overlay=pipeline,video`,
    /// or `--debug-overlay pipeline,video` (or `all`).
    static func launchOverlaySections(
        from arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Set<DebugSection> {
        var result: Set<DebugSection> = []
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "--debug-overlay" {
                if i + 1 < arguments.count, !arguments[i + 1].hasPrefix("-") {
                    result.formUnion(parseSectionList(arguments[i + 1]))
                    i += 1
                } else {
                    result.formUnion(allCases)
                }
            } else if arg.hasPrefix("--debug-overlay=") {
                let value = String(arg.dropFirst("--debug-overlay=".count))
                result.formUnion(parseSectionList(value))
            }
            i += 1
        }
        return result
    }

    private static func parseSectionList(_ value: String) -> Set<DebugSection> {
        let tokens = value.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if tokens.isEmpty || tokens.contains("all") {
            return Set(allCases)
        }
        return Set(tokens.compactMap(DebugSection.init(rawValue:)))
    }
}
