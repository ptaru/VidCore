import Foundation

/// The shape of a sample (pixel), as `sar_width:sar_height`.
public struct SampleAspectRatio: Equatable, Hashable, Sendable {
    public var horizontal: Int
    public var vertical: Int

    public init(horizontal: Int, vertical: Int) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    /// The predefined ratios of `aspect_ratio_idc` 1...16 (H.264/H.265 Table E-1, H.273
    /// `SampleAspectRatio`); 255 (`EXTENDED_SAR`) carries its ratio explicitly.
    public init?(aspectRatioIDC idc: Int) {
        let table = [
            (1, 1), (12, 11), (10, 11), (16, 11), (40, 33), (24, 11), (20, 11), (32, 11),
            (80, 33), (18, 11), (15, 11), (64, 33), (160, 99), (4, 3), (3, 2), (2, 1),
        ]
        guard (1...table.count).contains(idc) else { return nil }
        (horizontal, vertical) = table[idc - 1]
    }
}

/// A cropping window in luma samples: AVC frame cropping or the HEVC conformance window.
public struct CropWindow: Equatable, Hashable, Sendable {
    public var left = 0
    public var right = 0
    public var top = 0
    public var bottom = 0

    public init(left: Int = 0, right: Int = 0, top: Int = 0, bottom: Int = 0) {
        self.left = left
        self.right = right
        self.top = top
        self.bottom = bottom
    }

    public var isEmpty: Bool { left == 0 && right == 0 && top == 0 && bottom == 0 }

    /// AVC crop units (H.264 7.4.2.1.1, equations 7-19 to 7-22).
    static func avcUnits(chromaFormatIDC: Int, frameMbsOnly: Bool) -> (x: Int, y: Int) {
        let fields = frameMbsOnly ? 1 : 2
        switch chromaFormatIDC {
        case 1: return (2, 2 * fields)
        case 2: return (2, fields)
        default: return (1, fields)
        }
    }

    /// HEVC conformance window units: SubWidthC and SubHeightC (H.265 Table 6-1).
    static func hevcUnits(chromaFormatIDC: Int) -> (x: Int, y: Int) {
        switch chromaFormatIDC {
        case 1: (2, 2)
        case 2: (2, 1)
        default: (1, 1)
        }
    }

    /// The clean aperture as Core Media describes it: cropped size and centre offset from the
    /// picture's centre. Nil without cropping.
    public func cleanAperture(width: Int, height: Int)
        -> (width: Int, height: Int, horizontalOffset: Double, verticalOffset: Double)?
    {
        let croppedWidth = width - left - right
        let croppedHeight = height - top - bottom
        guard !isEmpty, croppedWidth > 0, croppedHeight > 0 else { return nil }
        return (croppedWidth, croppedHeight, Double(left - right) / 2, Double(top - bottom) / 2)
    }
}

public struct VideoUsabilityInfo: Equatable, Hashable, Sendable {
    public enum BitstreamRestriction: Equatable, Hashable, Sendable {
        /// Not signalled; decoders infer the bound.
        case absent
        case present(maxNumReorderFrames: Int)
        /// The VUI ended before the restriction could be read.
        case unknown
    }

    public var sampleAspectRatio: SampleAspectRatio?
    public var fullRange: Bool?
    public var color: ColorDescription?
    /// `chroma_sample_loc_type_top_field` and `_bottom_field` (H.273 chroma location
    /// 0...5), when the VUI signals them.
    public var chromaSampleLocation: (top: Int, bottom: Int)? {
        get { chromaSampleLocationTop.map { ($0, chromaSampleLocationBottom ?? $0) } }
        set { chromaSampleLocationTop = newValue?.top; chromaSampleLocationBottom = newValue?.bottom }
    }
    private var chromaSampleLocationTop: Int?
    private var chromaSampleLocationBottom: Int?
    /// AVC only; HEVC carries its reorder depth in the SPS.
    public var bitstreamRestriction: BitstreamRestriction = .unknown

    public init() {}

    /// Fields are kept as far as the data reaches.
    mutating func parseCommon(_ r: inout BitReader) {
        if r.consume(1) == 1 {
            let idc = r.consume(8)
            if idc == 255 {
                let ratio = SampleAspectRatio(horizontal: r.consume(16), vertical: r.consume(16))
                if !r.overrun, ratio.horizontal > 0, ratio.vertical > 0 { sampleAspectRatio = ratio }
            } else if !r.overrun {
                sampleAspectRatio = SampleAspectRatio(aspectRatioIDC: idc)
            }
        }
        if r.consume(1) == 1 { r.skip(1) }  // overscan_appropriate_flag
        if r.consume(1) == 1 {
            r.skip(3)  // video_format
            let range = r.consume(1) == 1
            guard !r.overrun else { return }
            fullRange = range
            if r.consume(1) == 1 {
                let description = ColorDescription(primaries: r.consume(8), transfer: r.consume(8), matrix: r.consume(8))
                guard !r.overrun else { return }
                color = description
            }
        }
        if r.consume(1) == 1 {
            let top = r.consumeUE()
            let bottom = r.consumeUE()
            guard !r.overrun else { return }
            if (0...5).contains(top), (0...5).contains(bottom) {
                chromaSampleLocation = (top, bottom)
            }
        }
    }
}

public struct AVCSequenceParameterSet: Equatable, Hashable, Sendable {
    public var profileIDC = 0
    /// `constraint_set0_flag` to `constraint_set5_flag` and the reserved bits.
    public var constraintFlags = 0
    public var levelIDC = 0
    public var chromaFormatIDC = 1
    public var bitDepthLuma = 8
    public var bitDepthChroma = 8
    public var frameMbsOnly = true
    /// Decoded picture size in luma samples, before cropping.
    public var width = 0
    public var height = 0
    public var crop = CropWindow()
    public var vui: VideoUsabilityInfo?

    static let highProfiles: Set<Int> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]

    /// Parses an SPS NAL unit, header included. Fails if data ends before the cropping fields;
    /// the VUI keeps whatever precedes its end.
    public init?(nal: Data) {
        guard nal.count > 4 else { return nil }
        var r = BitReader(data: RBSP.decode(nal), bitOffset: 8)
        profileIDC = r.consume(8)
        constraintFlags = r.consume(8)
        levelIDC = r.consume(8)
        _ = r.consumeUE()  // seq_parameter_set_id
        if Self.highProfiles.contains(profileIDC) {
            chromaFormatIDC = r.consumeUE()
            if chromaFormatIDC == 3 { r.skip(1) }  // separate_colour_plane_flag
            bitDepthLuma = r.consumeUE() + 8
            bitDepthChroma = r.consumeUE() + 8
            r.skip(1)  // qpprime_y_zero_transform_bypass_flag
            if r.consume(1) == 1 {
                for i in 0..<(chromaFormatIDC == 3 ? 12 : 8) where r.consume(1) == 1 {
                    Self.skipScalingList(&r, size: i < 6 ? 16 : 64)
                }
            }
        }
        _ = r.consumeUE()  // log2_max_frame_num_minus4
        switch r.consumeUE() {  // pic_order_cnt_type
        case 0:
            _ = r.consumeUE()
        case 1:
            r.skip(1)
            _ = r.consumeSE()
            _ = r.consumeSE()
            for _ in 0..<min(r.consumeUE(), 256) { _ = r.consumeSE() }
        default:
            break
        }
        _ = r.consumeUE()  // max_num_ref_frames
        r.skip(1)  // gaps_in_frame_num_value_allowed_flag
        let widthInMbs = r.consumeUE() + 1
        let heightInMapUnits = r.consumeUE() + 1
        frameMbsOnly = r.consume(1) == 1
        if !frameMbsOnly { r.skip(1) }  // mb_adaptive_frame_field_flag
        r.skip(1)  // direct_8x8_inference_flag
        if r.consume(1) == 1 {
            let units = CropWindow.avcUnits(chromaFormatIDC: chromaFormatIDC, frameMbsOnly: frameMbsOnly)
            crop = CropWindow(
                left: r.consumeUE() * units.x, right: r.consumeUE() * units.x,
                top: r.consumeUE() * units.y, bottom: r.consumeUE() * units.y)
        }
        guard !r.overrun else { return nil }
        width = widthInMbs * 16
        height = (frameMbsOnly ? 1 : 2) * heightInMapUnits * 16

        guard r.consume(1) == 1, !r.overrun else { return }
        var vui = VideoUsabilityInfo()
        defer { self.vui = vui }
        vui.parseCommon(&r)
        if r.consume(1) == 1 {
            _ = r.consume(32)  // num_units_in_tick
            _ = r.consume(32)  // time_scale
            r.skip(1)  // fixed_frame_rate_flag
        }
        let nalHRD = r.consume(1) == 1
        if nalHRD { Self.skipHRD(&r) }
        let vclHRD = r.consume(1) == 1
        if vclHRD { Self.skipHRD(&r) }
        if nalHRD || vclHRD { r.skip(1) }  // low_delay_hrd_flag
        r.skip(1)  // pic_struct_present_flag
        let restricted = r.consume(1) == 1
        guard !r.overrun else { return }
        guard restricted else {
            vui.bitstreamRestriction = .absent
            return
        }
        r.skip(1)  // motion_vectors_over_pic_boundaries_flag
        for _ in 0..<4 { _ = r.consumeUE() }  // max_bytes_per_pic_denom ... log2_max_mv_length_vertical
        let reorder = r.consumeUE()
        if !r.overrun { vui.bitstreamRestriction = .present(maxNumReorderFrames: reorder) }
    }

    /// `max_num_reorder_frames`, capped at 16, or the H.264 E.2.1 inferred bound: zero for intra
    /// profiles, otherwise 16 as FFmpeg defaults. Nil when the VUI ends before saying.
    public var maxNumReorderFrames: Int? {
        let inferred = [44, 86, 100, 110, 122, 244].contains(profileIDC) && constraintFlags & 0x10 != 0 ? 0 : 16
        guard let vui else { return inferred }
        switch vui.bitstreamRestriction {
        case .absent: return inferred
        case .present(let frames): return min(frames, 16)
        case .unknown: return nil
        }
    }

    static func skipScalingList(_ r: inout BitReader, size: Int) {
        var last = 8, next = 8
        for _ in 0..<size {
            if next != 0 { next = (last + r.consumeSE() + 256) % 256 }
            if next != 0 { last = next }
        }
    }

    static func skipHRD(_ r: inout BitReader) {
        let count = r.consumeUE() + 1
        r.skip(8)  // bit_rate_scale, cpb_size_scale
        for _ in 0..<min(count, 32) {
            _ = r.consumeUE()
            _ = r.consumeUE()
            r.skip(1)
        }
        r.skip(20)
    }
}

public struct HEVCSequenceParameterSet: Equatable, Hashable, Sendable {
    public var tier = false
    public var profileIDC = 0
    public var levelIDC = 0
    public var chromaFormatIDC = 1
    public var bitDepthLuma = 8
    public var bitDepthChroma = 8
    /// Decoded picture size in luma samples, before cropping.
    public var width = 0
    public var height = 0
    /// The conformance window.
    public var crop = CropWindow()
    /// `sps_max_num_reorder_pics` of the highest sub-layer.
    public var maxNumReorderPics = 0
    public var vui: VideoUsabilityInfo?

    /// Parses an SPS NAL unit, header included. Fails if data ends before the sub-layer ordering
    /// info; the VUI keeps whatever precedes its end.
    public init?(nal: Data) {
        guard nal.count > 3 else { return nil }
        var r = BitReader(data: RBSP.decode(nal), bitOffset: 16)
        r.skip(4)  // sps_video_parameter_set_id
        let maxSubLayersMinus1 = r.consume(3)
        r.skip(1)  // sps_temporal_id_nesting_flag
        parseProfileTierLevel(&r, maxSubLayersMinus1: maxSubLayersMinus1)
        _ = r.consumeUE()  // sps_seq_parameter_set_id
        chromaFormatIDC = r.consumeUE()
        if chromaFormatIDC == 3 { r.skip(1) }
        width = r.consumeUE()
        height = r.consumeUE()
        if r.consume(1) == 1 {
            let units = CropWindow.hevcUnits(chromaFormatIDC: chromaFormatIDC)
            crop = CropWindow(
                left: r.consumeUE() * units.x, right: r.consumeUE() * units.x,
                top: r.consumeUE() * units.y, bottom: r.consumeUE() * units.y)
        }
        bitDepthLuma = r.consumeUE() + 8
        bitDepthChroma = r.consumeUE() + 8
        let log2MaxPocLsb = r.consumeUE() + 4
        let orderingForAllLayers = r.consume(1) == 1
        for _ in (orderingForAllLayers ? 0 : maxSubLayersMinus1)...maxSubLayersMinus1 {
            _ = r.consumeUE()  // sps_max_dec_pic_buffering_minus1
            maxNumReorderPics = r.consumeUE()
            _ = r.consumeUE()  // sps_max_latency_increase_plus1
        }
        guard !r.overrun else { return nil }

        for _ in 0..<6 { _ = r.consumeUE() }  // log2_min_luma_coding_block_size_minus3 ... max_transform_hierarchy_depth_intra
        if r.consume(1) == 1, r.consume(1) == 1 { Self.skipScalingListData(&r) }
        r.skip(2)  // amp_enabled_flag, sample_adaptive_offset_enabled_flag
        if r.consume(1) == 1 {  // pcm_enabled_flag
            r.skip(8)
            _ = r.consumeUE()
            _ = r.consumeUE()
            r.skip(1)
        }
        Self.skipShortTermRefPicSets(&r, count: r.consumeUE())
        if r.consume(1) == 1 {  // long_term_ref_pics_present_flag
            for _ in 0..<min(r.consumeUE(), 32) { r.skip(log2MaxPocLsb + 1) }
        }
        r.skip(2)  // sps_temporal_mvp_enabled_flag, strong_intra_smoothing_enabled_flag
        guard r.consume(1) == 1, !r.overrun else { return }
        var vui = VideoUsabilityInfo()
        vui.parseCommon(&r)
        self.vui = vui
    }

    private mutating func parseProfileTierLevel(_ r: inout BitReader, maxSubLayersMinus1: Int) {
        r.skip(2)  // general_profile_space
        tier = r.consume(1) == 1
        profileIDC = r.consume(5)
        r.skip(32 + 48)  // compatibility and constraint flags
        levelIDC = r.consume(8)
        var profilePresent: [Bool] = [], levelPresent: [Bool] = []
        for _ in 0..<maxSubLayersMinus1 {
            profilePresent.append(r.consume(1) == 1)
            levelPresent.append(r.consume(1) == 1)
        }
        if maxSubLayersMinus1 > 0 { r.skip(2 * (8 - maxSubLayersMinus1)) }
        for i in 0..<maxSubLayersMinus1 {
            if profilePresent[i] { r.skip(88) }
            if levelPresent[i] { r.skip(8) }
        }
    }

    static func skipScalingListData(_ r: inout BitReader) {
        for sizeID in 0..<4 {
            for _ in stride(from: 0, to: 6, by: sizeID == 3 ? 3 : 1) {
                if r.consume(1) == 0 {
                    _ = r.consumeUE()  // scaling_list_pred_matrix_id_delta
                } else {
                    if sizeID > 1 { _ = r.consumeSE() }
                    for _ in 0..<min(64, 1 << (4 + (sizeID << 1))) { _ = r.consumeSE() }
                }
            }
        }
    }

    static func skipShortTermRefPicSets(_ r: inout BitReader, count: Int) {
        var deltaPocs: [Int] = []
        for index in 0..<min(count, 64) {
            if index > 0, r.consume(1) == 1 {  // inter_ref_pic_set_prediction_flag
                r.skip(1)  // delta_rps_sign
                _ = r.consumeUE()  // abs_delta_rps_minus1
                var used = 0
                for _ in 0...deltaPocs[index - 1] {
                    if r.consume(1) == 1 || r.consume(1) == 1 { used += 1 }
                }
                deltaPocs.append(used)
            } else {
                let negative = min(r.consumeUE(), 16), positive = min(r.consumeUE(), 16)
                for _ in 0..<(negative + positive) {
                    _ = r.consumeUE()
                    r.skip(1)
                }
                deltaPocs.append(negative + positive)
            }
            if r.overrun { return }
        }
    }
}
