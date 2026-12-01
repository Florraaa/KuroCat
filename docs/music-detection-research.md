# Music / media playback detection: research notes (2026-12)

Research for the headphones auto-equip feature (`autoHeadphonesOnMusic`). Baseline is v1.7.1:

- macOS `Sources/AppDelegate.swift`: bundle-ID allowlist, Core Audio process objects (`kAudioProcessPropertyIsRunningOutput`), and DistributedNotificationCenter for Apple Music and Spotify.
- Windows `windows/src/main.cpp` `isTrustedMusicAppPlaying`: WASAPI per-session peak, for allowlisted exes only (`shared/MusicPlayers.hpp`).
- Linux `linux/src/main.cpp` `isMprisMusicPlaying`: MPRIS `PlaybackStatus` for allowlisted players.

Goals: trigger for music apps **and** browsers (YouTube/Bilibili), do not trigger for an idle DAW that keeps its audio engine open, ignore KuroCat's own sounds, and avoid permission prompts where possible.

Tags: **[verified]** = checked against a header, official doc or source file. **[community]** = third-party reports. **[unverified]** = not confirmed; test on a device before relying on it.

---

## 0. Summary tables

### macOS

| Signal | Permission | Browsers? | Excludes silent DAW? | Risk |
| --- | --- | --- | --- | --- |
| `kAudioProcessPropertyIsRunningOutput` (current) | none | yes, if allowlisted (but see helper-process note in 2.4) | **no**: "stream open", not audible | none |
| Now Playing via private MediaRemote, called directly | none, but **returns nothing** since 15.4 | — | — | dead |
| Now Playing via `/usr/bin/perl` + `ungive/mediaremote-adapter` | none | yes (Safari/Chrome register) | probably (DAWs not expected to register) [unverified] | private API; Apple may close the route silently |
| Core Audio process tap + IOProc peak | **System Audio Recording** (TCC prompt, `NSAudioCaptureUsageDescription`), purple indicator while recording | yes | **yes** (true audibility) | prompt, recording indicator, CPU/power while running |
| DistributedNotificationCenter (Music/Spotify) | none | no | yes | only 2 apps |

### Windows

| Signal | Permission | Browsers? | Excludes silent DAW? | Risk |
| --- | --- | --- | --- | --- |
| WASAPI session `IAudioMeterInformation` peak (current, allowlist only) | none | **yes, if browser exes are allowlisted** | yes (peak 0 when silent; ASIO DAWs never create a session) | meetings and notifications in a browser also count |
| SMTC `GlobalSystemMediaTransportControlsSessionManager` | none for unpackaged apps (`globalMediaControl` is general-use) | yes (Chrome/Edge/Firefox via Media Session) | yes (DAWs are not expected to register) [unverified] | needs WinRT; mingw-w64 has no `windows.media.control.h` |

### Linux

| Signal | Permission | Browsers? | Excludes silent DAW? | Risk |
| --- | --- | --- | --- | --- |
| MPRIS `PlaybackStatus` (current, allowlist only) | none | **yes** (Chromium and Firefox implement MPRIS) | yes | "Playing" even when the tab is muted; snap Chromium can be blocked by AppArmor |
| PulseAudio/pipewire-pulse per-sink-input peak monitor | none (same socket any audio app uses) | yes | yes | new runtime dependency on `libpulse.so.0` (can be `dlopen`ed) |

---

## 1. macOS Now Playing / MediaRemote

- **Blocked since 15.4 [community].** Since macOS 15.4, `MRMediaRemoteGetNowPlayingInfo` returns no data to ordinary third-party processes. The symbols still exist. The check is reported to run on the daemon side (`mediaremoted`) and to admit only Apple-identified clients. Apple has published no statement.
  Sources: https://github.com/ungive/mediaremote-adapter (README), https://forum.keyboardmaestro.com/t/beware-upgrading-to-macos-15-4-if-you-need-now-playing-data/40285, https://docs.rs/crate/media-remote/0.3.7/source/README.md
- **macOS 26 / 27 [community].** The block is still in place. The perl route still works:
  - Reads work on macOS 27.0 (26A5425a). Per-app reads work too: `MRMediaRemoteGetNowPlayingClients` plus `MRMediaRemoteGetNowPlayingInfoForPlayer`. `MRMediaRemoteGetPlaybackStateForPlayer` crashed, so derive "playing" from the playback rate. Source: https://github.com/ungive/mediaremote-adapter/issues/41
  - Another project reports `get` working on macOS 27.2.1 in about 0.14 s: https://github.com/getroundhouse/roundhouse/issues/1628
- **`ungive/mediaremote-adapter` [verified via GitHub API, 2026-12-01]:**
  - Status: active. Last push 2026-11-27, not archived, 6 open issues. A `get --bundle-id` option was added in 2026-09 (issue #42).
  - License: **BSD-3-Clause**.
  - Mechanism: Apple-signed `/usr/bin/perl` (identified as `com.apple.perl`) loads a bundled `MediaRemoteAdapter.framework` and prints JSON to stdout. Bundle the framework but do not link it.
  - Invocation: `/usr/bin/perl /abs/mediaremote-adapter.pl /abs/MediaRemoteAdapter.framework stream|get|test`.
  - `stream` diffs and debounces updates. `test` exits 0 if the route still works.
  - The README warns that future macOS updates may break it. Others expect any break to fail silently rather than prompt: https://github.com/DaceExMachina/lantern/pull/231
  - Our app is not sandboxed: no `app-sandbox` entitlement in `Resources/` or `build.sh`. Spawning perl is therefore possible.
- **Public API: none.** The SDK at `MacOSX27.2.sdk` documents `MediaPlayer.framework/Headers/MPNowPlayingInfoCenter.h` as: *"The default center holds now playing info about the current application."* It is publish-only. No header in the 27.2 SDK exposes another app's Now Playing state. (Checked with `grep -rli nowplaying` across SDK framework headers.)
- **Browsers register with Now Playing:**
  - Safari: Safari 15 added the MediaSession API (https://developer.apple.com/documentation/safari-release-notes/safari-15-release-notes). Safari appearing in Control Center Now Playing is widely observed but not stated in an Apple doc [unverified wording].
  - Chrome: the media element title feeds the macOS Now Playing widget, and media under 5 s does not produce a session: https://web.dev/articles/media-session
  - Firefox: registers, with partial metadata: https://bugzilla.mozilla.org/show_bug.cgi?id=1922220, https://support.mozilla.org/kb/control-audio-or-video-playback-your-headset-or-keyboard
- **GarageBand / Logic Pro: [unverified].** No primary source found on whether they publish `MPNowPlayingInfoCenter` state. Test with `mediaremote-adapter stream` while Logic is open, playing and idle.

## 2. macOS Core Audio process taps

All from `$(xcrun --show-sdk-path)/System/Library/Frameworks/CoreAudio.framework/Headers/` unless noted.

### 2.1 API and availability [verified]

- `AudioHardwareCreateProcessTap` / `AudioHardwareDestroyProcessTap` are `API_AVAILABLE(macos(14.2))` (`AudioHardwareTapping.h`).
- `CATapDescription` is per-process (`CATapDescription.h`):
  - Include a list of processes: `initStereoMixdownOfProcesses:` / `initMonoMixdownOfProcesses:`.
  - Tap everything except a list: `initStereoGlobalTapButExcludeProcesses:` / `initMonoGlobalTapButExcludeProcesses:`.
  - Per-device stream variants also exist.
  - `processes` holds process **AudioObjectIDs**. Get one from a pid with `kAudioHardwarePropertyTranslatePIDToProcessObject` (`'id2p'`, `AudioHardware.h`).
  - `bundleIDs` and `processRestoreEnabled` are `API_AVAILABLE(macos(26.0))`. They let a tap follow an app across relaunches.
  - `privateTap` makes the tap visible only to its creator.
  - `muteBehavior` defaults to `CATapUnmuted`, so the user still hears audio.
- `kAudioTapPropertyDescription` (`'tdsc'`) *"can be used to modify and set the description of an existing tap"* (`AudioHardware.h` ~L2010). The process list can therefore be updated without rebuilding the tap.
- **Per-process audibility is possible:**
  - Option 1: one mixdown tap per candidate process.
  - Option 2: one tap over all candidates. This gives an aggregate "any candidate audible" signal.
  - Either way, KuroCat and DAWs are excluded simply by leaving them out of the list.

### 2.2 Permission [verified]

Apple's sample "Capturing system audio with Core Audio taps" (https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps; the sample page is listed under macOS 26 / Xcode 26 and runs on 14.2+) says:

> "you need to include the `NSAudioCaptureUsageDescription` key in your Info.plist … The first time you start recording from an aggregate device that contains a tap, the system prompts you to grant the app system audio recording permission."

- The `NSAudioCaptureUsageDescription` key is available from macOS 14.2: https://developer.apple.com/documentation/bundleresources/information-property-list/nsaudiocaptureusagedescription
- In the user's UI, the grant appears under System Settings › Privacy & Security › **Screen & System Audio Recording**, which can allow audio only: https://support.apple.com/guide/mac-help/mchld6aa7d23/mac
- There is **no public API to check or request** this permission; AudioCap uses private TCC calls (https://github.com/insidegui/AudioCap, BSD-2-Clause).
- The menu bar shows a **purple recording indicator** while system audio is being recorded [community]: https://discussions.apple.com/thread/255804589, https://www.bgr.com/2141159/what-purple-dot-on-macbook-screen-is-for. A desktop pet showing a permanent "recording" dot is a significant trust and UX cost.

### 2.3 CPU cost [unverified, not measured]

- The tap must sit in an aggregate device with an IOProc (`AudioDeviceCreateIOProcIDWithBlock`, `AudioDeviceStart`).
- Computing a peak over ~512 float frames per callback (~94 callbacks/s at 48 kHz) is trivial.
- The real cost is keeping a HAL IO cycle running. That keeps the audio hardware path awake and costs power.
- Mitigation: start the tap only while some candidate process has `IsRunningOutput == 1`, and stop it otherwise. Measure with Instruments before shipping.

### 2.4 Permission-free audibility on macOS: none found [verified against headers]

- `kAudioProcessPropertyIsRunning` / `IsRunningInput` / `IsRunningOutput` (`AudioHardware.h` ~L1957–1978) only report "IO running with an active stream". The header itself notes IO *"may [be] in progress even if no input or output streams are active"*. This is exactly the idle-DAW false positive.
- `kAudioHardwarePropertyProcessIsAudible` (`'pmut'`) concerns the **calling** process's own mute state, not other processes.
- No device-level output meter property exists in `AudioHardware.h`.
- **Helper-process caveat [unverified]:** the audio process object may belong to a helper, not the app:
  - Safari plays from a WebKit GPU/WebContent process (bundle ID likely `com.apple.WebKit.*`).
  - Chrome plays from its audio-service helper; Chromium runs the audio service "in a separate process on Windows, Mac (sandboxed) and Linux": https://chromium.googlesource.com/chromium/src/+/main/services/audio/README.md
  - Any browser allowlist must match helper bundle IDs or the responsible app. Probe `kAudioProcessPropertyBundleID` on a real machine first.

## 3. Linux

- **Per-stream peak without special permission [verified]:**
  - libpulse `pa_stream_set_monitor_stream()`: *"For record streams connected to a monitor source: monitor only a very specific sink input of the sink"*. Call it before `pa_stream_connect_record` (since 0.9.11): https://freedesktop.org/software/pulseaudio/doxygen/stream_8h.html
  - `PA_STREAM_PEAK_DETECT`: *"Find peaks instead of resampling"*: https://freedesktop.org/software/pulseaudio/doxygen/def_8h.html
  - pavucontrol does exactly this for every sink input. It uses a mono float32 stream at a low rate, `fragsize = sizeof(float)`, flags `DONT_MOVE | PEAK_DETECT | ADJUST_LATENCY [| DONT_INHIBIT_AUTO_SUSPEND]`, and calls `pa_stream_set_monitor_stream(s, stream_idx)`: https://gitlab.freedesktop.org/pulseaudio/pavucontrol/-/blob/master/src/mainwindow.cc (~L685–730)
- **pipewire-pulse supports it [verified, source]:** `module-protocol-pulse/pulse-server.c` maps `peak_detect` to `PW_KEY_STREAM_MONITOR=true` and `direct_on_input_idx` to `PW_KEY_TARGET_OBJECT`. So the pavucontrol approach works unchanged on PipeWire desktops: https://gitlab.freedesktop.org/pipewire/pipewire/-/blob/master/src/modules/module-protocol-pulse/pulse-server.c (~L2097–2116)
- **Native PipeWire:** the equivalent is a `pw_stream` with `stream.monitor=true` and `target.object=<node>`. It adds a `libpipewire-0.3` dependency and only works on PipeWire. libpulse covers both PulseAudio and PipeWire.
- **Identifying streams:** sink-input proplists carry `application.process.id` / `application.process.binary` / `application.name`. Use them to exclude our own pid and match the allowlist or browsers [verified in the PulseAudio proplist convention; values per browser unverified].
- **Permissions:** none for a native or .deb install, because it uses the user's normal Pulse socket. A Flatpak build would need `--socket=pulseaudio`.
- **Dependency:** `linux/build.sh` links only `gtk+-3.0 cairo x11 xi`, and `build_deb.sh` Depends lists no libpulse. Choose between:
  - adding `libpulse0` to Depends and linking `libpulse`, or
  - `dlopen("libpulse.so.0")` at runtime, falling back to MPRIS-only when it is absent. `libpulse0` is present on virtually all desktop installs [unverified claim].
- **Browsers expose MPRIS [verified, source]:**
  - Chromium registers `org.mpris.MediaPlayer2.chromium.instance%i`: https://chromium.googlesource.com/chromium/src.git/+/main/components/system_media_controls/linux/system_media_controls_linux.cc
  - Firefox implements `org.mpris.MediaPlayer2.Player` including `PlaybackStatus`: https://searchfox.org/firefox-main/source/widget/gtk/MPRISServiceHandler.cpp
  - Caveats [community]: snap Chromium was blocked by AppArmor (https://bugs.launchpad.net/ubuntu/+source/chromium-browser/+bug/1849105), and some Chromium forks have broken MPRIS (https://bbs.archlinux.org/viewtopic.php?id=299261).

## 4. Windows

- **SMTC [verified]:** `Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager`. Source: https://learn.microsoft.com/en-us/uwp/api/windows.media.control.globalsystemmediatransportcontrolssessionmanager
  - Introduced in Windows 10 1809 (10.0.17763), UniversalApiContract v7, in `windows.dll`.
  - Methods: `RequestAsync`, `GetSessions`, `GetCurrentSession`. Events: `SessionsChanged`, `CurrentSessionChanged`.
  - Each session exposes `SourceAppUserModelId` and `GetPlaybackInfo().PlaybackStatus`.
- **Capability:** `globalMediaControl` is listed under **General-use capabilities**, so there is no user prompt. Capabilities apply to packaged / AppContainer apps; KuroCat is an unpackaged medium-IL Win32 exe, so nothing needs declaring: https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/app-capability-declarations
- **Version floor:** the current build targets `_WIN32_WINNT=0x0601` (Win 7). SMTC must be optional and runtime-probed (`RoGetActivationFactory` failing means skip it).
- **Browsers on SMTC:** Chrome/Edge publish via Media Session, for media of 5 s or more (https://web.dev/articles/media-session). Firefox supports hardware media keys / OS controls (https://support.mozilla.org/kb/control-audio-or-video-playback-your-headset-or-keyboard). Exact `SourceAppUserModelId` strings per browser are [unverified].
- **Toolchain:**
  - `windows/build.bat` builds with MSVC `cl` **or** MinGW `g++ -static`. CMake links only plain Win32 libs.
  - mingw-w64 ships `roapi.h`, `winstring.h` and `windows.foundation*.h`, but **no `windows.media.control.h`** (checked mingw-w64 git tree via GitHub API). A MinGW build would need hand-declared ABI interfaces and IIDs, or must skip SMTC.
  - C++/WinRT supports llvm-mingw (CI action `setup-llvm-mingw`; PRs #1212/#1216 in https://github.com/microsoft/cppwinrt). GCC MinGW support is not confirmed.
  - Simplest path: compile the SMTC code only under MSVC (`#ifdef _MSC_VER`) and link `runtimeobject.lib` / `windowsapp.lib`.
- **WASAPI peak for browsers:**
  - Chromium plays from a separate audio-service process on Windows (README above). That process is still `chrome.exe` / `msedge.exe`, so `IAudioSessionControl2::GetProcessId` plus the existing `queryProcessExeBasenameUtf8` basename match works.
  - All tabs share one session, so a YouTube tab and a Meet call are indistinguishable by peak alone.
  - Session-level metering (QI `IAudioMeterInformation` from `IAudioSessionControl`, as the current code does) works in practice, but the doc only describes endpoint activation: https://learn.microsoft.com/en-us/windows/win32/api/endpointvolume/nn-endpointvolume-iaudiometerinformation
  - The endpoint meter reads pre-volume, and exclusive-mode streams read 0.0.
  - DAWs: WASAPI-shared DAWs report peak 0 when silent; ASIO/exclusive DAWs create no shared session. Either way they do not trigger.

---

## 5. Recommended design

Common rule on all platforms: **headphones = candidate app is audible (or reports Playing), sustained ≥ 0.8 s, with a 1.8 s release grace** (keep the existing hysteresis). Candidate = existing music allowlist ∪ browsers. Always exclude our own pid/bundle.

### macOS (no prompt by default)

1. **Primary: Now Playing via bundled `mediaremote-adapter` (BSD-3-Clause; keep its LICENSE in the app bundle).**
   - Run `perl … stream --no-artwork --debounce=…` as one long-lived child process. Parse the JSON for `bundleIdentifier` and `playing` / `playbackRate > 0`.
   - Run `test` once at startup. On failure or non-zero exit, fall back to step 3 and do not respawn in a loop.
   - Count as music only when (a) the Now Playing app is a candidate (browser or music allowlist) **and** (b) Core Audio reports `IsRunningOutput` for that app or its helper processes. Check (b) with the existing poll, matching helper bundle IDs (see 2.4).
   - This covers YouTube/Bilibili in Safari, Chrome, Edge and Firefox. An idle Logic or GarageBand session should not be "playing" in Now Playing; **verify on device**.
2. **Keep** the DistributedNotificationCenter observers (Music/Spotify) as a fast-path veto/confirm.
3. **Fallback when the adapter is broken:** current behavior (allowlist + `IsRunningOutput`). Browsers stay excluded here, because "stream open" in a browser is too noisy.
4. **Optional "precise mode" (off by default, macOS ≥ 14.2):**
   - A private, unmuted `CATapDescription` mixdown over candidate process objects, with a peak IOProc. Start it only while a candidate is running output.
   - Requires adding `NSAudioCaptureUsageDescription`. Triggers the **System Audio Recording** prompt (Screen & System Audio Recording pane) and shows the purple indicator. Explain this in the settings UI.
   - Not recommended as the default.

### Windows

1. Add browser exes (`chrome.exe`, `msedge.exe`, `firefox.exe`, `brave.exe`, `opera.exe`, `vivaldi.exe`) as **browser candidates** in `shared/MusicPlayers.hpp`, separate from music players.
2. Music players: keep the current WASAPI peak rule.
3. Browsers: require WASAPI session peak > threshold **and**, when SMTC is available (MSVC build, Win10 1809+), an SMTC session for that browser with `PlaybackStatus == Playing`. That suppresses Meet/Teams-web calls and notification sounds.
4. When SMTC is unavailable (MinGW build or Win 7/8), use browser peak alone with the existing sustain window. Accept that web calls may trigger.

### Linux

1. Browsers via **MPRIS** (no new deps): treat `org.mpris.MediaPlayer2.chromium.*`, `…firefox*`, `…brave*` and similar as browser candidates in `isTrustedLinuxMprisPlayer`, alongside music players.
2. Optional audibility gate:
   - `dlopen("libpulse.so.0")`. For each candidate sink input (matched by `application.process.binary` or pid, excluding our own pid), open a pavucontrol-style `PEAK_DETECT` monitor stream.
   - Require MPRIS Playing **and** peak > threshold. This handles muted tabs and players that report "Playing" while silent.
   - If libpulse is missing, MPRIS alone is used.
   - Works on PulseAudio and PipeWire (pipewire-pulse) with no prompt.

### Cross-platform sync

- Put the browser candidate list in `shared/MusicPlayers.hpp`, mirrored by a Swift list (bundle IDs plus helper prefixes such as `com.google.chrome.helper`, `com.apple.webkit.*` once verified).
- Update `docs/PRODUCT_PROGRESS.md` when this ships.

## 6. Open items to verify on hardware

1. Whether Logic Pro / GarageBand register a Now Playing client (idle and playing).
2. Bundle IDs of Core Audio process objects for Safari, Chrome, Edge and Firefox audio (helper vs app).
3. Whether the `mediaremote-adapter` `stream` route still works on the exact shipping macOS 27.x build.
4. CPU and energy of a candidate-only process tap with a peak IOProc.
5. SMTC `SourceAppUserModelId` values for Chrome, Edge and Firefox (unpackaged installs).
6. pipewire-pulse sink-input `application.process.binary` values for Chrome and Firefox (Chrome may report its audio-service process).

---

## 6. On-device test results (macOS 27.2, 2026-12-01)

`ungive/mediaremote-adapter` @ `9e9dcbe` built locally (ad-hoc signed). `test` exits 0. Logged `stream --no-diff --no-artwork` alongside Core Audio `kAudioProcessPropertyIsRunningOutput` once per second.

| Action | Now Playing (adapter) | Core Audio "running output" |
| --- | --- | --- |
| Apple Music playing → paused | `com.apple.Music` playing=true → false | `com.apple.Music` → gone |
| GarageBand open, silent (~30 s) | **nothing** | `com.apple.garageband10` **running** |
| GarageBand playback | **nothing** | `com.apple.garageband10` running |
| Safari YouTube play → pause | `com.apple.WebKit.GPU` (parent `com.apple.Safari`) playing=true → false | `com.apple.WebKit.GPU` |
| Chrome YouTube play → pause | `com.google.Chrome` playing=true | `com.google.Chrome.helper` |

Conclusions:
- Confirms the original bug: an idle GarageBand holds output open for its whole lifetime, so "running output" can't tell silence from playback.
- GarageBand never registers with Now Playing, either idle or during playback. Logic Pro is untested but assumed the same.
- Browsers register. The reported bundle ID can be a helper (`com.apple.WebKit.GPU`), so attribute it via `parentApplicationBundleIdentifier`.
- Treat an update as playing only when `playing == true` **and** `playbackRate > 0`. Right after Safari paused, a transient `playing=true, rate=0` update was seen.
- When playback stops, the stream does not always send an explicit `playing=false` for that app. It can switch to another app's (paused) state or to `null`. Always read the latest full snapshot (`--no-diff`).
- Core Audio and Now Playing name processes differently (`com.google.Chrome` vs `com.google.Chrome.helper`), and Firefox's audio runs in a separate plugin-container process. Do not require a Core Audio cross-check on macOS.
