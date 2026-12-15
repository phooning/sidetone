# Sidetone

Sidetone is a high-performance native macOS microphone monitor. My goal is to make this the most lightweight (<1 MB) alternative to playing back your own voice from hardware inputs and outputs to your MacOS system. Perfect for relying on a fast monitoring solution without having to open a DAW, Discord, or other software or hardware alternatives.

- Agent: OpenAI 6.2 Sol High
- Architectural review passes: 5
- Implementation passes: 5
- Built with manual testing and application oversight constraints.

---

Select your output device to monitor the interface’s microphone signal through the Mac’s wired headphone jack or other output devices. Sidetone keeps macOS’s default audio devices, microphone preamp gain, and phantom power settings intact.

<img width="649" height="662" alt="Screenshot 2026-12-12 at 14 48 26" src="https://github.com/user-attachments/assets/69d725f0-87c9-4510-ada8-d387d65ef3a6" />

## Requirements, installation and privacy

- macOS 27.2 or later on Apple silicon (arm64). The build is arm64-only.
- Install by unzipping the release archive and moving `Sidetone.app` to `/Applications`. An upgrade replaces the app in place. Settings (devices by hardware UID, channel, gain, buffer) are stored in the app's sandbox preferences and survive upgrades.
- Sidetone asks for microphone access on the first start. It never records, stores or transmits audio, and it has no network access, telemetry or update checks. Diagnostic reports are written only where you save them.
- Check the download before opening it: put the `.zip` and its `.sha256` file in one folder and run `shasum -a 256 -c Sidetone-<version>-macOS-arm64-unnotarized.zip.sha256` there. It must print `OK`.

### Unnotarized releases and Gatekeeper

Releases are currently **ad hoc signed and not notarized** (file name ends in `-unnotarized`), because Sidetone is distributed without a paid Apple Developer Program membership. The app still has the hardened runtime and App Sandbox, but macOS cannot check who made it, so Gatekeeper blocks the first open of a downloaded copy. To allow it, use Apple's supported per-app procedure ([Apple Support: open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac)):

1. Open `Sidetone.app` from `/Applications`. macOS says it cannot verify the app; click **Done** (do not move it to the Bin).
2. Open **System Settings → Privacy & Security**, scroll to **Security**, and click **Open Anyway** next to the message about Sidetone. This button appears for about an hour after the blocked attempt.
3. Authenticate, then click **Open** in the confirmation that follows.

macOS remembers this decision for that copy of the app. A new version replaces the app and asks again. There is no need to turn Gatekeeper off or to remove quarantine attributes with `xattr`, and neither is recommended.

**Microphone permission and updates.** macOS keys the microphone permission of an ad hoc–signed app to the exact build (its code hash), not to a developer certificate. After installing a new version, macOS may therefore ask for microphone access again, or Sidetone may show access as denied while **System Settings → Privacy & Security → Microphone** still lists an old Sidetone entry as enabled. If that happens, turn the Sidetone entry off and on, or remove it with the **−** button and start monitoring again to get a fresh prompt. As a last resort, `tccutil reset Microphone com.asynthetic.sidetone` clears Sidetone's microphone decision (only Sidetone's). Saved settings are unaffected because they follow the bundle identifier. A future Developer ID–signed build keeps one stable identity across updates.

## Build and test

The Xcode project (`sidetone.xcodeproj`, scheme **Sidetone**) is the single source of the app name, version, build number, bundle identifier and signing team. The scripts read those values from it.

```sh
scripts/test.sh                 # deterministic unit tests (no hardware, no permission)
scripts/test.sh --hardware      # also read-only checks of attached audio devices
scripts/build.sh                # Release, arm64, the project's own development signing (this Mac only)
scripts/build.sh --adhoc        # same, ad hoc signed: no Apple account, certificate or profile
scripts/verify.sh [--adhoc] APP # metadata, icon, architecture, entitlements, signature
scripts/release.sh              # tests + ad hoc build + verify → dist/Sidetone-<v>-macOS-arm64-unnotarized.zip + .sha256
```

`scripts/release.sh` needs no credentials: it signs ad hoc, removes the debugging entitlement and checks that no team, certificate or provisioning profile is embedded. With a paid membership later, `scripts/release.sh --signing developer-id --notarize` archives, exports with a Developer ID Application certificate, notarizes with `NOTARY_PROFILE` (a `notarytool` keychain profile), staples and verifies; that artifact has no suffix. `--signing development` produces a `-development` archive for this Mac only. See `docs/production-readiness.md` for the release checklist and the manual verification matrix.

## Monitoring

1. Plug the headphones directly into the Mac. Select your input channel, whether it's a phantom powered or the native MacBook microphone, choose the mono channel wired to the microphone, and select your output channel.
2. Start monitoring and grant macOS microphone access when prompted. Every session starts muted. Use the input meter to confirm the channel carrying the mic signal, then unmute. The gain defaults to −24 dB on first use.
3. Close the window to keep monitoring from the menu bar. The menu can reopen the window, mute, stop, and export diagnostics.
4. Use **Auto** for a 128-frame request on a private aggregate where supported. Choose a larger buffer if overloads or gaps persist. An explicit change to a physical device’s buffer size may also affect other apps using that device. Recheck the actual size in Diagnostics.

When the selected output disappears or changes, monitoring is **suspended**: it never moves to another output. Reconnect the device or choose another output, then start again. Sleep and audio-service restarts also suspend monitoring. Sidetone requires an explicitly selected output and leaves the built-in speaker endpoint out of the selector. A headphone removal or a change to the active output route disarms the callback and requires an explicit restart. External devices can feed speakers if selected. Input/format changes may rebuild the same route once per session if the selected output and source remain stable. Sleep and audio-service resets end the session and require a fresh start. If a USB reconnect takes longer than the retry, reselect the device if needed and start again. A driver may publish a different UID after a port change and require reselection.

If the meter stays quiet, stop monitoring, try another input channel, and verify the physical input and phantom power on the interface. Check **System Settings → Privacy & Security → Microphone** if permission is denied. If you hear distortion, export a report before stopping and note its onset time. Input clips, invalid samples, timestamp gaps, and overloads can help correlate the symptom with the capture or transport stage. Clean counters alone cannot establish which hardware or driver component caused audible distortion.

### Monitor gain and clipping

Set the preamp for the capture level you want in Discord and other recording apps. Use Sidetone’s **Monitor gain** to adjust your own monitoring volume from −60 dB to +24 dB. At 0 dB, samples pass at unity gain. The setting is saved, defaults to −24 dB on first launch, and takes effect when you unmute. Sidetone applies this gain only to its playback samples and leaves the  preamp, phantom power, macOS input level, and system output volume alone.

**Mic input** shows the selected channel before gain. Its clip count tracks samples at or beyond digital full scale. **Monitor output** shows Sidetone’s own signal after the gain ramp and final saturation. Its clip count tracks frames whose amplified samples would exceed full scale, counted once before duplication to stereo. The **Clipping** indicator highlights recent output clips. Lower **Monitor gain** if that indicator appears with a clean mic input. Samples within range retain linear gain, and only samples outside it saturate at ±1.

The bars show RMS and the markers show peak. Monitor headroom is the distance from the latest output peak to 0 dBFS. Silence shows infinite headroom, and a full-scale output shows 0 dB. These meters describe Sidetone’s digital signal. macOS’s audio mix, output volume, and headphone loudness are outside their measurement.

## Audio path and clock

Sidetone uses one Core Audio HAL device IOProc. With two distinct endpoints, it creates a private aggregate, makes the selected output the clock source and enables native drift correction on the input subdevice. Equal nominal rates describe the format and give no assurance of a shared hardware clock. The app verifies the aggregate’s subdevice order, clock configuration, stream layout and virtual PCM format before opening it. A single duplex device uses its own HAL callback without an aggregate. The route follows the output’s configured nominal rate, using 48 kHz when the output already runs at 48 kHz. HAL can resample an input that reports a different rate. Check the two nominal rates in Audio MIDI Setup if a device rejects the combination.

One AUHAL can address a duplex device. Two independent AUHALs would have separate I/O cycles and need an application transport between them. AVAudioEngine’s normal macOS I/O endpoints follow system defaults, and its graph adds no benefit to this direct monitor. The aggregate supplies clock synchronization and both buffer lists directly. Sidetone maps one selected input to the first two channels belonging to the chosen output, leaving other HAL output channels silent. References for these choices are Apple’s [aggregate synchronization guidance](https://support.apple.com/en-mide/guide/audio-midi-setup/ams094c7edb4/mac), [AUHAL technical note](https://developer.apple.com/library/archive/technotes/tn2091/), [AVAudioIONode documentation](https://developer.apple.com/documentation/avfaudio/avaudioionode), and [HAL IOProc documentation](https://developer.apple.com/documentation/coreaudio/audiodeviceioproc).

The audio callback is C called directly by HAL and the rest of the app is Swift. This keeps allocation, locking, logging, and Swift/Objective-C runtime calls out of the application-owned real-time path. Callback state is allocated before start and uses lock-free atomics for controls and counters. The callback renders at most 4,096 frames per cycle, uses HAL-owned buffers, and applies 5 ms gain ramps in normal operation. A short input leaves the unavailable output frames silent. Excess input is dropped and oversized blocks are silenced. There is no app FIFO, so queue occupancy is inapplicable. A direct C overload listener counts notifications even when HAL delivers them from its I/O context. These guarantees cover Sidetone’s callback and listener. Core Audio’s own resampling, buffering, and driver behavior are outside the application’s control.

HAL device discovery, setup, and teardown run off the UI thread. After authorization, a 12-second startup deadline reports the pending operation and cancels the attempt. Sidetone stays muted and holds the route until the synchronous call returns and cleanup can finish. Running requires two snapshots showing advancing callback, input-frame, and output-frame counts. Live routes use explicit alive, topology, output source, stream, rate and buffer notifications. The monitor also checks permission, route safety and callback progress every two seconds while running. A disarm silences work still in the callback. Audio already submitted to a driver cannot be recalled.

## Diagnostics

The front-window meters sample at 25 Hz (every 40 ms) and redraw only when a level changes by at least 0.5 dB. Expanded diagnostics refresh about once a second while visible. Both stop when the window is closed, minimized or fully covered; monitoring itself continues. The JSON report includes device UIDs, nominal and HAL-reported actual rates where available, frame sizes, capability ranges, safety offsets, device/stream latency, clipped and invalid sample counts, callbacks and frames, buffer mismatches, timestamp gaps, overload notifications, reconnections, restart attempts, active duration, and up to 128 recent timestamped events. The existing `rmsDBFS` and `peakDBFS` fields describe mic input. Separate output RMS, peak, and headroom fields describe the playback signal. Silence omits the dBFS and headroom values.

The report includes microphone authorization and a startup timeline with wall-clock and elapsed times. The callback writes first-invocation, first nonempty input and output, and first nonzero input times into preallocated atomic state. The **Startup** log also identifies blocking HAL operations, including object IDs and selectors for listener setup. Other Console categories are **Devices**, **Engine**, **Recovery**, and **Diagnostics**. Reports contain local configuration and counters. Sidetone never stores microphone audio or sends reports over the network.

The latency figure is an estimate from the difference between HAL input and output host timestamps within a callback. An acoustic or electrical loopback is needed to measure end-to-end latency. The app can verify the configured drift correction and expose HAL-reported rates. HAL provides no correction amount or application-visible resampler occupancy through this path.

## Verification on this Mac - Using EVO4

| Item | Result |
| --- | --- |
| Release build | Xcode 27.2 on macOS 27.2.1, arm64. Automatic signing and a local ad hoc build both succeeded. |
| Automated tests | 22 deterministic tests cover startup progress, callback milestones, positive gain and ramps, both clipping counters, saturated output, persistence, channel mapping, format rejection, buffer bounds, invalid samples, timestamp gaps, mute, disarm, and bounded recovery. Clock mismatch compensation is handled by HAL. |
| EVO4/Phantom input | HAL exposed four channels in one buffer, 44.1/48/88.2/96 kHz nominal rates, a 15–4096 frame range, and a 14-frame capture safety offset plus 14 frames of device latency. |
| External Headphones | HAL exposed two channels in one buffer, the same nominal rate choices and frame range, a 48-frame output safety offset, 58 frames of device latency and 24 frames of stream latency. The headphone endpoint used a different device UID than the MacBook Pro speakers. |
| Private aggregate | Verified 48 kHz, a negotiated 128-frame buffer, the headphones as the main device, and EVO4 input drift correction enabled. The input buffer had four channels and the output buffers exposed two headphone channels followed by four EVO4 channels. |
| Idle app | Two process snapshots showed 0.0% CPU with RSS between 19.7 and 32.7 MiB. The higher snapshot exceeded the provisional 30 MiB target. The samples show point-in-time RSS. |
| Synthetic DSP timing | Before startup markers and separate output metering were added, the optimized C callback averaged 0.115 µs over 750,000 synthetic 128-frame blocks in a tight loop. This covers the application callback only. |

### Phase II live transport

The Release app passed strict signature verification with the original Apple Development identity and hardened runtime. The bundle declared `NSMicrophoneUsageDescription` and the App Sandbox audio-input entitlement. The signed app's interactive macOS permission request returned **Authorized**. The earlier shell probe reported **Undetermined**. [Apple’s macOS microphone authorization flow](https://developer.apple.com/documentation/bundleresources/requesting-authorization-for-media-capture-on-macos)

The archived stack sample from the earlier bring-up shows `AudioObjectHasProperty` waiting in Core Audio IPC during listener setup, before `AudioDeviceStart`. The sampled binary’s callsite identifies `kAudioDeviceProcessorOverload` (`'over'`). The later 90-second retry recorded only that the aggregate had been prepared and produced no stack sample for that specific invocation. Phase II uses direct C overload-listener registration, which returned successfully in all signed trials.

Each route was exercised in a separate signed app instance. Each row reports two short runs with selected channel 1 and playback muted at start. The time is elapsed from the start request to arming after frame progress was confirmed. Counters are totals after stop.

| Route | Buffer and 48 kHz virtual PCM layout | Time to arm | Callbacks per run | Input and output frames per direction |
| --- | --- | ---: | ---: | ---: |
| EVO4 duplex | 512 frames, 32-bit float, 4 in / 4 out | 138 / 128 ms | 202 / 205 | 103,424 / 104,960 |
| MacBook Pro Microphone → External Headphones | 128 frames, 32-bit float, 1 in / 2 out | 190 / 143 ms | 849 / 856 | 108,672 / 109,568 |
| EVO4 → External Headphones, private aggregate | 128 frames, 32-bit float, 4 in / 2 headphone out + 4 unused EVO4 out | 213 / 184 ms | 851 / 842 | 108,928 / 107,776 |

All six runs showed nonzero input and advancing frame counts in both directions. `AudioDeviceStart` returned `noErr` on each run, with zero buffer mismatches, timestamp gaps, layout faults, and overload notifications. The wired-headphone trials exercised unmute and mute at −60 dB. The primary route also passed an additional pair of start/stop cycles and the final test app exited normally. The macOS input/output defaults were identical before and after each experiment, and the configured output stayed pinned during capture. The private aggregate passed, so the conditional Audio MIDI Setup experiment was unnecessary.

A test-only 14-second stall before the HAL start call let the app publish its timeout at 12.01 seconds, with the pending stage in the report and zero callbacks. The canceled route released its resources when the worker resumed, and Start became available again.

For the primary route, the first callback and nonzero input arrived about 155–178 ms after the start request in the final pair. HAL's timestamp-based latency estimate was about 6.83 ms in the earlier pair. Physical listening, acoustic latency, hot-plug behavior, and sustained stability remain unverified.

### Phase III gain verification

The user reported about an hour of clear monitoring on the EVO4-to-External Headphones route before the gain extension. After the extension, two signed-app runs kept +24 dB configured and playback muted throughout. At 48 kHz and 128 frames, the runs completed 1,188 and 1,163 callbacks, with 152,064 and 148,864 frames in each direction, respectively. Both detected nonzero mic input, measured silent monitor output, and reported zero monitor clips, underruns, overruns, or timestamp gaps. Listening quality at elevated gain remains unverified.

### Supervised 60-minute soak

1. Run the signed Release app. Choose **EVO4**, **Channel 1** if the XLR microphone is wired to that preamp, **External Headphones**, and **Auto**. Start muted and confirm that input level responds to your voice and Diagnostics reports 48 kHz, 128 frames, and advancing input/output counters.
2. Put on the wired headphones. Unmute at low gain and listen periodically. Keep this route and buffer size fixed for the first run.
3. Export a baseline report after startup, then at 15, 30, and 60 minutes. If you hear clicks, fuzz, or an apparent gain change, note the wall-clock time and export a report before stopping. Compare the startup timeline, restart count, frame totals, overloads, and timestamp gaps with the symptom time.
4. At 60 minutes, export the final report and stop monitoring. Record any audible discontinuities, route changes, and how long the app ran before the first symptom.
