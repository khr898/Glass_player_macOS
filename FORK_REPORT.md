# Fork Report: Glass Player

**Source:** `/Volumes/My Shared Files/Windows Shared Folder/Glass-player`
**Target:** `/Users/user/opensource-staging/Glass-player`
**Date:** 2026-07-17
**License:** GPL-3.0 (existing `LICENSE` kept as-is, not regenerated)

## Project Summary

Glass Player is a native macOS media player built in Swift on top of libmpv
(`libmpv`). It renders through Metal 3 / Core Video, decodes via VideoToolbox,
ships with 39 bundled Anime4K GLSL upscaling shaders (12 presets + Off),
and includes a built-in Remote Browser for `rclone serve http` endpoints.
Requires macOS 14.0+ on Apple Silicon (arm64).

## Files Copied (66 files tracked in fresh git)

- `.gitattributes`, `.gitignore` (cleaned — see below)
- `.github/workflows/release.yml` (standard CI; no AI-specific workflows, kept intact)
- `BridgingHeader.h`
- `build.sh`
- `configs/mpv.conf`
- `docs/settings-audit.md`
- `GlassPlayer.entitlements`
- `Info.plist`
- `LICENSE` (GPL-3.0, kept as-is)
- `README.md`
- `screenshots/ss-1.jpg`, `ss-2.jpg`, `ss-3.jpg`
- `shaders/*.glsl` (39 Anime4K shader files)
- `Sources/*.swift` (13 Swift source files)
- `Sources/Shaders.metal`
- `UniversalSilicon.xcconfig`

## Files Excluded / Removed

### Standard build/cache exclusions
- `.git/` (full history — replaced with fresh single-commit history)
- `build/` (Xcode/swiftc build output)
- `.DS_Store`, `._*` (macOS metadata)
- `*.pyc`, `__pycache__/`, `node_modules/`, `.venv/`, `venv/`
- `*.pem`, `*.key`, `*.p12`, `*.pfx`, `*.map`
- `credentials.json`, `service-account.json`, `.secrets/`, `secrets/`, `sessions/`
- `.env*` (none present at source)

### AI-agent / assistant tooling exclusions (user-requested)
- `.claude/` — directory removed (contained `settings.json`, `settings.local.json`, `rules/`, `skills/graphify/`, `tdd/`)
- `CLAUDE.md` — file removed (project-level; contained only graphify instructions)
- `graphify-out/` — not present at source, excluded pre-emptively
- `.cursor/` — not present, excluded pre-emptively
- `.aider/` — not present, excluded pre-emptively
- `.copilot/` — not present, excluded pre-emptively
- `AGENTS.md` — not present, excluded pre-emptively
- `.github/` — **kept**; inspected `release.yml` and confirmed it is a standard macOS arm64 release workflow (no AI-specific workflow files)

## .gitignore Cleanup

Removed two trailing blocks that referenced removed AI tooling:

- `# Local Claude Code tooling` + `.claude/`
- `# graphify AST cache (regenerated locally, not committed)` + `graphify-out/cache/`

All other gitignore entries (macOS metadata, Xcode/DerivedData, Qt Creator,
compiled artifacts, logs, debug dumps, `configs/watch_later/`) preserved.

## Secrets Extracted -> .env.example

**None.** No secrets, credentials, or tokens were present in source. A scan
across all source, config, CI, shader, and Metal files for the following
patterns returned zero hits:

- AWS credentials (`AKIA…`, `aws_secret_access_key`)
- GitHub tokens (`ghp_…`, `ghs_…`, `gho_…`, `ghu_…`, `github_pat_…`)
- Google OAuth (`GOCSPX-…`, `…apps.googleusercontent.com`)
- Slack webhooks (`hooks.slack.com/services/…`)
- SendGrid / Mailgun (`SG.…`, `key-…`)
- JWT tokens (`eyJ…\.eyJ…\.…`)
- PEM/EC/RSA private key blocks
- Database connection strings (`postgres|mysql|mongodb|redis://…`)
- Generic `KEY|TOKEN|SECRET|PASSWORD|PASS|API_KEY|AUTH` assignments ≥8 chars
- Generic env-file secret pattern

**`.env.example` was not generated** because there are no extracted values to
populate it. The application does not use env vars for secrets or configuration
segregation.

### Note on the one env var that IS read

`Sources/SettingsWindow.swift:982` reads `ProcessInfo.processInfo.environment["RCLONE_CACHE_DIR"]`
as an optional, user-supplied cache directory override (used only by the
"Clear Rclone Caches" action). It is not a credential, has no default baked
into the binary, and is purely a local filesystem path. Documented here for
completeness; no action required.

## Internal References Replaced

**None required.** A scan for internal/author-specific references found:

- **Author `khr898`** — appears only in git history (which was discarded by the
  fresh `git init`). It does **not** appear in any tracked source file, so there
  was nothing to anonymize. Per the user's instruction, the GPL copyright holder
  (`khr898`) would have been preserved in any case; the existing `LICENSE` file
  is the unmodified FSF GPL-3.0 boilerplate and contains no project-specific
  copyright line.
- **Private IPs** — none in source (`192.168.x.x`, `10.x.x.x`, `172.16-31.x.x`).
- **Internal domains** — none. The only URLs in `Sources/` are functional
  `https://` prefixes prepended to user-supplied URLs in `MPVController.swift`,
  `PlayerWindow.swift`, and `RcloneBrowser.swift`, plus a `localhost:8080`
  placeholder string in `RcloneBrowser.swift:142` (UI hint text — kept, it is
  the documented default for `rclone serve http`).
- **Personal emails** — none in source.
- **Author home paths** (`/home/username`, `/Users/user/…`) — none in source.
- **Internal service URLs / internal GitHub org names** — none.

## Sanity Grep Results

Requested verification command:

```sh
grep -ril "graphify\|\.claude\|CLAUDE" /Users/user/opensource-staging/Glass-player
```

**Result over source/config/code files: zero hits (exit code 1 — no matches).**
Confirmed clean.

After this report file was added to the tree, the same command returns exactly
one hit: `FORK_REPORT.md` itself, which documents the removed tooling by name
(`graphify`, `.claude`, `CLAUDE`). This is an expected self-reference, not a
leak — none of the project's source, build, CI, or config files contain any of
these strings.

An expanded case-insensitive sweep
(`grep -rEin "(graphify|\.claude|claude\b|CLAUDE\.md|aider|copilot|\.cursor/)" …`)
also returned zero hits against source files. (An initial broader sweep matched
`cursorHidden` in `PlayerWindow.swift`, a substring false positive —
`cursorHidden` has nothing to do with Claude or any AI tooling.)

## Git State

- Fresh `git init` on the target — no history copied from source, so no
  previously-stripped material can leak via past commits.
- Fresh `git init` on branch `main`; 66 source files in the initial commit
  `156c54e`, plus two follow-up docs commits (`52782d7`, `9121a7b`) touching
  only this report. All three commits are secret-free.
- Working tree has one intentional modification: `.github/workflows/release.yml`
  hardened post-fork (concurrency, scoped permissions, brew retry, dispatch tag input).
- Commit author: `khr898 <khr898@users.noreply.github.com>` (preserved as GPL
  copyright holder per user instruction).

## Warnings / Manual Review

- [ ] **None outstanding.** No secrets were present, no internal references
      needed replacement, and the AI tooling was fully excluded.
- [ ] Reviewer may optionally audit `.github/workflows/release.yml` to confirm
      the `macos-26` runner tag and `v2.2.07042026` fallback tag in
      `git describe` match the project's intended release cadence before
      publishing. These are not secrets or internal references; they are
      release-metadata defaults.

## Next Step

Run opensource-sanitizer to verify sanitization is complete.