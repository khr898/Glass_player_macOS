# Glass Player

A native macOS video player built in Swift on top of [libmpv](https://mpv.io/).
Renders through Metal 3 / Core Video, decodes via VideoToolbox, and ships with
integrated [Anime4K](https://github.com/bloc97/Anime4K) upscaling shaders.

Repository: <https://github.com/khr898/Glass-player-macOS>

- **Requires:** macOS 14.0 or later, Apple Silicon (arm64)
- **License:** see `LICENSE`

## Features

**Rendering & decoding**
- Native Swift app shell with libmpv engine; Metal 3 presentation via `CAMetallayer`.
- Hardware decoding through VideoToolbox (all codecs, with software fallback).
- Display P3 wide‑gamut rendering; `ewa_lanczossharp` luma scaling.
- Debanding and deinterlace controls.

**HDR & Dolby Vision**
- Detects and badges HDR10, Dolby Vision, and HLG content in the video info panel.
- Conditional HDR profile: `spline` tone mapping, `hdr-compute-peak`, `target-peak=auto`,
  perceptual gamut mapping, native macOS HDR/EDR signaling (opt‑in via settings).

**Audio**
- Optional AC3 / DTS / DTS‑HD bitstream passthrough to a receiver (off by default).
- TrueHD / E‑AC3 (including Dolby Atmos) cannot be bitstreamed on macOS and are
  decoded to lossless multichannel PCM; macOS renders spatial audio from that PCM.
- Volume up to 200%; external audio track loading.

**Anime4K shaders**
- 39 bundled Anime4K GLSL shaders exposed as 12 presets (plus Off), split into
  **HQ** (larger CNN models, higher‑end GPUs) and **Fast** (smaller models, lower‑end GPUs).
- Cycle presets live with `Cmd+K`; per‑preset default configurable in Settings.

**Playback**
- Frame‑accurate step (forward/back), A–B loop, 0.25×–4× speed, audio/subtitle delay
  adjustment, brightness, aspect‑ratio override, float‑on‑top, fullscreen.
- Resume position on quit; `keep‑open` after EOF.
- Screenshots to PNG / JPEG / WebP.
- Open local files or URLs; drag‑and‑drop onto the window or Welcome screen.

**Remote & streaming**
- Built‑in **Remote Browser** for `rclone serve http` endpoints — browse and play
  remote media without mounting.
- Configurable network cache (up to 2 GB demuxer buffer), read‑ahead, reconnect,
  user‑agent, and force‑seekable stream options.

## Build from source

### 1. Prerequisites

- macOS 14.0 (Sonoma) or later on Apple Silicon (arm64).
- Xcode or the Xcode Command Line Tools (provides `swiftc`, `metal`, `iconutil`,
  `vtool`, `codesign`):
  ```sh
  xcode-select --install
  ```
- Homebrew with `mpv` installed:
  ```sh
  brew install mpv
  ```

### 2. Build & install

One command:

```sh
./build.sh
```

This compiles the app (arm64, deployment target 14.0), bundles every dylib into
`Contents/Frameworks`, rewrites each bundled Mach‑O's deployment floor back to 14.0
(Homebrew bottles otherwise pin to the build machine's macOS), verifies the bundle
is self‑contained, ad‑hoc signs it, and installs to `/Applications/Glass Player.app`.

A DMG is also produced at `build/macos/optimized/GlassPlayer.dmg`.

Build options (env vars):

| Variable | Default | Effect |
|---|---|---|
| `BUILD_PROFILE` | `optimized` | `optimized` (O3 + LTO) or `debug` |
| `NO_INSTALL` | `0` | `1` = skip copying to `/Applications` |
| `SKIP_SIGN` | `0` | `1` = skip ad‑hoc codesign (for CI) |
| `CREATE_DMG` | `1` | `0` = skip DMG creation |
| `BUILD_ROOT_DIR` | `./build/macos` | Override build output root |

### 3. Release build (matches CI)

The GitHub Actions release workflow (`.github/workflows/release.yml`) triggers on
any tag push matching `v*` and produces a signed DMG attached to a GitHub Release.
To reproduce that build locally without installing or signing:

```sh
NO_INSTALL=1 SKIP_SIGN=1 CREATE_DMG=1 BUILD_PROFILE=optimized ./build.sh
```

Output: `build/macos/optimized/GlassPlayer.dmg`.

### 4. Bypass the ad‑hoc signature prompt

The app is **ad‑hoc signed** (`codesign --sign -`) and is **not notarized**, so
Gatekeeper blocks first launch with *"Glass Player cannot be opened because it is
from an unidentified developer."* Bypass it with either:

```sh
# Strip the quarantine attribute, then launch normally:
xattr -cr "/Applications/Glass Player.app"
open "/Applications/Glass Player.app"
```

or right‑click the app → **Open** → **Open anyway** in the Gatekeeper dialog.

`build.sh` already runs `xattr -cr` after installing, so locally‑built copies launch
cleanly. The step above is only needed for copies distributed as a DMG.

## Anime4K shader presets

Mode descriptions below are from the [Anime4K documentation](https://github.com/bloc97/Anime4K/blob/master/README.md).

| Preset | Optimized for | Effect |
|---|---|---|
| **Mode A** | Most 1080p anime, some older 720p, most old SD | High perceptual quality; reconstructs degraded lines, reduces blur/noise/compression artifacts |
| **Mode B** | Most 720p anime, 1080p downscaled to 720p | Reduces ringing/aliasing from downsampling; softer line restoration |
| **Mode C** | 1080p downscaled to 480p, low‑degradation images, wallpapers | Highest PSNR; strongest denoising |
| **Mode A+A** | Mode A content at ×2+ upscale | Highest perceptual quality; double restoration pass |
| **Mode B+B** | Mode B content at ×2+ upscale | High perceptual quality; double pass |
| **Mode C+A** | Mode C content at ×2+ upscale | Slightly higher perceptual quality; denoise then restore |

Each mode ships in two tiers:

- **HQ** — uses VL (Very Large) CNN models. For higher‑end Apple Silicon GPUs
  (M1 Pro/Max, M2 Pro/Max, M3/M4).
- **Fast** — uses M/S (Medium/Small) CNN models. For lower‑end Apple Silicon GPUs
  (M1, M2).

Pick by inspecting the source in A → B → C order; use the matched `+` mode for
×2 or greater upscaling ratios.

## Keyboard shortcuts

| Action | Key |
|---|---|
| Play / Pause | `Space` or `K` |
| Seek −5 s / +5 s | `←` / `→` |
| Seek −10 s / +10 s | `J` / `L` |
| Frame step back / forward | `,` / `.` |
| Speed −0.25× / +0.25× (0.25–4×) | `[` / `]` |
| Volume −5 / +5 | `↓` / `↑` |
| Mute | `M` |
| Audio delay +0.1 s / −0.1 s | `;` / `'` |
| Reset audio delay | `\` |
| Audio delay ±0.001 s (fine) | `Cmd+]` / `Cmd+[` |
| Cycle audio track | `A` |
| Cycle subtitle track | `S` |
| Toggle subtitle visibility | `V` |
| Cycle aspect‑ratio override | `Shift+A` |
| Toggle fullscreen | `F` (or `Cmd+F`) |
| Exit fullscreen | `Esc` |
| Toggle video info panel | `I` (or `Cmd+I`) |
| Toggle deinterlace | `Cmd+D` |
| Set / clear A–B loop | `Cmd+L` |
| Brightness −5 / +5 | `Cmd+↓` / `Cmd+↑` |
| Take screenshot | `Cmd+Shift+S` |
| Half / Normal / Double window size | `Cmd+0` / `Cmd+1` / `Cmd+2` |
| Float on top | `Cmd+T` |
| Cycle Anime4K preset | `Cmd+K` |
| Open file | `Cmd+O` |
| Open URL | `Cmd+U` |
| Remote browser | `Cmd+R` |
| Settings | `Cmd+,` |
| Minimize | `Cmd+M` |
| Close window | `Cmd+W` |
| Quit | `Cmd+Q` |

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

## License

Glass Player is free software licensed under the **GNU General Public License
v3.0 only** (GPL‑3.0‑only). See [`LICENSE`](LICENSE) for the full text. The
bundled Anime4K shaders retain their own upstream license; see the
[Anime4K project](https://github.com/bloc97/Anime4K) for details.

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md).