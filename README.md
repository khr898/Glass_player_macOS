# Glass Player

[![Platform](https://img.shields.io/badge/Platform-macOS%2014.0%2B-black?style=flat&logo=apple&logoColor=white)](https://apple.com)
[![Architecture](https://img.shields.io/badge/Architecture-Apple%20Silicon%20(arm64)-555555?style=flat&logo=apple&logoColor=white)](https://apple.com)
[![Swift](https://img.shields.io/badge/Language-Swift%205.10%2B-F05138?style=flat&logo=swift&logoColor=white)](https://swift.org)
[![Graphics](https://img.shields.io/badge/Graphics-Metal%204%20%2F%20MetalFX-007AFF?style=flat&logo=apple&logoColor=white)](https://developer.apple.com/metal/)
[![Engine](https://img.shields.io/badge/Engine-libmpv-662255?style=flat&logo=mpv&logoColor=white)](https://mpv.io)
[![License](https://img.shields.io/badge/License-GPL--3.0-blue.svg?style=flat)](LICENSE)

A high-performance native macOS video player built in Swift on top of [libmpv](https://mpv.io/) and Apple's **Metal 4 / MetalFX** framework. Engineered specifically for Apple Silicon with hardware-accelerated super-resolution, ProMotion 120Hz smooth motion synchronization, anime-aware motion interpolation, real-time AI video denoising, and integrated [Anime4K](https://github.com/bloc97/Anime4K) shaders.

Repository: <https://github.com/khr898/Glass-player-macOS>

- **Requirements:** macOS 14.0 (Sonoma) or later, Apple Silicon (M1/M2/M3/M4/M5)
- **License:** GNU General Public License v3.0 ([`LICENSE`](LICENSE))

---

## Features

### Metal 4 & MetalFX Super-Resolution
- **Hardware-Accelerated Scalers**: Real-time `MTLFXSpatialScaler` and temporal super-resolution upscaling for 480p/720p/1080p content on 4K and Retina displays.
- **Zero-Copy Pipeline**: Direct `IOSurface` texture sharing between VideoToolbox, mpv, and Metal for ultra-low latency (< 15 ms).
- **Intelligent Gating**: Auto-detects upscale requirements and bypasses downscaling to conserve GPU cycles and battery life.

### ProMotion 120Hz Smooth Motion & Display Synchronization
- **Butter-Smooth Motion Engine**: Eliminates 3:2 pull-down judder on 24fps anime and cinematic content while preserving natural film cadence.
- **Display-Resample Synchronization**: Dynamically detects the active display's native refresh rate (e.g. 120Hz ProMotion) with temporal oversampling and Mitchell-Netravali filtering.
- **Modes**: Match Display (120Hz/60Hz ProMotion), Oversample, Mitchell-Netravali, Linear, or Off.

### Motion Interpolation & Anime Frame Generation (MEMC)
- **Anime Cadence Deduplication**: Automatically detects and strips repeated frames (8fps/12fps holds) common in animated content.
- **Motion-Compensated In-Betweening (MCI)**: Synthesizes genuine intermediate frames for fluid 60 FPS output.
- **External MEMC Engine Bridge**: Integrated IPC socket bridge supporting SVP 4 Mac and VapourSynth optical flow.
- **AC-Aware Power Gating**: Automatically bypasses heavy frame generation when running on battery power or Low Power Mode.

### AI Video Denoising & Artifact Reduction
- **Real-Time Noise Reduction**: Bilateral and temporal denoising (`hqdn3d`) to remove MPEG/H.264 compression artifacts without blurring hand-drawn line art.
- **Modes**: Off, Subtle Denoise, or High Artifact Reduction.

### Codecs & Hardware Decoding
- **VideoToolbox Hardware Acceleration**: Full hardware decode for HEVC, H.264, VP9, AV1, ProRes, and Apple ProRes RAW / APV.
- **Display P3 Wide Gamut**: Native HDR10, Dolby Vision, and HLG detection and tone-mapping with `CAMetalLayer` Extended Dynamic Range (EDR).
- **Dynamic Format Badges**: Live HUD indicator badges for MetalFX, 120 FPS / 60 FPS, Dolby Vision, HDR10, Atmos, 5.1, and 4K.

### Anime4K Shaders
- **39 Bundled Shaders**: Exposed as 12 presets (Mode A, B, C, A+A, B+B, C+A in HQ and Fast tiers).
- **Live Cycle**: Cycle presets in real time with `Cmd+K` or select directly from the player HUD.

### Live MetalFX Telemetry HUD (`Shift + M`)
- Floating liquid-glass HUD displaying live GPU latency (ms), input/output scaling dimensions, scaling multiplier, and active frame pacing.

### Smart Video Resume (Watch Later)
- Automatically persists playback positions on window close, playlist change, or app quit (`Cmd+Q`), and resumes at the exact second upon re-opening.

### Timeline Chapter Markers & Skip Chapter
- **Visual Chapter Notches**: Automatically renders subtle chapter tick dividers across the timeline slider based on media chapter timestamps.
- **Dynamic Skip Chapter Button**: Displays a dedicated skip chapter button in the HUD controls when media contains chapters.
- **Chapter Hover Context**: Hovering over the timeline preview displays the active chapter title alongside the timestamp.
- **Chapter Navigation Menu**: Pop-up menu to jump directly to any chapter.

### Remote Streaming & Rclone Browser
- Built-in **Remote Browser** for `rclone serve http` endpoints.
- In-memory zero disk cache (`demuxer-max-bytes` up to 2 GB) with fast seek, auto-reconnect, and stream optimization.

---

## Keyboard Shortcuts

| Action | Shortcut |
|---|---|
| **Play / Pause** | `Space` or `K` |
| **Seek -5 s / +5 s** | `Left Arrow` / `Right Arrow` |
| **Seek -10 s / +10 s** | `J` / `L` |
| **Next Chapter** | `Shift + N` |
| **Previous Chapter** | `Shift + P` |
| **Frame Step Back / Forward** | `,` / `.` |
| **Speed -0.25x / +0.25x** (0.25x-4x) | `[` / `]` |
| **Volume -5% / +5%** (up to 200%) | `Down Arrow` / `Up Arrow` |
| **Mute / Unmute** | `M` |
| **Cycle Audio Track** | `A` |
| **Cycle Subtitle Track** | `S` |
| **Toggle Subtitle Visibility** | `V` |
| **Audio Delay +0.1 s / -0.1 s** | `;` / `'` |
| **Reset Audio Delay** | `\` |
| **Fine Audio Delay +/-0.001 s** | `Cmd + ]` / `Cmd + [` |
| **Cycle Aspect Ratio** | `Shift + A` |
| **Toggle MetalFX Telemetry HUD** | `Shift + M` |
| **Cycle Anime4K Shaders** | `Cmd + K` |
| **Toggle Video Info Panel** | `I` (or `Cmd + I`) |
| **Toggle Fullscreen** | `F` (or `Cmd + F`) |
| **Exit Fullscreen** | `Esc` |
| **Toggle Deinterlace** | `Cmd + D` |
| **Set / Clear A-B Loop** | `Cmd + L` |
| **Brightness -5 / +5** | `Cmd + Down Arrow` / `Cmd + Up Arrow` |
| **Take Screenshot** | `Cmd + Shift + S` |
| **Half / Normal / Double Window Size** | `Cmd + 0` / `Cmd + 1` / `Cmd + 2` |
| **Float on Top** | `Cmd + T` |
| **Open File** | `Cmd + O` |
| **Open URL** | `Cmd + U` |
| **Remote Browser** | `Cmd + R` |
| **Settings** | `Cmd + ,` |
| **Minimize** | `Cmd + M` |
| **Close Window** | `Cmd + W` |
| **Quit** | `Cmd + Q` |

---

## Build from Source

### 1. Prerequisites
- macOS 14.0 (Sonoma) or later on Apple Silicon (arm64).
- Xcode Command Line Tools:
  ```sh
  xcode-select --install
  ```
- Homebrew with `mpv` and `ffmpeg`:
  ```sh
  brew install mpv ffmpeg
  ```

### 2. Build & Install
Run the build script:

```sh
./build.sh
```

This compiles the application, bundles all required dynamic libraries into `Contents/Frameworks`, rewrites deployment targets to macOS 14.0, ad-hoc codesigns the bundle, and installs the app to `/Applications/Glass Player.app`.

### 3. Verification & Testing
Run the automated end-to-end video features test suite:

```sh
./scripts/test_video.sh
```

Run the autonomous AI and Metal stream pipeline analyzer:

```sh
./test_pipeline.sh
```

Or benchmark Apple Silicon GPU Metal 4 and MetalFX performance:

```sh
swift scripts/verify_metal4.swift
```

---

## Anime4K Shader Presets

Mode descriptions from the [Anime4K project](https://github.com/bloc97/Anime4K):

| Preset | Optimized for | Effect |
|---|---|---|
| **Mode A** | 1080p anime, older 720p, old SD | High perceptual quality; reconstructs degraded lines, reduces blur/noise |
| **Mode B** | 720p anime, 1080p downscaled to 720p | Reduces ringing/aliasing; softer line restoration |
| **Mode C** | 1080p downscaled to 480p, wallpapers | Highest PSNR; strongest denoising |
| **Mode A+A** | Mode A content at 2x+ upscale | Double line reconstruction pass |
| **Mode B+B** | Mode B content at 2x+ upscale | Double de-aliasing pass |
| **Mode C+A** | Mode C content at 2x+ upscale | Denoise followed by line restoration |

---

## Screenshots

<table>
  <tr>
    <td align="center"><img src="screenshots/ss-1.jpg" width="600" alt="ss-1"></td>
  </tr>
  <tr>
    <td align="center"><img src="screenshots/ss-2.jpg" width="600" alt="ss-2"></td>
  </tr>
  <tr>
    <td align="center"><img src="screenshots/ss-3.jpg" width="600" alt="ss-3"></td>
  </tr>
</table>

---

## License

Glass Player is licensed under the **GNU General Public License v3.0 only** (GPL-3.0-only). See [`LICENSE`](LICENSE) for details. Bundled Anime4K shaders retain their upstream license.

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).