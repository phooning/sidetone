# Sidetone production readiness report

Date: 2026-12-14. Machine: MacBook Pro (Apple M5, 10 cores, 16 GB), macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Swift 6.4.2.
Scope: the working tree at `fdd7943` (clean before this work). Nothing was committed, pushed, published or notarized.

Updated the same day for zero-cost distribution: Sidetone ships ad hoc signed and unnotarized, without a paid Apple Developer Program membership. Developer ID signing and notarization are optional future capabilities, not blockers. See §7 for this pass (distribution, icon size, meter CPU).

**Verified** means I ran it on this machine and observed the result. **Assumed** or **unverified** marks everything else.

---

## 1. Baseline

### Architecture

| Layer | Files | Role |
|---|---|---|
| Realtime C | `sidetone/Audio/Realtime/Realtime.{h,c}` | HAL IOProc `st_io`, overload listener, atomic controls and counters |
| Core Swift | `sidetone/Audio/Core/*.swift` | HAL property helpers, endpoint catalog, output route safety, format validation, configuration persistence, phase/recovery/progress policy, diagnostic types |
| Session | `sidetone/Audio/HALSession.swift`, `StartupTrace.swift` | Private aggregate or duplex device, IOProc registration, listeners, start/stop/teardown, startup timeline |
| App | `MonitorModel.swift`, `ContentView.swift`, `MyApp.swift`, `Audio/Diagnostics.swift` | Main-actor state machine, UI, menu bar extra, sleep/termination handling, export |
| Package | `Package.swift`, `Tests/` | SwiftPM builds the C and Core sources for XCTest; the app target compiles the same files |

**Signal path.** Selected input channel → HAL input buffer (aggregate input subdevice or duplex device) → `st_io` (NaN/Inf → 0, metering, linear gain ramp in double precision, clamp to ±1) → the first two channels of the selected output → HAL. Distinct devices are joined in a **private** aggregate (`kAudioAggregateDeviceIsPrivateKey`) whose main/clock device is the selected output, with high-quality drift compensation on the input subdevice. The input clock is therefore resampled to the output clock by Core Audio; Sidetone has no FIFO of its own. Equal nominal rates are never treated as a shared clock.

**Thread ownership.**

| Thread | Owns / does |
|---|---|
| HAL I/O thread | `st_io` only: reads `layout`, atomics, ramp state (`current/target/step/remaining`, timestamp trackers) that only it writes. No allocation, locks, logging, Objective-C or Swift. |
| HAL notification threads | `count_overload` (one relaxed atomic add); listener blocks run on the serial queue `Sidetone.HAL.events` and only call `st_disarm` plus a main-actor hop |
| Detached tasks | Blocking HAL calls: catalog, aggregate creation, IOProc create/start/stop/destroy, listener add/remove |
| Main actor | `MonitorModel` state, UI, watchdog (2 s), meters (20 Hz, window visible only) |

`STRealtime` is allocated before start, retained by `HALSession.retainedClient` and by every listener block, and freed only after `AudioDeviceStop` (synchronous off the I/O thread), `AudioDeviceDestroyIOProcID` and overload-listener removal succeed. A failed teardown keeps the state alive (deliberate leak instead of a use-after-free).

### Initial build and test results (before any change)

| Check | Result |
|---|---|
| `xcodebuild -scheme sidetone -configuration Release` | Succeeded, no compiler warnings (one App Intents metadata note) |
| `swift test` | 22 tests, 0 failures |
| Product | `sidetone.app`, executable `sidetone`, `CFBundleName` `sidetone`, ID `devplaceholder.P0LW065B.sidetone`, 1.0 (1), arm64, Apple Development signature, hardened runtime, sandbox + audio-input + user-selected-files entitlements |
| Bundle size | 3.6 MiB (Assets.car 2.5 MiB, executable 1.0 MiB) |
| Launch to first window | 533 ms first run, 270–321 ms after |
| Idle footprint | 40 MB `phys_footprint`, 6 threads, 0.0 % CPU |

### Existing production capabilities

Lock-free C callback with bounded frames, ramps, saturation and NaN handling; private aggregate with verified clock/drift configuration; UID-based persistence; one bounded recovery per session; 12 s startup deadline; watchdog for permission revocation, route change and stalled transport; sleep handling; JSON diagnostics with a startup timeline; menu bar extra. The audio architecture is sound and I kept it.

---

## 2. Findings

| ID | Pri | Finding | Files | Mechanism and evidence | Status |
|---|---|---|---|---|---|
| F1 | P0 → P2 | No Developer ID identity; app was development-signed with `get-task-allow` | build settings, keychain | `security find-identity` lists only "Apple Development: David Pham". Development builds will not pass Gatekeeper on other Macs. | **Resolved for zero-cost distribution**: `release.sh` builds ad hoc with no team, certificate or profile and strips `get-task-allow` (§7.1). Notarized distribution remains a future option, not a blocker. |
| F2 | P0 | Bundle identifier was the template placeholder `devplaceholder.P0LW065B.sidetone` | `project.xcproj` | Derived from `devplaceholder.$(PROJECT_UNIQUE_VALUE).$(PRODUCT_NAME)`; not a reverse-DNS ID you own, and it fixes TCC, preferences and sandbox container identity once shipped. | **Resolved**: owner chose `com.asynthetic.sidetone` (set for Debug and Release). On development Macs microphone permission and saved settings reset once, because macOS keys both to the bundle ID; no users had the old ID. |
| F3 | P0 | Product identity was lowercase `sidetone` (bundle, executable, `CFBundleName`, scheme); no copyright | `project.xcproj` | Info.plist of baseline build | Fixed |
| F4 | P1 | Quit returned `.terminateCancel` and re-sent `terminate` later | `MyApp.swift` | AppKit treats `.terminateCancel` during logout/restart/shutdown as the app refusing, which cancels the whole logout. Mechanism from AppKit's documented contract; I did not log out to reproduce it. | Fixed: `.terminateLater` + background teardown + reply in modal-panel run-loop mode, 2 s deadline |
| F5 | P1 | Output loss, sleep and audio-service restart showed **Failed** | `MonitorModel.swift`, `MonitorConfiguration.swift` | Environment changes were indistinguishable from errors. Redirect safety was already correct: resolution is by UID and recovery requires `expectedOutput == output`. | Fixed: new `Suspended` phase, `RoutePolicy`, status updates when the selection returns; never auto-resumes |
| F6 | P1 | Visible-window metering cost ~9.5 % of a core | `ContentView.swift` | Measured 5.72 s CPU / 60 s while monitoring with the window open vs 0.14 s / 60 s with it closed; `sample` shows SwiftUI AttributeGraph updates on the main thread | Partly fixed: 25 Hz sampling, redraw only on ≥0.5 dB change, and fixed-width meter labels that stop the window's `ScrollView` re-measuring on every update → 11.6 % → 9.3 % under identical conditions (§7.3). The earlier 7.6 % figure was taken under different conditions and is superseded. |
| F7 | P1 | `xcuserdata/…/xcschememanagement.plist` tracked despite `.gitignore`; no shared scheme | repo | `git ls-files` | Untracked (`git rm --cached`, file kept on disk); shared `Sidetone.xcscheme` added |
| F8 | P1 | Diagnostic report lacked app version/build, architecture, last error, format version; types lived in the app target and could not be tested | `Audio/Diagnostics.swift` | Code inspection | Fixed: types moved to `Audio/Core/DiagnosticReport.swift`; fields added; serialization tested |
| F9 | P1 | No reproducible build/verify/release tooling; README build command used `-scheme sidetone` and `/tmp` | README | — | Fixed: `scripts/*.sh`, README updated |
| F10 | P2 | iOS template Info.plist keys (`UISupportedInterfaceOrientations~ipad`, `UIStatusBarStyle` …) and `TARGETED_DEVICE_FAMILY` in a macOS-only target | `project.xcproj` | Baseline Info.plist | Fixed |
| F11 | P2 | No native menu commands or About entry in the menu bar extra; no route to System Settings after mic denial | `MyApp.swift`, `ContentView.swift` | — | Fixed |
| F12 | P2 | Overload listener removal and freeing of `STRealtime` are not separated by a grace period | `HALSession.close` | If HAL delivers `count_overload` concurrently with `AudioObjectRemovePropertyListener`, a late call could touch freed memory. HAL's guarantees here are undocumented; never observed. | Open (documented; low risk) |
| F13 | P2 | Bundle is 3.6 MiB vs README's "<1 MB" goal | `AppIcon.icon` | `Assets.car` 2.5 MiB from the 1254 px layered Icon Composer icon. `ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS=NO` made no difference (measured). | **Improved**: icon rebuilt as vector layers; Assets.car 2.56 MB → 1.09 MB, app 3.6 MiB → 2.2 MiB (§7.2). The remaining ~1 MB is macOS's flattened fallback renders of the icon, which the icon style needs. |
| F14 | P2 | `rt->current` resets to 0 on a timestamp gap or short input block | `Realtime.c` | Deliberate: audio is already discontinuous at that point; the next block fades in over 5 ms. Now covered by a test. | Kept |
| F15 | P2 | Minimum macOS 27.2 | `project.xcproj` | Deployment target; lowering it needs testing on older systems | Kept, documented |

**Audio engine audit results (no defect found):** callback allocation (none), blocking (none; only atomics and `mach_absolute_time`), ARC (no Swift in callback; context is a raw C pointer kept alive by Swift owners), buffer ownership (HAL-owned, never retained), ring buffer (none; HAL aggregate handles clock domain), sample-rate mismatch (aggregate runs at the output's nominal rate; stream formats must all match it or startup fails with a message), drift (HAL drift compensation on input, verified by reading the aggregate composition before start), underrun/overrun (counted; missing frames silent; excess input dropped; blocks >4096 frames silenced), channel mapping (`HALFormat.channel` across multi-buffer layouts; tested), gain smoothing (linear 5 ms ramp, retargets from current value; tested), clipping (double-precision multiply, clamp, counted pre-duplication), teardown order (disarm → listeners → stop → destroy IOProc → overload listener → release → destroy aggregate), UI/callback races (all cross-thread state atomic; layout immutable), observer lifetime (blocks retain state; removal tolerates dead objects), repeated init (fresh state per session; tested 2,000 cycles in-process and 3 live start/stop cycles).

---

## 3. Implementation

| File | Change | Reason |
|---|---|---|
| `sidetone.xcodeproj/project.xcproj` | Target/product `Sidetone`; `PRODUCT_BUNDLE_IDENTIFIER` set to `com.asynthetic.sidetone` (owner decision, F2); `NSHumanReadableCopyright` "© 2026 Asynthetic LLC"; removed iOS keys and device family | F2, F3, F10. Category (`public.app-category.utilities`), icon settings, team and entitlements unchanged. Version later standardized to 1.0.0 (build 1), tag v1.0.0 (§8). |
| `sidetone.xcodeproj/xcshareddata/xcschemes/Sidetone.xcscheme` | New shared scheme | F7 |
| `sidetone.xcodeproj/xcuserdata/…` | Removed from the index only | F7 |
| `sidetone/Audio/Core/DiagnosticReport.swift` (new) | `DiagnosticReport`, `MonitorStats`, `MonitorEvent`, `StartupEvent`, `MicrophoneAuthorization`, `ApplicationInfo`; `format`, `application`, `lastError`; `jsonData()` | F8 |
| `sidetone/Audio/Diagnostics.swift` | Only the `NSSavePanel` export remains | F8 |
| `sidetone/Audio/Core/MonitorConfiguration.swift` | `EnginePhase.suspended`; `HALChange` moved here; `RoutePolicy`; `nonisolated` on policy types | F5, testability |
| `sidetone/MonitorModel.swift` | `finish(outcome:)`; suspend on output loss/sleep/service restart; `RouteUnavailable` → Suspended during recovery; `lastError`; `canToggleMonitoring`; `prepareForTermination()` replaces `shutdown()`; status when the selection returns | F4, F5, F8 |
| `sidetone/MyApp.swift` | Deferred termination with run-loop-mode-safe reply; Monitor menu (⌘↩, ⇧⌘M, ⇧⌘E); About item; removed File › New | F4, F11 |
| `sidetone/ContentView.swift` | Suspended icon/colour; privacy-settings link; meter redraw gating | F5, F6, F11 |
| `sidetone/Audio/HALSession.swift`, `StartupTrace.swift` | Moved type definitions out | F8 |
| `Package.swift` | `SidetoneHardwareTests` target | Tests |
| `Tests/SidetoneTests/LifecycleAndDiagnosticsTests.swift` (new), `RealtimeTests.swift` | 18 new tests | Tests |
| `Tests/SidetoneHardwareTests/DeviceCatalogHardwareTests.swift` (new) | Opt-in read-only device checks | Tests |
| `scripts/{common,build,test,verify,release}.sh` (new) | Build/test/verify/package | F9 |
| `README.md`, `CHANGELOG.md` (new), this report | Docs | §9 |
| `scripts/build.sh`, `verify.sh`, `release.sh` (second pass) | Ad hoc is the default release signing; build re-signs ad hoc without `get-task-allow`; `verify.sh --adhoc`; artifact suffixes `-unnotarized` / `-development` / `-developer-id-unnotarized` | §7.1 |
| `sidetone/AppIcon.icon/icon.json`, `Assets/Waveform.svg`, `Assets/Background.svg` (new); `design/icon-source/` (moved original PNG, original `icon.json`, README) | Vector icon | F13, §7.2 |
| `sidetone/ContentView.swift` (second pass) | `StableText`: meter labels drawn over a hidden fixed-width template; 40 ms meter interval | F6, §7.3 |

**Architectural decisions.**
- Kept the single-IOProc/private-aggregate design; no FIFO, no AVAudioEngine, no new dependencies.
- No automatic resume when a lost device returns. Suspending and requiring Start avoids sudden audio in the user's ears, and Start always begins muted.
- Mute is intentionally **not** persisted: every session starts muted (existing safety behaviour). Gain, devices, channel and buffer persist by UID.
- Termination does not wait for listener removal; process exit releases HAL resources, including the private aggregate.
- Artifact names carry a signing suffix unless Developer ID signed and notarized, so a development ZIP cannot be mistaken for the release.

**Regression risks.** `EnginePhase` gained a case (raw value "Suspended" appears in diagnostics). The termination path is new code (verified by quitting with monitoring active and stopped, not during logout). The diagnostic JSON adds fields; existing keys are unchanged. Renaming the target changes the Swift module name to `Sidetone` and the build products directory names.

**Deliberately avoided.** Changing the version, deployment target, license, icon or entitlements; Universal builds (macOS 27 runs only on Apple silicon as far as I know; x86_64 compatibility was not verified); launch at login, global shortcuts, updates; compression/AGC; rewriting the meters.

---

## 4. Verification

### Build and test

| Check | Result |
|---|---|
| `scripts/test.sh` | **40 tests, 0 failures** (22 original + 18 new); hardware target skipped |
| `scripts/test.sh --hardware` (with `SIDETONE_TEST_INPUT_UID`=EVO4, `SIDETONE_TEST_OUTPUT_UID`=External Headphones) | 2/2 passed. Read-only: no stream opened |
| `scripts/build.sh` (Release) and `--debug` | Succeeded, no warnings; both produce `Sidetone.app`, same bundle ID |
| `scripts/verify.sh` | All checks pass; reports development signature and `get-task-allow` |
| `scripts/release.sh` (first pass) | Produced development and ad hoc ZIPs, since superseded. See §7.4 for the current ad hoc artifact. |

### Application bundle metadata (Release)

`CFBundleName`/`CFBundleDisplayName`/`CFBundleExecutable` Sidetone · `CFBundleIdentifier` com.asynthetic.sidetone · 1.0.0 (1) · `LSApplicationCategoryType` public.app-category.utilities · `NSHumanReadableCopyright` © 2026 Asynthetic LLC · `LSMinimumSystemVersion` 27.2 · `CFBundleIconName` AppIcon (Assets.car + AppIcon.icns compiled from `AppIcon.icon`; no `.appiconset` exists) · arm64 only · hardened runtime · entitlements: app-sandbox, device.audio-input, files.user-selected.read-write (+ get-task-allow from development signing).

Finder/Dock/Spotlight presentation follows from these keys; I saw the menu bar show "Sidetone" with About/Hide/Quit Sidetone and the Monitor menu, but did not inspect Finder or Spotlight visually.

### Measured performance (Release, development-signed, this Mac)

| Metric | Measured | Target | Method |
|---|---|---|---|
| Bundle size | 3.6 MiB (ZIP 2.8 MiB); **2.2 MiB (ZIP 1.38 MB) after §7.2** | <10 MiB | `du` |
| Launch to first window | 633 ms first run after build; 276–282 ms warm (4 runs) | <500 ms | `NSWorkspace.openApplication` → first on-screen window of the PID |
| Idle memory | 36–38 MB `phys_footprint` (RSS ≈ 90 MB, mostly shared frameworks) | — | `footprint`, after 5 s and 65 s |
| Idle CPU | 0.01 s / 60 s ≈ 0.02 % | — | `ps` CPU time delta |
| Active memory (EVO4 → External Headphones, muted) | 40–44 MB | <50 MiB | `footprint` |
| Active CPU, window closed | 0.14 s / 60 s ≈ **0.23 %** | <2 % | CPU time delta |
| Active CPU, window open | Superseded: 11.6 % → 9.3 % under controlled conditions (§7.3) | <2 % | CPU time delta; Time Profiler |
| Threads | 6–8 idle; 6–7 active; 13 after three start/stop cycles, stable | — | `top` |
| Memory after 3 start/stop cycles | 41 MB before and after | — | `footprint` |
| Quit while monitoring | Exited < 0.2 s, no crash report | — | menu Quit |

The active runs started muted, so the callback ran its full DSP path with gain 0; listening was not tested. I could not read the route's buffer size or rate from logs (the unified log redacted them), and I did not export a report from the UI. The catalog showed **EVO4 at 48 kHz and External Headphones at 44.1 kHz** during these runs, so the aggregate ran at the headphones' rate with Core Audio converting the EVO4 input. The README's earlier trials were at 48/48 kHz with 128-frame buffers. A 24-hour run and memory growth over hours were **not** measured.

### Hardware actually exercised

EVO4 input (channel 1) → External Headphones (built-in jack), muted: start, run 60 s × 2, stop, 3 start/stop cycles, quit while running and while stopped. Device catalog read on EVO4, External Headphones, MacBook Pro Microphone/Speakers, iPhone Continuity microphone.

### Remaining unverified behaviour

Audible output quality and latency; device unplug/replug; sleep/wake; microphone denial/revocation; sample-rate changes; audio-service restart; logout/restart with Sidetone running; window reopening from the Dock; light/dark appearance; clean install and upgrade on another Mac; Gatekeeper behaviour of a Developer ID build; 24-hour stability.

---

## 5. Release status

Two readiness levels are tracked separately.

**Engineering readiness: ready for an unnotarized public release once the manual matrix (§6) rows 4–6 are run.** Builds are reproducible from the scripts without credentials, 40 unit tests pass, the bundle identity and entitlements are verified, the artifact has a checksum, and the audio engine audit found no defect.

**Notarized-distribution readiness: not available, by choice.** There is no paid Apple Developer Program membership, so there is no Developer ID certificate and no notarization. Consequences for users:
- Gatekeeper blocks the first open of each downloaded version until the user clicks **Open Anyway** in System Settings › Privacy & Security (README, "Unnotarized releases and Gatekeeper"). Verified only as Apple's documented procedure; I did not test a quarantined download on another Mac.
- Microphone permission is keyed to each build's code hash, so an update may prompt again or show access denied until the stale System Settings entry is toggled or reset (README). This is how TCC treats ad hoc code per Apple's documentation and community reports; I did not reproduce it with two versions.
- The publisher is shown as unknown and there is no revocation path.

Signing status of the current artifact: **ad hoc (`Signature=adhoc`, `TeamIdentifier=not set`), hardened runtime, App Sandbox, not notarized.**

### Remaining blockers

1. Manual verification matrix below, at least rows 4–6 (disconnect, sleep, permission denial) and 9–10 (clean install, upgrade with the Gatekeeper and microphone steps).
2. None for signing. Developer ID and notarization are optional (see Commands).

### Commands

```sh
scripts/test.sh                       # unit tests
scripts/test.sh --hardware            # + read-only device checks
scripts/build.sh                      # Release app, development-signed (this Mac only)
scripts/build.sh --adhoc              # Release app, ad hoc signed
scripts/verify.sh --adhoc APP         # check an ad hoc app

# Distributable release (no credentials):
scripts/release.sh                    # → dist/Sidetone-<v>-macOS-arm64-unnotarized.zip + .sha256
scripts/release.sh --force            # replace an existing artifact of the same version

# Check it
cd dist && shasum -a 256 -c Sidetone-1.0.0-macOS-arm64-unnotarized.zip.sha256

# Optional, with a future paid membership:
xcrun notarytool store-credentials sidetone-notary   # once, interactive
NOTARY_PROFILE=sidetone-notary scripts/release.sh --signing developer-id --notarize
scripts/verify.sh --distribution build/release/export/Sidetone.app
```

The version lives only in the Xcode project (`MARKETING_VERSION` = 1.0.0, `CURRENT_PROJECT_VERSION` = 1; git tag `v1.0.0`); the scripts read it with `xcodebuild -showBuildSettings`. Bump `MARKETING_VERSION` for every published release: `release.sh` refuses to overwrite an existing artifact without `--force`, and users must be able to tell versions apart because each one goes through Gatekeeper again.

### Recommended next steps

1. Run the manual matrix rows 4–6, 9 and 10 (exact steps in §7.5).
2. Run a 24-hour muted soak with periodic report exports.
3. If <2 % CPU with the window open matters, replace the SwiftUI meter bars with a layer-backed or `Canvas` meter (§7.3). Not done here: it is a rewrite of the meter view, not the smallest justified fix.
4. Consider a short grace period before freeing realtime state after overload-listener removal (F12).
5. Review README sections that report earlier verification ("Verification on this Mac") and the agent/review notes before publishing.

---

## 6. Manual verification matrix

Start every row muted, unmute at low gain, export a diagnostic report at the end. Record route rate/buffer from Diagnostics.

| # | Scenario | Steps | Expected | Status |
|---|---|---|---|---|
| 1 | EVO 4 → EVO 4 | Select EVO4 in and out, start, unmute | Duplex device (no aggregate), clean audio, counters advance | Not run in this pass (README reports an earlier pass) |
| 2 | EVO 4 → Mac headphones | EVO4 ch 1 → External Headphones | Private aggregate, headphones clock, drift correction on | **Partly verified**: started/stopped muted ×5, quit while running; not listened to. Rates were 48 kHz/44.1 kHz |
| 3 | Built-in mic → headphones | MacBook Pro Microphone → External Headphones | Aggregate route; speakers not selectable | Not run |
| 4 | Disconnect/reconnect | Unplug headphones while running; replug; unplug EVO4 while running; replug | **Suspended**, never plays through speakers or another device; status says devices are available again; Start works | Not run |
| 5 | Sleep and wake | Sleep while running; wake | Suspended for sleep; Start enabled after wake; no restart loop | Not run |
| 6 | Mic permission denial | Deny in prompt or `tccutil reset Microphone com.asynthetic.sidetone`, then deny | Failed with message; "Open Microphone Privacy Settings…" link opens the pane; revoking while running stops within ~2 s | Not run |
| 7 | Repeated device switching | Stop, switch input/output/channel/buffer 10×, start each time | Each start succeeds; restarts counter 0; no growth in memory | Partly: 3 start/stop cycles on one route, memory stable |
| 8 | Continuous monitoring | 24 h muted (or low gain), export reports at 0/1/8/24 h | No suspension, overloads/timestamp gaps near zero, flat memory | Not run |
| 9 | Clean installation | Fresh user/Mac: download the ad hoc ZIP, verify checksum, unzip, move to /Applications, open | Gatekeeper blocks; **Open Anyway** in Privacy & Security allows it; mic prompt shows the usage string; defaults −24 dB, muted | Not run |
| 10 | Upgrade | Build 1.0.1 ad hoc, install over 1.0.0 with settings saved and mic allowed | Settings kept (bundle ID); Gatekeeper asks again; mic may re-prompt or show denied until the entry is toggled | Not run |

---

## 7. Zero-cost distribution and final optimization (second pass)

### 7.1 Ad hoc release without credentials

- `scripts/release.sh` defaults to `--signing adhoc`. `build.sh --adhoc` passes `CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=`. It then re-signs the app ad hoc with hardened runtime and the project's entitlements minus `com.apple.security.get-task-allow`, which Xcode adds to every non-distribution signature. `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO` was tried first and rejected: in this Xcode it dropped the sandbox and audio-input entitlements too (verified).
- `verify.sh --adhoc` fails unless the signature is ad hoc, has no Authority and no TeamIdentifier, embeds no provisioning profile and has no `get-task-allow`.
- Artifact names say what they are: `-unnotarized` (ad hoc), `-development` (this Mac only), `-developer-id-unnotarized`, and no suffix only for a notarized and stapled Developer ID build. The Developer ID path is unchanged and optional.
- `DEVELOPMENT_TEAM` stays in the project for local development builds; the ad hoc build overrides it on the command line and does not modify the project.

### 7.2 Icon size

**Where the size came from (measured with `assetutil --info`).** The old `Assets.car` (2,557,965 bytes) held two identical 1024 px flattened renders of the icon at 818,097 bytes each, a 512@2x render (221,054), a 256@2x render (59,968) and the 1254 px layer bitmap (608,984). The source layer was a 1254×1254 PNG of the waveform on a slightly noisy navy background, which compresses poorly and propagates into every render.

**Change.** The waveform is now `Waveform.svg`: seven rounded bars (52 px wide, fully rounded ends, `#007FFE`) on the original 1254 canvas, with positions and heights measured from the original bitmap. The background is a separate solid `Background.svg` (`#151F2F`). Group settings (neutral shadow 0.5, translucency 0.3, automatic gradient fill) are kept, and the waveform layer has glass off, matching the original's look. The original PNG and `icon.json` are preserved in `design/icon-source/`.

| | Before | After |
|---|---|---|
| `Assets.car` | 2,557,965 B | 1,088,104 B |
| `AppIcon.icns` | 65,401 B | 28,647 B |
| App bundle | 3.6 MiB | 2.2 MiB |
| Release ZIP | 2.9 MB | 1.38 MB |

Fidelity: the compiled 256 px icon differs from the original by a mean of 0.32/255 per channel, with no pixel off by more than 24/255 (anti-aliased bar edges). The remaining ~1 MB is the two flattened 1024 px fallback renders that `actool` emits for the Liquid Glass style; removing them would mean dropping the layered icon, which the request ruled out. Light, dark and tinted appearances still come from the same layered `.icon`, but I compared only the default rendering pixel by pixel. I did not visually check the dark, clear or tinted variants in Finder or the Dock.

### 7.3 Meter CPU

**Conditions (identical for before and after).** Release build of each tree. Route: EVO4 channel 1 → External Headphones, Auto buffer, playback muted, mic noise floor around −74 dBFS. The window was visible and not covered by other windows. CPU is the process's CPU-time delta over 60 s from `ps`. Profiles: `xctrace` Time Profiler, 20 s, main-thread inclusive sample counts. Each figure is a single run, so run-to-run variance was not measured.

**Diagnosis.** In the before profile, 852 of 2,368 samples (36 %) were in `ScrollViewLayoutComputer.Engine.sizeThatFits` under `_FlexFrameLayout`/`_PaddingLayout`. Each meter update changed the width of a text label ("−74.5 dBFS"), and conditional labels ("Full scale", "Clipping", headroom) appeared and disappeared. Both invalidated the size of the whole scrolling content, so SwiftUI re-measured the window on every tick.

**Fix (the smallest justified change).** `StableText` draws each live label over a hidden, fixed-width template ("−188.8 dBFS", "Headroom 188.8 dB"…), so a value change never changes layout. Conditional labels are always present and empty when inactive. The meter interval is 40 ms (25 Hz, within the requested 20–30 Hz). Updates are still skipped when no level moves by 0.5 dB or more. The audio engine is unchanged.

| Window | Before | After |
|---|---|---|
| Visible, monitoring | 6.99 s / 60 s = **11.6 %** of one core | 5.60 s / 60 s = **9.3 %** |
| Closed (menu bar only), monitoring | 0.13 s / 60 s = 0.22 % | 0.13 s / 60 s = 0.22 % |
| `ScrollView` re-measure samples | 852 | 0 |

After the fix, the remaining main-thread time is ordinary per-frame work: Core Animation commit (787 samples), the hosting view's layout and render pass (457), and text resolution (~150). The meters stop when the window is closed, minimized or fully covered (`occlusionState`). I measured closed directly. Minimized was not measured separately; it uses the same occlusion signal, and an accidental run with the window fully covered showed 0.18 %. With the window open the use is still above the 2 % target. Getting under it would need a non-SwiftUI meter (layer-backed bars), which is a rewrite I did not do.

**Peaks.** The meter shows the RMS and peak of the most recent audio block at each 40 ms tick. It does not hold the peak between ticks, so a transient shorter than the interval can be missed. This is unchanged behaviour. A peak-hold would need a change to the realtime snapshot, so I left it as a possible follow-up.

Launch time of the ad hoc release build: 277–309 ms to the first window over three warm launches. The very first launch of the freshly unzipped copy took 3.5 s, a one-time cost while macOS assesses a new binary.

### 7.4 Verification of this pass

| Check | Result |
|---|---|
| `scripts/release.sh --force` (tests + ad hoc Release build + verify + package) | Passed. **40 tests, 0 failures**; hardware target skipped (no env vars) |
| Debug build (`xcodebuild -configuration Debug`) | Succeeded, no warnings from project code |
| Artifact | `dist/Sidetone-1.0.0-macOS-arm64-unnotarized.zip`, 1,379,306 B, SHA-256 `ba0e8e1c4e656a31d6924bb48a6801c85f33274f32e48bbf31705f39ad1a59de`; `shasum -a 256 -c` → OK (rebuilt after §8) |
| Unzipped app | `codesign --verify --deep --strict`: valid, satisfies its Designated Requirement. `Identifier=com.asynthetic.sidetone`, `Signature=adhoc`, `TeamIdentifier=not set`, flags `adhoc,runtime`. Entitlements: app-sandbox, device.audio-input, files.user-selected.read-write. arm64. 2.2 MiB. `verify.sh --adhoc`: all checks passed |
| Info.plist | `CFBundleIdentifier` com.asynthetic.sidetone, `CFBundleShortVersionString` 1.0.0, `CFBundleVersion` 1 |
| `spctl -a -vv` | **rejected**, as expected for an unnotarized ad hoc app. Users go through Open Anyway |

Not done in this pass: a quarantined download on another Mac, an upgrade between two ad hoc versions, listening tests, hot-plug, sleep/wake, permission denial and a 24-hour soak.

Older artifacts are still in `dist/` (git-ignored): `Sidetone-1.0-macOS-arm64-unnotarized.zip`, `-adhoc.zip`, `-development.zip` (all version 1.0) and `Sidetone-v0.1.0-macOS-arm64.zip`. Do not publish them.

### 7.5 Manual hardware tests: exact steps

Use the ad hoc artifact installed in `/Applications`. Open **Diagnostics** (expanded) and export a report (⇧⌘E) at the end of each test. Name it after the test number.

1. **Row 4, disconnect and reconnect the output.** Select EVO4 ch 1 → External Headphones, Start, unmute at −40 dB, speak. Pull the headphone plug. *Expect:* status **Suspended** within about 2 s; nothing from the built-in speakers. Replug. *Expect:* the message "The selected devices are available. Start monitoring to resume."; still not playing. Press Start. *Expect:* runs, muted.
2. **Row 4, disconnect the input.** While running, unplug the EVO4's USB cable. *Expect:* Suspended or Failed with a message; no audio. Replug, wait 5 s, reselect EVO4 if its UID changed, then Start.
3. **Row 5, sleep and wake.** While running, use Apple menu › Sleep for 30 s, then wake. *Expect:* Suspended, Start enabled, no automatic restart. Export the report; `restartAttempts` should not climb.
4. **Row 6, permission denial.** Quit Sidetone. Run `tccutil reset Microphone com.asynthetic.sidetone`. Open the app and Start; click **Don't Allow**. *Expect:* Failed with a message and an "Open Microphone Privacy Settings…" button that opens the Microphone pane. Turn Sidetone on there, return and Start. Then, while it is running, turn it off in System Settings. *Expect:* monitoring stops within about 2 s.
5. **Row 9, clean install with Gatekeeper.** On another Mac or a new user account: download the ZIP and `.sha256` through a browser (so they get quarantined), then run `shasum -a 256 -c …sha256`. Unzip, move the app to /Applications and open it. *Expect:* a "cannot verify" dialog; click **Done**. In System Settings › Privacy & Security click **Open Anyway**, authenticate, then **Open**. *Expect:* the app opens; the first Start shows the microphone prompt with the usage string; gain −24 dB; muted.
6. **Row 10, upgrade.** Set `MARKETING_VERSION` to 1.0.1 locally and run `scripts/release.sh`, without publishing. Install it over 1.0.0 that has saved settings and microphone access. *Expect:* devices, channel, gain and buffer kept; Gatekeeper asks again if the build is quarantined; the microphone may prompt again or show denied. If it shows denied, toggle Sidetone in Privacy & Security › Microphone and record which of these happened. Revert the version afterwards.
7. **Rows 1 and 3, other routes.** EVO4 → EVO4, and MacBook Pro Microphone → External Headphones: Start, unmute at low gain, listen for 2 min, then Stop.
8. **Row 8, soak.** Run the route from step 1 muted (or at low gain) for 24 h. Export reports at 0, 1, 8 and 24 h, and run `footprint $(pgrep -x Sidetone)` at the same times.

Hardware tests in this pass: only the muted EVO4 → External Headphones runs used for the CPU measurements. None of the steps above was run.

---

## 8. Version numbering

| Item | Value |
|---|---|
| Git tag | `v1.0.0` (not created by any script) |
| Marketing version (`MARKETING_VERSION` → `CFBundleShortVersionString`) | `1.0.0` |
| Build number (`CURRENT_PROJECT_VERSION` → `CFBundleVersion`) | `1` |
| Application | `Sidetone.app` |
| Release archive | `Sidetone-1.0.0-macOS-arm64-unnotarized.zip` + `.sha256` |

The Xcode project is the only place the version is set. `scripts/common.sh` refuses a marketing version that is not MAJOR.MINOR.PATCH or a build number that is not an integer, so a two-part version can no longer produce a mismatched archive name. Mentions of `1.0` in §1 describe the baseline build as it was.
