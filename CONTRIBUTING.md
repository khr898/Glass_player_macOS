# Contributing to Glass Player

Thanks for your interest in improving Glass Player. This document describes how
to build, run, validate, and submit changes.

## Prerequisites

- macOS 14.0 (Sonoma) or later on Apple Silicon (arm64).
- Xcode or the Xcode Command Line Tools:
  ```sh
  xcode-select --install
  ```
- Homebrew with `mpv` installed:
  ```sh
  brew install mpv
  ```

## Build

From the repository root:

```sh
./build.sh
```

This compiles the app (arm64, deployment target 14.0), bundles the libmpv dylibs
into `Contents/Frameworks`, ad‑hoc signs the bundle, and installs it to
`/Applications/Glass Player.app`. A DMG is produced at
`build/macos/optimized/GlassPlayer.dmg`.

For a CI‑equivalent build that skips install and signing:

```sh
NO_INSTALL=1 SKIP_SIGN=1 CREATE_DMG=1 BUILD_PROFILE=optimized ./build.sh
```

See [`README.md`](README.md) for the full set of build options.

## Run

After a local build:

```sh
open "/Applications/Glass Player.app"
```

Or run directly from the build tree without installing:

```sh
open "build/macos/optimized/Glass Player.app"
```

The first launch of an ad‑hoc signed copy may need the Gatekeeper quarantine
attribute stripped:

```sh
xattr -cr "build/macos/optimized/Glass Player.app"
```

## Test

There is currently no automated test suite. Before opening a pull request:

1. Run `./build.sh` from a clean checkout and confirm it succeeds with no
   errors.
2. Launch the built app and verify it opens the Welcome window and can play a
   local file or URL.
3. If your change touches a specific feature (Anime4K presets, rclone browser,
   HDR detection, shortcuts, etc.), exercise that feature manually.

A follow‑up contribution to add a smoke test harness would be welcome.

## Branch and pull request workflow

- Branch off `main` using the convention `feat/<short-description>` for new
  features, `fix/<short-description>` for bug fixes, or
  `chore/<short-description>` for tooling/docs. This matches the existing
  history (e.g. `feat/liquid-glass-14plus-rolled`).
- Keep commits focused; use conventional commit prefixes (`feat:`, `fix:`,
  `refactor:`, `docs:`, `test:`, `chore:`, `perf:`, `ci:`).
- Open a pull request against `main` and fill in the
  [PR template](.github/PULL_REQUEST_TEMPLATE.md).
- Confirm the CI build workflow (if it runs on your branch) passes.

## Code style

- Swift, plain `.swift` files, no external package manager — `build.sh` invokes
  `swiftc` directly.
- Prefer small, focused files under `Sources/`. Each file maps to a screen or
  controller (e.g. `PlayerWindow.swift`, `MPVController.swift`,
  `RcloneBrowser.swift`, `SettingsWindow.swift`).
- `camelCase` for identifiers, `PascalCase` for types, `UPPER_SNAKE_CASE` for
  constants.
- Do not introduce a new dependency. Anything that requires a system library
  should come from the libmpv/Homebrew toolchain already in use.

## Reporting issues

Use the [bug report](.github/ISSUE_TEMPLATE/bug_report.md) or
[feature request](.github/ISSUE_TEMPLATE/feature_request.md) templates when
opening an issue. Include the macOS version, app version (from Info.plist or the
About panel), and a clear reproduction.

## License

By contributing, you agree that your changes will be licensed under the
GNU General Public License v3.0 only (GPL‑3.0‑only), the project's license —
see [`LICENSE`](LICENSE).