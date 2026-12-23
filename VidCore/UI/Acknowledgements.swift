import Foundation

/// Licenses ship in `VidCore/Licenses` (add-ons carry their own); versions track `Scripts/build-*.sh`.
struct Acknowledgement: Identifiable {
    let name: String
    let version: String
    let license: String
    let role: String
    let notice: String
    let homepage: URL
    let licenseURL: URL

    var id: String { name }

    var licenseFileURL: URL? {
        let file: String = switch name {
        case "TrueHDD (truehd)": "truehd"
        case "bwdif deinterlacer": "FFmpeg"
        case "AMD FidelityFX CAS": "FidelityFX-CAS"
        case "GNU FriBidi": "FriBidi"
        default: name
        }
        return Bundle.main.url(forResource: file, withExtension: "txt")
    }

    static let all: [Acknowledgement] = [
        .init(name: "Yams", version: "6.4.1",
              license: "MIT",
              role: "Reading Lyricsfile YAML sidecars.",
              notice: "Copyright © JP Simard and the libyaml authors.",
              homepage: URL(string: "https://github.com/jpsim/Yams")!,
              licenseURL: URL(string: "https://github.com/jpsim/Yams/blob/6.4.1/LICENSE")!),
        .init(name: "FFmpeg", version: "9.1",
              license: "GNU LGPL v2.1 or later",
              role: "Demuxing, audio/video decoding, resampling, and export.",
              notice: "Copyright © the FFmpeg developers.",
              homepage: URL(string: "https://ffmpeg.org")!,
              licenseURL: URL(string: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html")!),
        .init(name: "TrueHDD (truehd)", version: "0.9.0",
              license: "Apache License 2.0",
              role: "Dolby TrueHD Atmos decoding with object audio metadata parsed by oamd 0.1.3.",
              notice: "Copyright © 2025–2026 Rainbaby.",
              homepage: URL(string: "https://github.com/truehdd/truehdd")!,
              licenseURL: URL(string: "https://www.apache.org/licenses/LICENSE-2.0")!),
        .init(name: "dca", version: "0.9.0",
              license: "GNU LGPL v2.1 or later",
              role: "DTS-HD decoding and DTS:X metadata parsing.",
              notice: "Copyright © FFmpeg and dca contributors.",
              homepage: URL(string: "https://github.com/harletty/harletty-bridge/tree/main/dca")!,
              licenseURL: URL(string: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html")!),
        .init(name: "dav1d", version: "1.5.3",
              license: "BSD 2-Clause",
              role: "Software AV1 video decoding.",
              notice: "Copyright © 2018–2025 VideoLAN and dav1d authors. All rights reserved.",
              homepage: URL(string: "https://code.videolan.org/videolan/dav1d")!,
              licenseURL: URL(string: "https://code.videolan.org/videolan/dav1d/-/blob/master/COPYING")!),
        .init(name: "libass", version: "0.17.4",
              license: "ISC",
              role: "ASS/SSA and styled subtitle rendering.",
              notice: "Copyright © the libass contributors.",
              homepage: URL(string: "https://github.com/libass/libass")!,
              licenseURL: URL(string: "https://github.com/libass/libass/blob/master/COPYING")!),

        .init(name: "ArtCNN", version: "C4F16 / C4F32",
              license: "MIT",
              role: "Bundled CoreML neural upscalers and Metal starter shaders.",
              notice: "Copyright © 2024 Joao Chrisostomo, Kacper Michajlow.",
              homepage: URL(string: "https://github.com/Artoriuz/ArtCNN")!,
              licenseURL: URL(string: "https://github.com/Artoriuz/ArtCNN/blob/main/LICENSE")!),
        .init(name: "AMD FidelityFX CAS", version: "Metal port",
              license: "MIT",
              role: "Contrast-adaptive sharpening in the Metal picture processor.",
              notice: "Copyright © 2019–2020 Advanced Micro Devices, Inc.",
              homepage: URL(string: "https://github.com/GPUOpen-Effects/FidelityFX-CAS")!,
              licenseURL: URL(string: "https://github.com/GPUOpen-Effects/FidelityFX-CAS/blob/master/LICENSE.txt")!),
        .init(name: "bwdif deinterlacer", version: "Metal port",
              license: "GNU LGPL v2.1 or later",
              role: "GPU motion-adaptive deinterlacing for interlaced video.",
              notice: "Ported from FFmpeg's bwdif filter. Copyright © 2016 Thomas Mundt. Filter coefficients from BBC R&D PH-2071 (Weston 3-Field Deinterlacer).",
              homepage: URL(string: "https://ffmpeg.org/ffmpeg-filters.html#bwdif")!,
              licenseURL: URL(string: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html")!),
        .init(name: "libdovi", version: "3.4.0 (adapted)",
              license: "MIT",
              role: "Dolby Vision Profile 8.1 RPU mapping and replacement coefficients.",
              notice: "Adapted from libdovi. Copyright © 2026 quietvoid.",
              homepage: URL(string: "https://github.com/quietvoid/dovi_tool")!,
              licenseURL: URL(string: "https://github.com/quietvoid/dovi_tool/blob/main/dolby_vision/LICENSE")!),
        .init(name: "libplacebo", version: "Reference",
              license: "GNU LGPL v2.1 or later",
              role: "Frequently used as a visual reference during development.",
              notice: "Copyright © the libplacebo authors.",
              homepage: URL(string: "https://code.videolan.org/videolan/libplacebo")!,
              licenseURL: URL(string: "https://code.videolan.org/videolan/libplacebo/-/blob/master/LICENSE")!),

        .init(name: "libbluray", version: "1.5.0",
              license: "GNU LGPL v2.1 or later",
              role: "Blu-ray disc title, chapter, and menu playback.",
              notice: "Copyright © the VideoLAN libbluray authors.",
              homepage: URL(string: "https://www.videolan.org/developers/libbluray.html")!,
              licenseURL: URL(string: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html")!),
        .init(name: "libudfread", version: "1.2.0",
              license: "GNU LGPL v2.1 or later",
              role: "UDF filesystem reading for Blu-ray ISO images.",
              notice: "Copyright © the VideoLAN libudfread authors.",
              homepage: URL(string: "https://code.videolan.org/videolan/libudfread")!,
              licenseURL: URL(string: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html")!),

        .init(name: "FreeType", version: "2.14.1",
              license: "FreeType License (FTL)",
              role: "Subtitle font rasterisation for libass.",
              notice: "Portions of this software are copyright © The FreeType Project (www.freetype.org). All rights reserved.",
              homepage: URL(string: "https://freetype.org")!,
              licenseURL: URL(string: "https://gitlab.freedesktop.org/freetype/freetype/-/blob/master/docs/FTL.TXT")!),
        .init(name: "HarfBuzz", version: "12.3.2",
              license: "MIT (Old MIT)",
              role: "Complex script and OpenType text shaping for subtitles.",
              notice: "Copyright © the HarfBuzz contributors.",
              homepage: URL(string: "https://harfbuzz.github.io")!,
              licenseURL: URL(string: "https://github.com/harfbuzz/harfbuzz/blob/main/COPYING")!),
        .init(name: "GNU FriBidi", version: "1.0.16",
              license: "GNU LGPL v2.1 or later",
              role: "Bidirectional text layout for right-to-left subtitles.",
              notice: "Copyright © the GNU FriBidi contributors.",
              homepage: URL(string: "https://github.com/fribidi/fribidi")!,
              licenseURL: URL(string: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html")!),
        .init(name: "libunibreak", version: "6.1",
              license: "zlib",
              role: "Unicode line-breaking for subtitle wrapping.",
              notice: "Copyright © 2008–2024 Wu Yongwei and contributors.",
              homepage: URL(string: "https://github.com/adah1972/libunibreak")!,
              licenseURL: URL(string: "https://github.com/adah1972/libunibreak/blob/master/LICENCE")!),
    ]
}
