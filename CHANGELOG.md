# Changelog

All notable changes to Sidetone are recorded here.

## [1.0.0] — unreleased (build 1, tag `v1.0.0`)

### Changed
- Version numbering: marketing version `1.0.0` (was `1.0`), build `1`, git tag `v1.0.0`, archive `Sidetone-1.0.0-macOS-arm64-unnotarized.zip`. The scripts reject a version that is not MAJOR.MINOR.PATCH.
- The app, executable and Xcode scheme are named `Sidetone`.
- The bundle identifier is now `com.asynthetic.sidetone` (was the template placeholder). Development builds ask for microphone permission again and start with default settings once.
- Copyright (© 2026 Asynthetic LLC) and the Utilities category are in the app metadata; iOS template keys were removed from the Info.plist.
- Losing or changing the selected output, sleep and audio-service restarts now leave monitoring **Suspended** rather than Failed. Monitoring never moves to another output.
- Quitting no longer cancels a pending logout, restart or shutdown.
- Front-window meters sample at 25 Hz, redraw only on visible level changes (≥0.5 dB), and no longer make the window re-measure its scrolling layout on every update. Measured CPU while monitoring with the window open fell from 11.6 % to 9.3 % of one core on this Mac; with the window closed it stays at about 0.2 %.
- The app icon is rebuilt from vector artwork (`Waveform.svg` on a solid `Background.svg`) with the same colours and proportions. The compiled asset catalog shrank from 2.56 MB to 1.09 MB and the app from 3.6 MiB to 2.2 MiB. The original bitmap is kept in `design/icon-source/`.
- `scripts/release.sh` signs ad hoc by default and needs no Apple Developer membership, certificate, team or provisioning profile. The artifact is named `Sidetone-<version>-macOS-arm64-unnotarized.zip`. Developer ID signing and notarization remain available with `--signing developer-id --notarize`.

### Added
- Monitor menu with Start/Stop (⌘↩), Mute (⇧⌘M) and Export Diagnostics (⇧⌘E); About Sidetone in the menu bar extra.
- A link to Microphone privacy settings when access is denied.
- Diagnostic reports include the app version, build, architecture, report format and last error.
- `scripts/build.sh`, `test.sh`, `verify.sh` (with an `--adhoc` check: no team, certificate, provisioning profile or `get-task-allow`) and `release.sh`; a shared Xcode scheme.
- README instructions for checking the SHA-256 checksum, opening an unnotarized build through System Settings › Privacy & Security, and restoring microphone access after an ad hoc update.
- Unit tests for route policy, persistence, diagnostics serialization, gain transitions and buffer boundaries; opt-in read-only hardware tests.
