<p align="center">
  <img src="Assets/logo.png?ds" alt="VidCore logo" width="560">
</p>

VidCore is a video and music player for macOS and iOS 26+ with extensive format support, accurate colours, and deep system integration. It provides previews and thumbnails in Files/Finder, makes subtitles and metadata indexable by Spotlight, and even adds MKV support to other macOS apps like QuickTime Player and Final Cut Pro.

<p align="center">
  <img src="Assets/screenshot.png" alt="VidCore playing a film with the Audio Tracks popover open" width="900">
</p>

> [!NOTE]  
> Most of VidCore's development is done in a private repository and stable checkouts are synchronised here in large drops. I intend to change this and move regular development here eventually once I have improved my CI/CD workflows.

## Installation

**Homebrew:**

```sh
brew install --cask ptaru/tap/vidcore
```

**Manual:** download the latest DMG from [Releases](https://github.com/ptaru/VidCore/releases/latest), open it, and drag **VidCore** into **Applications**.

**iOS:** VidCore for iOS 26+ is available as a TestFlight beta - [join the TestFlight beta](https://testflight.apple.com/join/srM3XBtF).

The macOS app requires macOS 14 or later; the MKV reader extension requires macOS 15 or later.

## Features

### Files & discs
- Plays MKV, WebM, MP4, MOV, AVI, WMV, FLV, OGV, MXF, MPEG-TS and other common formats, using hardware decoding where available. Software decoding is provided by dav1d and libavcodec.
- Uses VidCore's own demuxer and indexer for MKV and WebM, falling back to libavformat for other containers. 
- Opens Blu-ray, AVCHD and DVD (`VIDEO_TS`) folders, as well as Blu-ray and DVD ISO images complete with menus, titles, chapters, angles and track selection where supported.
- Play HLS, DASH, and RTSP streams, as well as regular media files, directly from a URL.

### Picture & processing
- Supports accurate HDR10, HDR10+, HLG, and Dolby Vision, including GPU reconstruction for enhancement layers.
- Includes picture adjustments, cropping, rotation, aspect-ratio controls, colour LUTs, and HDR/SDR screenshots.
- Optional Metal processing pipeline: scaling (Jinc, MetalFX), Core ML neural upscaling, sharpening, debanding, deblocking, dithering, deinterlacing, denoising, frame interpolation and smooth motion, tone mapping, custom Metal shaders, and watermark removal.
- Save setups as profiles, compare processed and original frames with a split divider (or by holding `\`), and download extra models and shader packs in **Settings ▸ Add-ons**.

### Audio
- Switch tracks, load an external audio file, adjust sync delay and pick an output device.
- Optional HDMI passthrough for AC-3, E-AC-3 and TrueHD.
- Supports Dolby Atmos and spatial audio for E-AC-3 and TrueHD.

### Music & karaoke
- Dedicated Now Playing screen for music with album art on both macOS and iOS.
- Displays synchronised lyrics from embedded tags and LRC, SRT, WebVTT and ASS sidecar files. Optional online lookup via [LRCLIB](https://lrclib.net/), with manual search, alternative matches and timing adjustment.
- Romanises lyrics for Indian languages, Korean, Japanese and Chinese.
- Karaoke with adjustable vocal levels during playback, using an optional downloadable stem separation model that runs entirely on-device.
- Export instrumental or vocal tracks with tags and artwork.
- Open common audio formats directly from Finder and Files; set VidCore as the default music player on macOS.

### Subtitles
- Supports embedded and external SRT, ASS/SSA, WebVTT, SUB, PGS and VobSub tracks, with automatic sidecar loading.
- Show two subtitle tracks at once, each with its own delay control.
- Keeps ASS styling intact (with scale, position and font overrides); bitmap tracks render as authored.
- Search through subtitles with Cmd+F, including OCR for bitmap tracks.
- Generate subtitle tracks from audio.

### Playback, trimming & export
- Create and open playlists, with Up Next, shuffle, repeat and Play Next. On iOS, play folders as playlists and restore them from Continue Watching.
- Picture in Picture, chapters, frame stepping, reverse playback (video only), trackpad scrubbing, speed controls, file or range looping and resume playback.
- Non-destructive trimming with Undo, press `⌘S` to save edits to a new file.
- Export to HEVC, H.264, ProRes, stream copy or GIF.

### System integration
- AirPlay via a local adaptive HLS stream (with WebVTT for indexed text subtitles).
- Finder/Files Quick Look previews and thumbnails on macOS and iOS.
- Spotlight indexing of metadata and subtitles on macOS.
- Bundled command line tool for probing and exporting from the terminal.
- MKV Media Extension reader, letting other macOS apps like QuickTime Player or Final Cut Pro open MKV and WebM files on macOS 15+ using VidCore's demuxer and decoders.

### Keyboard shortcuts

| Key | Action |
| --- | --- |
| `Space` | Play / pause |
| `←` / `→` | Seek −5 s / +5 s (hold to preview, release to commit) |
| `,` / `.` | Step backward / forward one frame |
| `M` | Toggle mute |
| `\` | Hold to bypass video processing and adjustments |
| `⌘O` / `⌘S` / `⌘E` | Open / Save edits / Export |
| `⇧⌘S` / `⌥⌘C` | Save screenshot / Copy screenshot |
| `⌘T` | Trim |
| `⌥⌘←` / `⌥⌘→` | Previous / next chapter |
| `⌥⌘=` / `⌥⌘-` / `⌥⌘0` | Audio delay +50 ms / −50 ms / reset |
| `⌥⇧=` / `⌥⇧-` / `⌥⇧0` | Subtitle delay +100 ms / −100 ms / reset |
| `⌥⌘I` | Statistics panel |

## Building from source

### Requirements

- macOS 14.0 or later (macOS 15+ for the MKV reader extension).
- Xcode 27.3 with the Metal Toolchain. If `xcrun metal` reports it missing, run:
  ```sh
  xcodebuild -downloadComponent MetalToolchain
  ```
- Homebrew dependencies:
  ```sh
  brew install nasm meson ninja pkg-config
  ```
- Rust via `rustup` with macOS targets installed:
  ```sh
  rustup target add aarch64-apple-darwin x86_64-apple-darwin
  ```
  For iOS builds, also add `aarch64-apple-ios` (device) and `aarch64-apple-ios-sim` (Simulator).

### 1. Build static dependencies

Static libraries aren't checked into the repo. `Scripts/build-deps.sh` downloads pinned source archives, verifies their SHA-256 hashes, compiles them and writes the output to `Frameworks/FFmpeg/` and `Frameworks/TrueHD/lib/` (both git-ignored).

For macOS:

```sh
./Scripts/build-deps.sh --macos
```

Running the script with no platform flag builds libraries for both macOS and iOS devices. Available flags:

- `--macos`, `--ios`, `--ios-simulator` - select target platforms
- `--ffmpeg`, `--libass-only`, `--bluray`, `--truehd` - rebuild individual components
- `--yes` - skip the cleanup prompt for `build-deps/`

The first build takes a while, as it compiles FFmpeg, the subtitle stack and the Rust audio decoder for each architecture.

### 2. Build the app

Open `VidCore.xcodeproj`, pick your development team under **Signing & Capabilities**, and build the **VidCore** scheme. Or build from the terminal:

```sh
xcodebuild -project VidCore.xcodeproj -scheme VidCore -configuration Debug build
```

Add `CODE_SIGNING_ALLOWED=NO` to test compilation without code signing.

macOS may not let you register your own build of the media extensions unless you are a paid member of the Apple Developer Programme. Bundle identifiers use the `uk.tarun.vidcore` prefix. If you distribute your own build, change them - along with the iOS app group in `Support/` - to identifiers you control.

### iOS

The **VidCoreiOS** scheme builds the iOS app for arm64 iOS 26+ devices or the Simulator. Build the iOS dependencies first:

```sh
./Scripts/build-deps.sh --ios
```

Device builds require signing and use the app group `group.uk.tarun.vidcore`. For Simulator builds, run `./Scripts/build-deps.sh --ios-simulator` instead (some MetalFX and VideoToolbox features fall back on Simulator).

To test a device build from the command line:

```sh
xcodebuild -project VidCore.xcodeproj -scheme VidCoreiOS -destination 'generic/platform=iOS' build
```

### Tests

Test sources and small fixtures are included. Run the **Fast** test plan in Xcode, or from the terminal:

```sh
xcodebuild test -project VidCore.xcodeproj -scheme VidCore -testPlan Fast \
  -destination 'platform=macOS'
```

The `MKVReaderTests` scheme tests the Matroska reader on its own. The `Integration` and `Sanitizers` plans cover more of the engine and require a compatible Metal GPU (plus an HDR display for some checks).

## Command-line tool

`vidcore-cli` is bundled at `VidCore.app/Contents/MacOS/vidcore-cli` and lets you inspect and export videos from the terminal:

- `vidcore-cli probe <file>`  -  show streams, colour info, HDR metadata and chapters (`--json`, `--video-stream`, `--pictures`).
- `vidcore-cli export <file> -o <output>`  -  export using the same pipeline and checks as the app; supports container, codec, range, track, processing, geometry and GIF options, plus `--dry-run`, `--progress` and `--json`.
- `vidcore-cli processing-template`  -  print the default processing settings as JSON.

Symlink it onto your `PATH` for easier access:

```sh
ln -s /Applications/VidCore.app/Contents/MacOS/vidcore-cli /usr/local/bin/vidcore
```

By default, it reads custom models, shaders, LUTs and settings from VidCore's sandbox container. Pass `--support-dir <path>` if your terminal doesn't have access to that folder.

## Repository layout

| Path | Contents |
| --- | --- |
| `VidCore/` | macOS app: SwiftUI/AppKit UI, settings, utilities, app icon and licence texts |
| `VidCoreEngine/` | Shared engine: playback, demuxing, decoding, rendering, processing, subtitles, AirPlay and export |
| `VidCoreCLI/` | `vidcore-cli` |
| `QuickLook/`, `Spotlight/` | Quick Look preview/thumbnail extensions and Spotlight importer |
| `MediaCore/` | Extension-safe Swift media primitives shared by the app and reader |
| `MKV/` | Native Matroska/WebM parsing, indexing and demuxing |
| `MKVReader/` | MediaExtension format reader for MKV/WebM |
| `iOS/` | iOS 26+ app target |
| `Frameworks/TrueHD/` | Rust TrueHD/DTS:X decoder crate |
| `Models/` | Bundled ArtCNN Core ML upscaling models |
| `Support/` | Info plists and entitlements |
| `Scripts/build-deps.sh` | Build script for pinned static dependencies |
| `TestPlans/`, `*Tests/` | Test plans, tests and small fixtures |

## Licence and acknowledgements

VidCore is free software under the GNU Lesser General Public License, version 2.1 or later. See [COPYING](COPYING) (also bundled at `VidCore/Licenses/VidCore.txt`).

Third-party components are credited in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md), with their licence texts in `VidCore/Licenses/`. Add-ons downloaded through **Settings ▸ Add-ons** include their own licence files.
