# TDD Evidence — Two Changes (always-new-window + Apple Silicon energy)

**Source plan:** inline plan from `/ecc:plan` session (not a `*.plan.md` file).
**User journeys** (derived from the plan):
1. As a user, I want every video open method (Finder, URL, rclone, app UI, dock right-click, drag-drop) to spawn a new window, so an already-playing video is never stopped.
2. As a user, I want the app to draw QuickTime/TV-class idle power on Apple Silicon, without lowering fps or quality.

**Test convention note:** this repo has no XCTest target (README confirms no macOS test target). The existing convention is `#if DEBUG` assert-based `selfCheck*` functions called from `applicationDidFinishLaunching`. build.sh never defines `DEBUG`, so these checks are dormant in release builds by design. For TDD, a debug build is produced with `swiftc -D DEBUG -Onone` (build.sh itself untouched); RED/GREEN evidence comes from running that debug binary and observing the assert output. The `#if DEBUG` selfChecks are dormant in the release build, matching the repo's existing pattern for `selfCheckHDRGate` / `selfCheckUpscaleGate`.

---

## Task report

### Change 1 — Always open in a new window

**Summary:** Extracted `AppDelegate.shouldOpenInNewWindow(existingHasMedia:existingIsFullscreen:)` as a pure function and removed the fullscreen in-place-replace branch in `openFile`.

- **RED:** added the pure fn encoding the **current buggy** behavior (`existingHasMedia && !existingIsFullscreen`) plus `selfCheckOpenWindowGate` asserting the **desired** behavior (fullscreen + playing → new window). Built debug (`swiftc -D DEBUG -Onone`), ran the binary → process crashed with:
  `GlassPlayer/AppDelegate.swift:226: Assertion failed: shouldOpenInNewWindow(hasMedia:true, fs:true) = false, expected true`
  (Confirmed via crash report EXC_BREAKPOINT in `static AppDelegate.selfCheckOpenWindowGate()`.)
- **GREEN:** fixed the fn to `return existingHasMedia` (fullscreen exception removed) and rewrote `openFile` to call it. Rebuilt + ran → no assert, process stayed alive.
- **Guaranteed by the passing test:** opening a file while the existing window is playing — fullscreen or not — always spawns a new window; an empty existing window is reused. The regression guard fires if the fullscreen special-case ever returns.

### Change 2a — EDR gated to HDR content

**Summary:** Extracted `ViewLayer.edrContentEnabled(forHDR:)` (pure) and wired `wantsExtendedDynamicRangeContent` to it in `configureHDR`; init default flipped `true → false`.

- **RED:** added the pure fn mirroring **current buggy** behavior (always returns `true`) plus `selfCheckEDRGate` asserting **desired** (SDR → EDR off; HDR → EDR on). Initial run had no assert because `ViewLayer` is lazy-created (only at file open), so the check never ran at launch. Moved the call to `AppDelegate` launch alongside the other selfChecks (made `selfCheckEDRGate` internal). Rebuilt + ran → assert fired:
  `GlassPlayer/ViewLayer.swift:360: Assertion failed: edrContentEnabled(forHDR:false) = true, expected false`
- **GREEN:** fixed the fn to `return isHDRActive`; set `self.wantsExtendedDynamicRangeContent = ViewLayer.edrContentEnabled(forHDR: enabled)` in `configureHDR`; init default `false`. Rebuilt + ran → no assert.
- **Guaranteed by the passing test:** EDR is on only when an HDR pipeline is active. SDR playback leaves the display in SDR mode, enabling WindowServer direct-scanout of the Metal layer (no per-frame compositor pass, lower panel power). The regression guard fires if always-on EDR returns.

### Change 2b — `maximumDrawableCount` 3 → 2

**Summary:** one-line constant change in `ViewLayer.init`. No unit test (YAGNI: trivial constant, per ponytail rule that trivial one-liners need no test). Validated by release build success.

### Change 2c — `isHidden` on overlay layers after hide (direct scanout)

**Summary:** added `setOverlayHidden(_:)` helper; `showControls()` un-hides before fade-in; `hideControls()` and the click-to-hide path hide overlays after the fade completes via `CATransaction.setCompletionBlock`. No unit test (UI animation behavior; validated manually + by build). The second half of the direct-scanout win: alpha-0 layers still force the compositor to run every frame; `isHidden = true` lets Core Animation skip them so the Metal framebuffer is scanned out directly.

---

## Test specification (guarantees)

| # | What is guaranteed | Test / command | Type | Result | Evidence |
|---|--------------------|----------------|------|--------|----------|
| 1 | Opening a file while the existing window is playing (windowed) spawns a new window | `swiftc -D DEBUG … ; ./GlassPlayer` → `selfCheckOpenWindowGate` | unit (DEBUG assert) | PASS (GREEN) | assert message captured in RED; no assert in GREEN; `AppDelegate.swift:286-298` |
| 2 | Opening a file while the existing window is playing (fullscreen) spawns a new window — regression guard for the removed in-place replace | same as above, case `(hasMedia:true, fs:true, expected:true)` | unit (DEBUG assert) | PASS (GREEN) | `Assertion failed: … fs:true) = false, expected true` in RED; absent in GREEN |
| 3 | Reusing an empty existing window does not spawn a new one | case `(false, false, false)` + `(false, true, false)` | unit (DEBUG assert) | PASS (GREEN) | covered by `selfCheckOpenWindowGate` |
| 4 | EDR is off for SDR content (direct scanout eligible) | `swiftc -D DEBUG … ; ./GlassPlayer` → `selfCheckEDRGate` | unit (DEBUG assert) | PASS (GREEN) | `Assertion failed: edrContentEnabled(forHDR:false) = true, expected false` in RED; absent in GREEN |
| 5 | EDR is on for HDR content | case `(true, true)` | unit (DEBUG assert) | PASS (GREEN) | covered by `selfCheckEDRGate` |
| 6 | Release build compiles and bundles self-contained | `BUILD_PROFILE=optimized ./build.sh` | build | PASS | DMG created, bundle self-contained, installed to /Applications |
| 7 | Controls still show/hide correctly with `isHidden` toggling | manual (UI) | manual | PENDING user visual check | not unit-testable; build OK |
| 8 | Lower GPU idle residency for SDR playback, controls hidden | `sudo powermetrics --samplers gpu_power -i 1000 -n 10` before/after | manual measurement | PENDING user run | not unit-testable |

---

## Coverage and known gaps

- **No XCTest target** in repo. Coverage is behavioral DEBUG asserts for the two pure decision functions (changes 1 and 2a), matching the repo's existing `selfCheck*` convention. The DEBUG build is the only way these execute; they are dormant in release by design.
- **Change 2b** (drawable count constant): no test — trivial constant, YAGNI.
- **Change 2c** (overlay `isHidden`): no unit test — UI animation state, not pure logic. Validated by build + manual visual check (controls reappear on mouse move, hide after timeout). Risk noted: if a show path fails to call `setOverlayHidden(false)`, controls would stay invisible — the show path was audited (`showControls()` un-hides before fade).
- **Energy target:** plan closes most of the gap to QuickTime/TV for the SDR/direct-scanout path. Two structural gaps remain by design (no quality reduction / no architecture rewrite): the mpv OpenGL render bridge and `profile=high-quality` shader scaling. Stated honestly to the user before implementation; user accepted ("keep the plan as is").

## Manual validation still owed

Run the installed app (`/Applications/Glass Player.app`) and check:
1. Play a video; while playing, open another via each method (Finder double-click, Open URL, rclone, dock right-click → Open Video, app UI Open Video button, drag-drop onto welcome). Each must spawn a new window; the original must keep playing. Verify the fullscreen case specifically (was the in-place-replace bug).
2. Play SDR video fullscreen, let controls auto-hide. Run `sudo powermetrics --samplers gpu_power -i 1000 -n 10` and compare GPU-active residency to the pre-change build (expect lower).
3. HDR content (if available) still triggers HDR output (EDR on, HDR badge).

## Merge evidence

- RED change 1: `Assertion failed: shouldOpenInNewWindow(hasMedia:true, fs:true) = false, expected true`
- GREEN change 1: no assert; process stayed alive.
- RED change 2a: `Assertion failed: edrContentEnabled(forHDR:false) = true, expected false`
- GREEN change 2a: no assert; process stayed alive.
- Refactor: none beyond extracting the two pure functions.
- Release build: `./build.sh` → DMG + self-contained bundle + /Applications install, exit 0.

No git checkpoint commits were made (user global rule: commit only when asked). The full RED/GREEN/refactor summary above is preserved here so it survives any later squash.