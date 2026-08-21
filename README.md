# Glass Player

A modern, high-performance native macOS video player built in Swift on top of [libmpv](https://mpv.io/) and Apple's **Metal 4 / MetalFX** framework. Engineered specifically for Apple Silicon with hardware-accelerated super-resolution, 120Hz ProMotion motion interpolation, AI video denoising, and integrated [Anime4K](https://github.com/bloc97/Anime4K) shaders.

Repository: <https://github.com/khr898/Glass-player-macOS>

- **Requires:** macOS 14.0 (Sonoma) or later, Apple Silicon (M1/M2/M3/M4)
- **License:** GNU General Public License v3.0 ([`LICENSE`](LICENSE))

---

## Features

### 🚀 Metal 4 & MetalFX Super-Resolution
- **Hardware-Accelerated Scalers**: Real-time `MTLFXSpatialScaler` and temporal super-resolution upscaling for 720p/1080p content on 4K and Retina displays.
- **Zero-Copy Pipeline**: Direct `IOSurface` texture sharing between VideoToolbox, mpv, and Metal for ultra-low latency (< 15 ms).
- **Intelligent Gate**: Auto-detects upscale opportunities and bypasses downscaling (e.g. 4K on 1080p) to conserve battery and GPU cycles.

### 🎬 ProMotion 120Hz Frame Interpolation
- **Butter-Smooth Motion Engine**: Eliminates 3:2 pull-down judder on 24fps anime and cinematic content.
- **Display-Resample Synchronization**: Dynamically detects the display's native refresh rate (e.g. 120Hz ProMotion) and applies temporal `sphinx` frame blending (`tscale-blur=0.65`) for fluid panning shots.
- **Modes**: Off (Native FPS), 2× Frame Rate, or Match Display (120Hz ProMotion).

### 🤖 AI Video Denoise & Artifact Reduction
- **Real-Time Noise Reduction**: Bilateral and temporal denoising (`hqdn3d`) to remove MPEG/H.264 compression artifacts without blurring hand-drawn line art.
- **Modes**: Off, Subtle Denoise, or High Artifact Reduction.

### 🎥 Codecs & Hardware Decoding
- **VideoToolbox Hardware Acceleration**: Full hardware decode for HEVC, H.264, VP9, AV1, ProRes, and Apple ProRes RAW / APV.
- **Display P3 Wide Gamut**: Native HDR10, Dolby Vision, and HLG detection and tone-mapping with `CAMetalLayer` Extended Dynamic Range (EDR).

### ✨ Anime4K Shaders
- **39 Bundled Shaders**: Exposed as 12 presets (Mode A, B, C, A+A, B+B, C+A in HQ and Fast tiers).
- **Live Cycle**: Cycle presets in real time with `Cmd+K` or select from the player HUD.

### 📊 Live MetalFX Telemetry HUD (`Shift + M`)
- Floating liquid-glass HUD displaying live GPU latency (ms), input/output scaling dimensions, scaling factor, and active frame pacing.

### 🔄 Smart Video Resume (Watch Later)
- Automatically saves playback positions on window close, playlist change, or app quit (`Cmd+Q`), and resumes at the exact second upon re-opening.

### 🌐 Remote Streaming & Rclone Browser
- Built-in **Remote Browser** for `rclone serve http` endpoints.
- In-memory zero disk cache (`demuxer-max-bytes` up to 2 GB) with fast seek, auto-reconnect, and stream optimization.

---

## Keyboard Shortcuts

| Action | Shortcut |
|---|---|
| **Play / Pause** | `Space` or `K` |
| **Seek −5 s / +5 s** | `←` / `→` |
| **Seek −10 s / +10 s** | `J` / `L` |
| **Frame Step Back / Forward** | `,` / `.` |
| **Speed −0.25× / +0.25×** (0.25×–4×) | `[` / `]` |
| **Volume −5 / +5** (up to 200%) | `↓` / `↑` |
| **Mute / Unmute** | `M` |
| **Cycle Audio Track** | `A` |
| **Cycle Subtitle Track** | `S` |
| **Toggle Subtitle Visibility** | `V` |
| **Audio Delay +0.1 s / −0.1 s** | `;` / `'` |
| **Reset Audio Delay** | `\` |
| **Fine Audio Delay ±0.001 s** | `Cmd+]` / `Cmd+[` |
| **Cycle Aspect Ratio** | `Shift+A` |
| **Toggle MetalFX Telemetry HUD** | `Shift+M` |
| **Cycle Anime4K Shaders** | `Cmd+K` |
| **Toggle Video Info Panel** | `I` (or `Cmd+I`) |
| **Toggle Fullscreen** | `F` (or `Cmd+F`) |
| **Exit Fullscreen** | `Esc` |
| **Toggle Deinterlace** | `Cmd+D` |
| **Set / Clear A–B Loop** | `Cmd+L` |
| **Brightness −5 / +5** | `Cmd+↓` / `Cmd+↑` |
| **Take Screenshot** | `Cmd+Shift+S` |
| **Half / Normal / Double Window Size** | `Cmd+0` / `Cmd+1` / `Cmd+2` |
| **Float on Top** | `Cmd+T` |
| **Open File** | `Cmd+O` |
| **Open URL** | `Cmd+U` |
| **Remote Browser** | `Cmd+R` |
| **Settings** | `Cmd+,` |
| **Minimize** | `Cmd+M` |
| **Close Window** | `Cmd+W` |
| **Quit** | `Cmd+Q` |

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

This compiles the app, bundles all required dynamic libraries into `Contents/Frameworks`, rewrites deployment targets to macOS 14.0, ad-hoc codesigns the bundle, and installs the app to `/Applications/Glass Player.app`.

### 3. Verification & Testing
Run the automated end-to-end video features test suite:

```sh
./scripts/test_video.sh
```

Or benchmark your Apple Silicon GPU's Metal 4 and MetalFX performance:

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
| **Mode A+A** | Mode A content at 2×+ upscale | Double line reconstruction pass |
| **Mode B+B** | Mode B content at 2×+ upscale | Double de-aliasing pass |
| **Mode C+A** | Mode C content at 2×+ upscale | Denoise followed by line restoration |

---

## License

Glass Player is licensed under the **GNU General Public License v3.0 only** (GPL-3.0-only). See [`LICENSE`](LICENSE) for details. Bundled Anime4K shaders retain their upstream license.

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).