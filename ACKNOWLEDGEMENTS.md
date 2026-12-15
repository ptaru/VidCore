# Acknowledgements

VidCore is licensed under the GNU Lesser General Public License, version 2.1 or later (see [COPYING](COPYING)). It would not work without a lot of other people's code. This page lists the open-source components the app links, bundles or ports, along with their licence texts.

The in-app **VidCore ▸ About** window shows the same list with links and opens the bundled licence files. The list lives in `VidCore/UI/Acknowledgements.swift`; the licence texts are in `VidCore/Licenses/` and are copied into the app bundle as resources.

## Engine and media libraries

- **FFmpeg** 9.1 — GNU LGPL v2.1 or later ([licence](VidCore/Licenses/FFmpeg.txt))
  Demuxing, audio/video decoding, resampling and export.
  Copyright © the FFmpeg developers. Homepage: <https://ffmpeg.org>.
  The build also uses FFmpeg's `bwdif` deinterlacer coefficients and code as the basis for VidCore's Metal port (see below).

- **TrueHDD (`truehd`)** 0.9.0 — Apache License 2.0 ([licence](VidCore/Licenses/truehd.txt))
  Dolby TrueHD Atmos decoding, with object-audio metadata parsed by `oamd` 0.1.3.
  Copyright © 2025–2026 Rainbaby. Homepage: <https://github.com/truehdd/truehdd>.
  The Rust crate in `Frameworks/TrueHD/` wraps this crate and `dca`; `Frameworks/TrueHD/Cargo.lock` records the exact dependency versions.

- **dca** 0.9.0 — GNU LGPL v2.1 or later ([licence](VidCore/Licenses/dca.txt))
  DTS-HD decoding and DTS:X metadata parsing, pinned from `harletty-bridge`.
  Copyright © FFmpeg and dca contributors. Homepage: <https://github.com/harletty/harletty-bridge/tree/main/dca>.

- **dav1d** 1.5.3 — BSD 2-Clause ([licence](VidCore/Licenses/dav1d.txt))
  Software AV1 video decoding.
  Copyright © 2018–2025 VideoLAN and dav1d authors. All rights reserved. Homepage: <https://code.videolan.org/videolan/dav1d>.

- **libass** 0.17.4 — ISC ([licence](VidCore/Licenses/libass.txt))
  ASS/SSA and styled subtitle rendering.
  Copyright © the libass contributors. Homepage: <https://github.com/libass/libass>.

- **libbluray** 1.5.0 — GNU LGPL v2.1 or later ([licence](VidCore/Licenses/libbluray.txt))
  Blu-ray disc title, chapter and menu playback.
  Copyright © the VideoLAN libbluray authors. Homepage: <https://www.videolan.org/developers/libbluray.html>.

- **libudfread** 1.2.0 — GNU LGPL v2.1 or later ([licence](VidCore/Licenses/libudfread.txt))
  UDF filesystem reading for Blu-ray ISO images.
  Copyright © the VideoLAN libudfread authors. Homepage: <https://code.videolan.org/videolan/libudfread>.

- **FreeType** 2.14.1 — FreeType License (FTL) ([licence](VidCore/Licenses/FreeType.txt))
  Subtitle font rasterisation for libass.
  Portions of this software are copyright © The FreeType Project (www.freetype.org). All rights reserved. Homepage: <https://freetype.org>.

- **HarfBuzz** 12.3.2 — MIT (Old MIT) ([licence](VidCore/Licenses/HarfBuzz.txt))
  Complex script and OpenType text shaping for subtitles.
  Copyright © the HarfBuzz contributors. Homepage: <https://harfbuzz.github.io>.

- **GNU FriBidi** 1.0.16 — GNU LGPL v2.1 or later ([licence](VidCore/Licenses/FriBidi.txt))
  Bidirectional text layout for right-to-left subtitles.
  Copyright © the GNU FriBidi contributors. Homepage: <https://github.com/fribidi/fribidi>.

- **libunibreak** 6.1 — zlib licence ([licence](VidCore/Licenses/libunibreak.txt))
  Unicode line-breaking for subtitle wrapping.
  Copyright © 2008–2024 Wu Yongwei and contributors. Homepage: <https://github.com/adah1972/libunibreak>.

## Rendering, models and picture processing

- **ArtCNN** (C4F16 / C4F32) — MIT ([licence](VidCore/Licenses/ArtCNN.txt))
  Bundled Core ML neural upscalers and Metal starter shaders.
  Copyright © 2024 Joao Chrisostomo, Kacper Michajlow. Homepage: <https://github.com/Artoriuz/ArtCNN>.

- **AMD FidelityFX CAS** (Metal port) — MIT ([licence](VidCore/Licenses/FidelityFX-CAS.txt))
  Contrast-adaptive sharpening in the Metal picture processor.
  Copyright © 2019–2020 Advanced Micro Devices, Inc. Homepage: <https://github.com/GPUOpen-Effects/FidelityFX-CAS>.

- **bwdif deinterlacer** (Metal port) — GNU LGPL v2.1 or later ([licence](VidCore/Licenses/FFmpeg.txt))
  GPU motion-adaptive deinterlacing for interlaced video.
  Ported from FFmpeg's bwdif filter. Copyright © 2016 Thomas Mundt. Filter coefficients from BBC R&D PH-2071 (Weston 3-Field Deinterlacer). Reference: <https://ffmpeg.org/ffmpeg-filters.html#bwdif>.

- **libdovi** 3.4.0 (adapted) — MIT ([licence](VidCore/Licenses/libdovi.txt))
  Dolby Vision Profile 8.1 RPU mapping and replacement coefficients.
  Adapted from libdovi. Copyright © 2026 quietvoid. Homepage: <https://github.com/quietvoid/dovi_tool>.

- **libplacebo** (reference) — GNU LGPL v2.1 or later ([licence](VidCore/Licenses/libplacebo.txt))
  Frequently used as a visual reference during development.
  Copyright © the libplacebo authors. Homepage: <https://code.videolan.org/videolan/libplacebo>.

## Add-ons

Optional neural models and shader packs downloaded from Settings ▸ Add-ons are installed with their own licence files. They are not part of the app source or bundle.
