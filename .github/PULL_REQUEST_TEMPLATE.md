## Summary

<!-- One‑paragraph description of what this PR changes and why. -->

## Type of change

- [ ] Bug fix (non‑breaking change that fixes an issue)
- [ ] New feature (non‑breaking change that adds capability)
- [ ] Refactor (no behavior change)
- [ ] Docs / tooling / build
- [ ] Breaking change

## Build verified

Run from a clean checkout and confirm:

```sh
./build.sh
```

- [ ] `./build.sh` completes with no errors
- [ ] App launches and the Welcome window appears
- [ ] The specific feature(s) touched by this change work as expected

For CI‑equivalent build (no install, no sign):

```sh
NO_INSTALL=1 SKIP_SIGN=1 CREATE_DMG=1 BUILD_PROFILE=optimized ./build.sh
```

## Testing

There is no automated test suite yet. Note here the manual checks you
performed (file format, codec, HDR, rclone, Anime4K preset, shortcut, etc.).

## Screenshots

If this PR changes the UI, attach before/after screenshots.

## Checklist

- [ ] Branch follows `feat/`, `fix/`, or `chore/` naming convention
- [ ] Commit messages use conventional prefixes (`feat:`, `fix:`, etc.)
- [ ] No new external dependency introduced
- [ ] License remains GPL‑3.0‑only; no incompatible code added
- [ ] `README.md` / `CONTRIBUTING.md` updated if user‑facing behavior changed