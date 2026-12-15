// Plans an AirPlay session's multivariant HLS stream from source facts; AirPlayHLSStream builds it.

import Foundation
import os

/// One HLS media segment over source time.
struct AirPlaySegmentWindow: Sendable, Equatable {
    let index: Int
    let start: Double
    let end: Double
    var duration: Double { max(0.01, end - start) }
}

struct AirPlaySourceFacts: Sendable {
    struct Audio: Sendable, Equatable {
        let codecName: String
        let channels: Int
        /// E-AC-3 carrying Dolby Atmos objects.
        var hasJointObjectCoding = false
        /// AAC that uses SBR without declaring it, which fMP4 may not carry (item 2.24).
        var signalsSBRImplicitly = false
        /// First packet starts late or missing in the first five seconds: copied segments would be empty, re-encoded AAC fills silence.
        var startsLate = false
        /// ISO 639 language code from the container, if any.
        var language: String?
        var title: String?
    }

    let source: ExportSource
    let audio: Audio?
    /// Picture size with display geometry applied.
    let sourceSize: (width: Int, height: Int)
    let frameRate: Double
    let totalDuration: Double
    /// Source-time range sent.
    let lower: Double
    let upper: Double
}

struct AirPlayCopyVideoPlan: Sendable, Equatable {
    /// Dolby Vision Profile 8 is tagged `hvc1` (base layer codec) with Dolby Vision in `SUPPLEMENTAL-CODECS` under this brand (`db1p`, `db2g`, `db4h`).
    let supplementalBrand: String?
    let bitrates: AirPlayStreamBitrates
    /// `SDR`, `PQ` or `HLG`.
    let videoRange: String
}

struct AirPlayEncodeVideoPlan: Sendable {
    let settings: ExportSettings
    let frameRate: Double
    /// Sources faster than `maximumFrameRate` keep one picture per output interval, chosen by session presentation time.
    let reducesFrameRate: Bool
    /// Interlaced sources are deinterlaced to one picture per field.
    var deinterlacesFields = false
    /// Encoder average video bit rate; nil for `AirPlayDeliveryPlanner.targetBitrate`.
    var videoBitrate: Int?
}

/// One audio rendition: its own playlist and group, chosen by the client.
enum AirPlayAudioPlan: Sendable, Equatable {
    case copy(codecName: String, channels: Int, hasJointObjectCoding: Bool)
    /// Source decoded and encoded as AAC-LC with this many channels (2 or 6).
    case aac(channels: Int)

    /// `GROUP-ID`: groups differ by codec or channel count.
    var groupID: String {
        switch self {
        case .copy(let codec, let channels, let joc):
            switch codec {
            case "eac3": joc ? "ec3-atmos" : "ec3"
            case "ac3": "ac3"
            default: channels > 2 ? "aac-mc" : "aac-stereo"
            }
        case .aac(let channels): channels > 2 ? "aac-mc" : "aac-stereo"
        }
    }

    var channels: Int {
        switch self {
        case .copy(_, let channels, _): channels
        case .aac(let channels): channels
        }
    }

    /// `CHANNELS`: channel count, or `16/JOC` for Atmos.
    var channelsAttribute: String {
        if case .copy(_, _, true) = self { return "16/JOC" }
        return String(channels)
    }

    var isCopy: Bool {
        if case .copy = self { true } else { false }
    }
}

/// Multivariant HLS plan; every rendition shares one segment timeline so variants pair freely.
struct AirPlayHLSPlan: Sendable {
    let windows: [AirPlaySegmentWindow]
    /// One window per source keyframe, for the copied video's I-frame playlist.
    let keyframeWindows: [AirPlaySegmentWindow]
    /// Source video, first in the playlist; nil when it can't be sent unchanged.
    let copyVideo: AirPlayCopyVideoPlan?
    /// Encoded variants, best first.
    let encodedVideo: [AirPlayEncodeVideoPlan]
    /// Audio renditions, richest first; empty without audio.
    let audio: [AirPlayAudioPlan]
}

/// Keyframe time and container byte offset, from `FFmpegMuxer.keyframeIndex(for:streamIndex:)`.
struct AirPlayKeyframeIndexEntry: Sendable, Equatable {
    let time: Double
    let byteOffset: Int64
    /// Video stream bytes from this keyframe to the next; -1 when the index omits every sample (Matroska Cues).
    var videoBytes: Int64 = -1
}

struct AirPlayKeyframeIndex: Sendable {
    var entries: [AirPlayKeyframeIndexEntry]
    /// Declared bit rate of the file's other audio and video streams; nil when unknown.
    var otherStreamsBitRate: Int?
    /// Sampled keyframes are random access points (H.264 IDRs; HEVC IRAP incl. open-GOP CRAs); copy needs `.verified`.
    var randomAccess: FFmpegRandomAccessEvidence = .verified
}

/// HLS `BANDWIDTH` (peak segment bit rate) and `AVERAGE-BANDWIDTH`, in bits per second.
struct AirPlayStreamBitrates: Sendable, Equatable {
    let average: Int
    let peak: Int
}

enum AirPlayDeliveryPlanner {
    static let logger = Logger(subsystem: "com.player", category: "AirPlayPlanner")
    // MARK: - HLS

    static func copyRejection(configuration: AirPlayStreamConfiguration, source: ExportSource) -> String? {
        if configuration.forceReencode {
            "re-encoding is forced"
        } else if !configuration.ladder.offersOriginal {
            "the ladder doesn't offer the original"
        } else if !isAirPlayNativeVideo(source: source) {
            "\(source.videoCodecName)\(source.doviProfile.map { " Dolby Vision profile \($0)" } ?? "") can't be sent unchanged"
        } else if source.frameRate > maximumFrameRate {
            // Authoring spec forbids frame rates above 60 fps.
            String(format: "%.3g fps is above 60 fps", source.frameRate)
        } else if sendsDeinterlaced(source, picture: configuration.picture) {
            // Interlaced video must be deinterlaced.
            "the video is interlaced"
        } else if !isNeutralForStreamCopy(picture: configuration.picture, geometry: configuration.geometry) {
            "picture processing is active"
        } else {
            nil
        }
    }

    /// The fastest frame rate sent, allowing for 59.94 and rounding.
    static let maximumFrameRate = 60.5

    static func sendsDeinterlaced(_ source: ExportSource, picture: VideoPictureAdjustments) -> Bool {
        source.isInterlaced && picture.deinterlace.mode != .off
    }

    /// Output rate capped at `maximumFrameRate`: field rate for interlaced sources when it fits,
    /// else source rate divided by the smallest integer bringing it under the cap (keeps fractional cadence).
    static func encodeRate(
        facts: AirPlaySourceFacts, picture: VideoPictureAdjustments, maximum: Double = maximumFrameRate
    ) -> (frameRate: Double, reducesFrameRate: Bool, deinterlacesFields: Bool) {
        let rate = facts.frameRate
        // Reported rates are rarely exact (24.0003), so within 1% of a limit counts as fitting.
        let maximum = min(max(1, maximum) * 1.01, maximumFrameRate)
        if sendsDeinterlaced(facts.source, picture: picture) {
            // Containers report either frame rate (25) or field rate (50); pictures come from frame duration either way.
            let fieldRate = rate <= maximumFrameRate / 2 ? rate * 2 : rate
            if fieldRate <= maximum { return (fieldRate, false, true) }
        }
        guard rate > maximum else { return (rate, false, false) }
        let divisor = (rate / maximum).rounded(.up)
        return (rate / divisor, true, false)
    }

    /// Plans the multivariant stream. `keyframeIndex` is read only when the video may be copied.
    static func planHLS(
        configuration: AirPlayStreamConfiguration,
        facts: AirPlaySourceFacts,
        keyframeIndex: () -> AirPlayKeyframeIndex,
        fileSize: Int64?
    ) -> AirPlayHLSPlan {
        let segmentDuration = max(1.0, configuration.segmentDuration)
        var windows: [AirPlaySegmentWindow] = []
        var keyframeWindows: [AirPlaySegmentWindow] = []
        var copyVideo: AirPlayCopyVideoPlan?
        if let rejection = copyRejection(configuration: configuration, source: facts.source) {
            logger.info("AirPlay stream copy skipped: \(rejection, privacy: .public)")
        } else {
            let keyframes = keyframeIndex()
            let index = keyframes.entries
            windows = keyframes.randomAccess == .verified
                ? keyframeSegments(
                    keyframes: index.map(\.time), lower: facts.lower, upper: facts.upper,
                    minDuration: segmentDuration, frameDuration: 1 / facts.frameRate)
                : []
            if keyframes.randomAccess != .verified {
                // Video segments need a picture decodable on its own.
                let reason = switch keyframes.randomAccess {
                case .rejected: "keyframes are not random access points (open GOP)"
                case .notApplicable: "no random access check for \(facts.source.videoCodecName)"
                default: "keyframes could not be checked as random access points"
                }
                logger.info("AirPlay stream copy skipped: \(reason, privacy: .public)")
            } else if windows.isEmpty {
                logger.info("AirPlay stream copy skipped: no keyframe at the range start, or GOPs exceed limit (\(index.count) keyframes)")
            } else {
                keyframeWindows = keyframeSegments(
                    keyframes: index.map(\.time), lower: facts.lower, upper: facts.upper,
                    minDuration: 1, frameDuration: 1 / facts.frameRate)
                let bitrates = measuredStreamCopyBitrates(
                    windows: windows, index: index, fileSize: fileSize, duration: facts.totalDuration,
                    otherStreamsBitRate: keyframes.otherStreamsBitRate)
                    ?? estimatedStreamCopyBitrates(fileSize: fileSize, duration: facts.totalDuration, width: facts.sourceSize.width)
                copyVideo = AirPlayCopyVideoPlan(
                    supplementalBrand: supplementalDolbyVisionBrand(for: facts.source),
                    bitrates: bitrates,
                    videoRange: hlsVideoRange(for: facts.source))
                logger.info("AirPlay stream copy: average \(bitrates.average) peak \(bitrates.peak)")
            }
        }
        if windows.isEmpty {
            windows = fixedSegments(lower: facts.lower, upper: facts.upper, duration: segmentDuration)
        }
        return AirPlayHLSPlan(
            windows: windows,
            keyframeWindows: keyframeWindows,
            copyVideo: copyVideo,
            encodedVideo: encodedVariants(configuration: configuration, facts: facts, copiesVideo: copyVideo != nil),
            audio: audioRenditions(for: facts.audio))
    }

    /// Encoded variants from `configuration.ladder`, skipping rungs that repeat the stream copy or an earlier rung;
    /// a custom ladder leaving no video falls back to the standard ladder.
    static func encodedVariants(
        configuration: AirPlayStreamConfiguration, facts: AirPlaySourceFacts, copiesVideo: Bool
    ) -> [AirPlayEncodeVideoPlan] {
        let variants = encodedVariants(
            ladder: configuration.ladder, configuration: configuration, facts: facts, copiesVideo: copiesVideo)
        if variants.isEmpty, !copiesVideo, !configuration.ladder.isStandard {
            logger.info("AirPlay ladder offers no variant for this source; using the standard ladder")
            return encodedVariants(ladder: .standard, configuration: configuration, facts: facts, copiesVideo: false)
        }
        return variants
    }

    private static func encodedVariants(
        ladder: AirPlayLadder, configuration: AirPlayStreamConfiguration, facts: AirPlaySourceFacts, copiesVideo: Bool
    ) -> [AirPlayEncodeVideoPlan] {
        let source = facts.source
        let sourceHeight = facts.sourceSize.height
        // Dolby Vision re-encodes carry a converted Profile 8.1 RPU over an HDR10 base.
        let sourceRange: ExportDynamicRange = if !source.isHDR {
            .sdr
        } else if source.hasConvertibleDolbyVision {
            .dolbyVision
        } else {
            .hdr10
        }
        struct Key: Hashable {
            let codec: ExportVideoCodec
            let height: Int
            let range: ExportDynamicRange
            let frameRate: Double
        }
        var seen = Set<Key>()
        var variants: [AirPlayEncodeVideoPlan] = []
        for rung in ladder.encodedRungs {
            let codec: ExportVideoCodec = rung.codec == .h264 ? .h264 : .hevc
            let range: ExportDynamicRange = codec == .h264 || rung.range == .sdr ? .sdr : sourceRange
            let height = min(rung.maximumHeight ?? sourceHeight, sourceHeight)
            let rate = encodeRate(
                facts: facts, picture: configuration.picture, maximum: rung.maximumFrameRate ?? maximumFrameRate)
            let fullRate = encodeRate(facts: facts, picture: configuration.picture)
            if copiesVideo, height == sourceHeight, range == sourceRange, rate.frameRate == fullRate.frameRate,
               codec == .hevc || source.videoCodecName == codec.rawValue {
                continue
            }
            guard seen.insert(Key(codec: codec, height: height, range: range, frameRate: rate.frameRate)).inserted
            else { continue }
            var settings = ExportSettings()
            settings.container = .mp4
            settings.videoCodec = codec
            settings.dynamicRange = range
            if height < sourceHeight { settings.size = .height(height) }
            settings.picture = configuration.picture
            settings.geometry = configuration.geometry
            settings.hardware = configuration.hardware
            let bitrate: Int? = switch rung.bitrate {
            case .automatic: nil
            case .reduced: lowerVideoBitrate(isHDR: range != .sdr)
            case .fixed(let value): max(100_000, value)
            }
            variants.append(AirPlayEncodeVideoPlan(
                settings: settings, frameRate: rate.frameRate, reducesFrameRate: rate.reducesFrameRate,
                deinterlacesFields: rate.deinterlacesFields, videoBitrate: bitrate))
        }
        return variants
    }

    /// Audio renditions richest first: copyable source AAC/AC-3/E-AC-3, else multichannel AAC for surround,
    /// plus stereo AAC always. Implicit-SBR AAC is re-encoded (fMP4 requires explicit SBR, item 2.24), as is late audio.
    static func audioRenditions(for audio: AirPlaySourceFacts.Audio?) -> [AirPlayAudioPlan] {
        guard let audio else { return [] }
        let codec = audio.codecName.lowercased()
        let channels = max(1, audio.channels)
        var renditions: [AirPlayAudioPlan] = []
        if isAirPlayNativeAudio(codecName: codec), !(codec == "aac" && audio.signalsSBRImplicitly), !audio.startsLate {
            renditions.append(.copy(
                codecName: codec, channels: channels,
                hasJointObjectCoding: codec == "eac3" && audio.hasJointObjectCoding))
        } else if channels > 2 {
            renditions.append(.aac(channels: 6))
        }
        let hasStereoAAC = renditions.contains { $0.groupID == "aac-stereo" }
        if !hasStereoAAC {
            renditions.append(.aac(channels: 2))
        }
        return renditions
    }

    static func encodeVideoBitrate(for plan: ExportVideoPlan) -> Int {
        targetBitrate(width: plan.width, height: plan.height, isHDR: plan.color.isHDR)
    }

    /// Lower-rate 1080p HEVC average: about the authoring spec's rung, with HDR's usual 20% more.
    static func lowerVideoBitrate(isHDR: Bool) -> Int {
        isHDR ? 7_200_000 : 6_000_000
    }

    // MARK: - Rules

    static func isAirPlayNativeVideo(source: ExportSource) -> Bool {
        if let profile = source.doviProfile {
            guard source.videoCodecName == "hevc" else { return false }
            // Single-layer DV Profile 5 and 8 (8.1/8.4) stream-copy as dvh1 fMP4; dual-layer Profile 7 needs reconstruction.
            switch (profile, source.doviCompatibilityID) {
            case (5, _), (8, 1?), (8, 4?):
                return true
            default:
                return false
            }
        }
        return source.videoCodecName == "hevc" || source.videoCodecName == "h264"
    }

    static func isAirPlayNativeAudio(codecName: String) -> Bool {
        switch codecName.lowercased() {
        case "aac", "ac3", "eac3": true
        default: false
        }
    }

    static func isNeutralForStreamCopy(
        picture: VideoPictureAdjustments,
        geometry: VideoGeometryOverrides
    ) -> Bool {
        let p = picture.processing
        let hasActiveProcessing = p.chromaUpscaler != .bilinear
            || p.upscaler != .bilinear
            || p.downscaler != .bilinear
            || p.superResolution
            || p.sharpen != .off
            || p.deband != .off
            || p.deblock != .off
            || p.denoise != .off
            || p.blackBars != .off
            || !p.userShaders.isEmpty
            || p.neuralModel != nil
            || !(p.sdrLUT ?? "").isEmpty
            || !(p.hdrLUT ?? "").isEmpty
        return picture.hasNeutralControls
            && picture.watermarkMatte == nil
            && !hasActiveProcessing
            && picture.deinterlace.mode != .forced
            && geometry.isIdentity
    }

    // MARK: - Segments

    /// Groups keyframes into segments of at least `minDuration` covering `lower..<upper`; empty when keyframes are too few,
    /// a GOP exceeds 20 s (stalls AirPlay buffering), or copy would lose pictures at the range start.
    /// The first keyframe must be within one frame of `lower` (or the stream start); segment start is `lower`, the shared
    /// timeline origin, and copied fragments carry the keyframe's offset from it in decode time.
    static func keyframeSegments(
        keyframes: [Double],
        lower: Double,
        upper: Double,
        minDuration: Double,
        frameDuration: Double
    ) -> [AirPlaySegmentWindow] {
        let frame = frameDuration.isFinite && frameDuration > 0 ? frameDuration : 1.0 / 24
        let filtered = keyframes.filter { $0 >= lower - frame / 2 && $0 < upper - 0.05 }
        guard filtered.count >= 2, let first = filtered.first else { return [] }
        let isStreamStart = keyframes.allSatisfy { $0 >= first }
        guard first - lower < frame * 0.99 || isStreamStart else { return [] }
        var result: [AirPlaySegmentWindow] = []
        var segStart = lower
        for kf in filtered.dropFirst() where kf - segStart >= minDuration {
            if kf - segStart > 20.0 { return [] }
            result.append(AirPlaySegmentWindow(index: result.count, start: segStart, end: kf))
            segStart = kf
        }
        if upper - segStart > 0.05 {
            if upper - segStart > 20.0 { return [] }
            result.append(AirPlaySegmentWindow(index: result.count, start: segStart, end: upper))
        }
        return result
    }

    /// Longest keyframe gap in encodes: authoring spec recommends an IDR every two seconds (item 1.13); segment starts are keyframes too.
    static let keyframeInterval = 2.0

    static func subdivided(_ windows: [AirPlaySegmentWindow], maximumDuration: Double) -> [AirPlaySegmentWindow] {
        var result: [AirPlaySegmentWindow] = []
        for window in windows {
            let parts = max(1, Int(ceil(window.duration / maximumDuration - 1e-6)))
            let step = window.duration / Double(parts)
            for part in 0..<parts {
                let start = window.start + Double(part) * step
                let end = part == parts - 1 ? window.end : start + step
                result.append(AirPlaySegmentWindow(index: result.count, start: start, end: end))
            }
        }
        return result
    }

    static func fixedSegments(lower: Double, upper: Double, duration: Double) -> [AirPlaySegmentWindow] {
        let count = max(1, Int(ceil(max(0.1, upper - lower) / duration)))
        var windows: [AirPlaySegmentWindow] = []
        windows.reserveCapacity(count)
        for i in 0..<count {
            let start = lower + Double(i) * duration
            let end = min(upper, lower + Double(i + 1) * duration)
            if end > start + 0.001 {
                windows.append(AirPlaySegmentWindow(index: windows.count, start: start, end: end))
            }
        }
        return windows.isEmpty ? [AirPlaySegmentWindow(index: 0, start: lower, end: upper)] : windows
    }

    // MARK: - Bit rates

    /// Per-window stream-copy bit rates (HLS `BANDWIDTH`/`AVERAGE-BANDWIDTH` must be within 10% of measured):
    /// exact sum of per-GOP video bytes when the index has them (MP4/MOV), otherwise container bytes less
    /// `otherStreamsBitRate`, scaled up to the file's mean video rate for non-interleaved files. Nil if unmeasurable.
    static func measuredStreamCopyBitrates(
        windows: [AirPlaySegmentWindow],
        index: [AirPlayKeyframeIndexEntry],
        fileSize: Int64?,
        duration: Double,
        otherStreamsBitRate: Int? = nil
    ) -> AirPlayStreamBitrates? {
        let tolerance = 0.01
        // Container indexes are in time order; sort only if this one isn't.
        let sorted = zip(index, index.dropFirst()).allSatisfy { $0.time <= $1.time }
            ? index : index.sorted { $0.time < $1.time }
        func position(at time: Double) -> Int? {
            var lo = 0, hi = sorted.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if sorted[mid].time <= time - tolerance { lo = mid + 1 } else { hi = mid }
            }
            guard lo < sorted.count, abs(sorted[lo].time - time) < tolerance else { return nil }
            return lo
        }
        /// Keyframe beginning `window`; the first segment starts at the range start, within a frame of its keyframe.
        func startPosition(of window: AirPlaySegmentWindow) -> Int? {
            if let exact = position(at: window.start) { return exact }
            let lo = sorted.firstIndex { $0.time >= window.start - 0.05 }
            guard let lo, sorted[lo].time < window.end - tolerance else { return nil }
            return lo
        }
        func offset(at time: Double) -> Int64? {
            position(at: time).map { sorted[$0].byteOffset }.flatMap { $0 >= 0 ? $0 : nil }
        }
        func startOffset(of window: AirPlaySegmentWindow) -> Int64? {
            startPosition(of: window).map { sorted[$0].byteOffset }.flatMap { $0 >= 0 ? $0 : nil }
        }
        func videoBytes(in window: AirPlaySegmentWindow) -> Int64? {
            guard let first = startPosition(of: window) else { return nil }
            var total: Int64 = 0
            var position = first
            while position < sorted.count, sorted[position].time < window.end - tolerance {
                guard sorted[position].videoBytes >= 0 else { return nil }
                total += sorted[position].videoBytes
                position += 1
            }
            return total > 0 ? total : nil
        }
        let otherRate = Double(max(0, otherStreamsBitRate ?? 0))
        let lastTime = index.last?.time ?? 0
        var totalBits = 0.0
        var totalDuration = 0.0
        var peak = 0.0
        var isExact = true
        for window in windows {
            let bits: Double
            if let bytes = videoBytes(in: window) {
                bits = Double(bytes) * 8
            } else {
                isExact = false
                guard let start = startOffset(of: window) else { continue }
                let end: Int64?
                if let next = offset(at: window.end) {
                    end = next
                } else if window.end >= lastTime - tolerance, let fileSize {
                    end = fileSize
                } else {
                    end = nil
                }
                guard let end, end > start else { continue }
                let muxed = Double(end - start) * 8
                // Never credit other streams with more than half the span.
                bits = max(muxed / 2, muxed - otherRate * window.duration)
            }
            totalBits += bits
            totalDuration += window.duration
            peak = max(peak, bits / window.duration)
        }
        guard totalDuration > 0, peak > 0 else { return nil }
        var average = totalBits / totalDuration
        if !isExact, let fileSize, fileSize > 0, duration > 0 {
            let fileVideoRate = Double(fileSize) * 8 / duration - otherRate
            if fileVideoRate > average * 1.1 {
                peak *= fileVideoRate / average
                average = fileVideoRate
            }
        }
        return AirPlayStreamBitrates(average: Int(average.rounded(.up)), peak: Int(peak.rounded(.up)))
    }

    /// Fallback when the index has no byte offsets: file mean rate plus 50% peak headroom, or a typical rate by width.
    static func estimatedStreamCopyBitrates(fileSize: Int64?, duration: Double, width: Int) -> AirPlayStreamBitrates {
        let average: Int = if let fileSize, fileSize > 0, duration > 0 {
            Int((Double(fileSize) * 8 / duration).rounded(.up))
        } else {
            width >= 3000 ? 25_000_000 : 12_000_000
        }
        return AirPlayStreamBitrates(average: average, peak: average + average / 2)
    }

    /// Advertised rates for a real-time re-encode at `videoBitrate`; peak matches the encoder's data-rate limit.
    static func encodeBitrates(videoBitrate: Int, audioBitrate: Int) -> AirPlayStreamBitrates {
        AirPlayStreamBitrates(
            average: videoBitrate + audioBitrate,
            peak: encodePeakVideoBitrate(forAverage: videoBitrate) + audioBitrate
        )
    }

    static func encodePeakVideoBitrate(forAverage average: Int) -> Int {
        average + average / 5
    }

    static func targetBitrate(width: Int, height: Int, isHDR: Bool) -> Int {
        let pixels = width * height
        let base: Int = if pixels >= 3840 * 2000 {
            20_000_000
        } else if pixels >= 1920 * 1000 {
            10_000_000
        } else {
            5_000_000
        }
        // HDR gets 20% more for its wider range.
        return isHDR ? base + base / 5 : base
    }

    // MARK: - HLS tags

    /// `SUPPLEMENTAL-CODECS` brand for Dolby Vision Profile 8: `db1p` over HDR10, `db2g` over SDR, `db4h` over HLG.
    static func supplementalDolbyVisionBrand(for source: ExportSource) -> String? {
        guard source.doviProfile == 8 else { return nil }
        return switch source.doviCompatibilityID {
        case 1: "db1p"
        case 2: "db2g"
        case 4: "db4h"
        default: nil
        }
    }

    static func hlsVideoRange(for source: ExportSource) -> String {
        if let profile = source.doviProfile {
            if profile == 8, source.doviCompatibilityID == 4 { return "HLG" }
            if profile == 8, source.doviCompatibilityID == 2 { return "SDR" }
            return "PQ"
        }
        return source.isHDR ? (source.colorTransfer == 18 ? "HLG" : "PQ") : "SDR"
    }

    /// `CODECS` entry for a re-encode: lowest level holding the picture size and rate, matching VideoToolbox's AutoLevel pick.
    static func encodedVideoCodecTag(codec: ExportVideoCodec, width: Int, height: Int, frameRate: Double, bitDepth: Int) -> String {
        let pictureSize = width * height
        let sampleRate = Double(pictureSize) * frameRate
        if codec == .h264 {
            // (level_idc, MaxFS in macroblocks, MaxMBPS)
            let levels: [(Int, Int, Double)] = [
                (30, 1_620, 40_500), (31, 3_600, 108_000), (32, 5_120, 216_000), (40, 8_192, 245_760),
                (42, 8_704, 522_240), (50, 22_080, 589_824), (51, 36_864, 983_040), (52, 36_864, 2_073_600),
            ]
            let macroblocks = ((width + 15) / 16) * ((height + 15) / 16)
            let level = levels.first { macroblocks <= $0.1 && Double(macroblocks) * frameRate <= $0.2 }?.0 ?? 52
            return String(format: "avc1.6400%02X", level)
        }
        // (general_level_idc, MaxLumaPs, MaxLumaSr)
        let levels: [(Int, Int, Double)] = [
            (93, 983_040, 33_177_600), (120, 2_228_224, 66_846_720), (123, 2_228_224, 133_693_440),
            (150, 8_912_896, 267_386_880), (153, 8_912_896, 534_773_760), (156, 8_912_896, 1_069_547_520),
            (180, 35_651_584, 1_069_547_520), (183, 35_651_584, 2_139_095_040),
        ]
        let level = levels.first { pictureSize <= $0.1 && sampleRate <= $0.2 }?.0 ?? 186
        return bitDepth > 8 ? "hvc1.2.4.L\(level).B0" : "hvc1.1.6.L\(level).B0"
    }

    /// `CODECS` entry for an audio rendition; nil for copied AAC, whose object type comes from its configuration.
    static func audioCodecTag(for plan: AirPlayAudioPlan) -> String? {
        switch plan {
        case .aac: "mp4a.40.2"
        case .copy("ac3", _, _): "ac-3"
        case .copy("eac3", _, _): "ec-3"
        case .copy: nil
        }
    }
}
