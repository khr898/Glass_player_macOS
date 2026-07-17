# Settings ↔ Backend Audit

Audit of every Settings UI key: is it actually read by backend/app code?

## Method

`grep -rn "<key>" Sources/*.swift` outside `SettingsWindow.swift`. A key is **wired** if app code reads it from `UserDefaults`; **dead** if only `SettingsWindow` writes it.

## Result

### mpv-backed keys (48) — wired ✓

All entries in `kMPVSettings` (Shared.swift) are applied to mpv by:
- `MPVController.applyUserDefaultsToMPV()` — once after `mpv_initialize` (MPVController.swift:1043).
- `SettingsWindow.applySettingToMPV()` — live to every open window (SettingsWindow.swift:1057).
- `applySpecialMPVSetting` — multi-property keys `audioPassthrough`, `resumePlayback` (Shared.swift).

### App-behavior keys — were DEAD, now wired ✓ (Phase A)

| Key | UI | Reader before | Reader after |
|---|---|---|---|
| `pauseOnFocusLoss` | General toggle | — | `PlayerWindow.windowDidResignKey/BecomeKey` |
| `showWelcome` | General toggle | — | `AppDelegate.applicationDidFinishLaunching` |
| `quitWhenAllClosed` | General toggle | — | `AppDelegate.applicationShouldTerminateAfterLastWindowClosed` |
| `keepOnTop` | General toggle | — | `PlayerWindow.applyKeepOnTop` (+ live) |
| `windowResize` | General popup | — | `PlayerWindow.resizeWindowToVideo` |
| `cursorAutohide` | General popup | — (hardcoded 3.0s) | `PlayerWindow.controlsAutohideInterval` |
| `defaultSpeed` | Video popup | — | `PlayerWindow.applyDefaultSpeed` (on load) |

### Special keys — wired ✓

| Key | Reader |
|---|---|
| `enableHDR` | `PlayerWindow.updateHDRMode` (PlayerWindow.swift:1861) |

### Live-apply coverage

`SettingsWindow.applySettingToMPV` now applies behavior keys live:
- `keepOnTop` → `pw.applyKeepOnTop()` on every open window.
- `cursorAutohide` → `pw.resetHideTimer()` (new interval applies next hide).
- `pauseOnFocusLoss`, `windowResize`, `defaultSpeed`, `showWelcome`, `quitWhenAllClosed` → take effect at next load/lifecycle event (documented no-op live).

## Verification

`swiftc -typecheck Sources/*.swift` → exit 0 (only pre-existing OpenGL-deprecation warnings).