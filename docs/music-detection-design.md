# Headphones detection (`autoHeadphonesOnMusic`)

**Rule:** the cat wears headphones when the system media controls (what the play/pause key controls) show something other than KuroCat playing. Music apps and browsers register there while they play. Idle DAWs, calls, games and KuroCat's own key/purr sounds don't.

Full research, with sources and the alternatives considered: [PR #95 comment](https://github.com/chanke17/KuroCat/pull/95#issuecomment-7329272310).

## Why not "is an output stream open?"

v1.7.1 and earlier asked Core Audio, WASAPI or ALSA whether a device or app was outputting audio. A DAW keeps its audio engine running while silent, so opening GarageBand or Logic put the headphones on. v1.7.1 then added an allowlist of player apps, which also shut out browsers.

Measured on macOS 27.2 (2026-12-01):

| Action | System Now Playing | Core Audio "running output" |
| --- | --- | --- |
| Apple Music play → pause | playing → paused | running → gone |
| GarageBand idle or playing | nothing | running the whole time |
| Safari YouTube | `com.apple.WebKit.GPU` (parent Safari) playing | `com.apple.WebKit.GPU` |
| Chrome YouTube | `com.google.Chrome` playing | `com.google.Chrome.helper` |

## Rule per platform

All three read the system's own media controls. None of them shows a permission prompt, and KuroCat itself is always excluded. Timing is the same everywhere: headphones go on after 0.8 s of playing and come off 1.8 s after it stops.

| Platform | Signal | Fallback |
| --- | --- | --- |
| macOS (`Sources/NowPlayingMonitor.swift`) | Now Playing through `third_party/mediaremote-adapter`: `playing == true` and, if the app reports a rate, `playbackRate > 0` | v1.7.1 list check, run on every poll. It covers a listed player hidden behind another Now Playing app, and the times the stream isn't running: the first self-test, a restart, or a failed self-test. An app that Now Playing shows as paused doesn't count, even if its output stream is still open |
| Windows (`windows/src/Smtc.cpp`) | Some app reports Playing to SMTC | A listed player's audio session has sound (peak > 0): players without SMTC, Windows 7/8, MinGW builds, and the first polls while SMTC is still being requested |
| Linux (`linux/src/main.cpp`) | Any MPRIS player with `PlaybackStatus == "Playing"` | none |

Details that matter:
- **Sound isn't checked.** A muted video that still reports Playing counts on every platform. Only the Windows fallback list needs sound, because an exe name alone doesn't prove playback. Requiring sound for SMTC would miss players in WASAPI exclusive mode or ASIO, which show no session peak.
- **One app at a time on macOS.** Now Playing reports a single app. If you pause a Safari video while Spotify keeps playing, Now Playing may stay on Safari; the list check still catches Spotify, but an unlisted second source (another browser) is missed. The adapter can already enumerate every client (`get --bundle-id`), so an "any client playing" stream would close this gap.
- **macOS.** Safari briefly reports `playing: true` with rate 0 right after a pause, so the rate check matters. The stream runs with `--allow-missing-title`, so untagged files count too. KuroCat and anything it launches (`com.chanke.kurocat.*`, such as the adapter's test client, which reports itself playing during the self-test) never count. Quitting KuroCat or turning the setting off sends the stream SIGTERM, which it handles by exiting. If KuroCat is killed instead, the orphaned stream exits on the next Now Playing change, when its write to the closed pipe fails. The stream doesn't always send an explicit "stopped"; it may switch to another app or to `null`, so always read the latest full snapshot (`--no-diff`). Don't cross-check against Core Audio: process names differ (Chrome vs `Chrome.helper`, Firefox's plugin-container).
- **macOS restarts.** A stream that ran for at least a minute restarts after 2 s. One that exits sooner backs off, doubling from 2 s to 60 s, and every third quick exit in a row re-runs the self-test first. Output alone doesn't prove a stream healthy, because the adapter prints a snapshot as soon as it starts. Failed self-tests back off separately, from 2 s up to 10 min. `tests/now-playing/main.swift` covers the rule and the backoff.
- **Windows.** SMTC comes from `combase.dll`, loaded from System32 at runtime, so the exe has no static WinRT imports and still starts on Windows 7 SP1. The session-manager request never blocks: it stays pending and is checked on each poll, and a failed request is retried. The SMTC objects are released on the polling thread before it uninitializes COM.

## Fallback list

The list is `shared/music-players.json`, the single source for macOS bundle IDs and Windows exe names. `python3 scripts/gen-music-players.py` writes it into marked blocks in `shared/MusicPlayers.hpp` and `Sources/AppDelegate.swift`, and `--check` (run in CI) fails if those blocks are stale. Take identifiers from a primary source (for macOS, the app's Info.plist or its Homebrew cask) and don't add guessed variants; a player has more than one only for separate executables (iTunes vs Apple Music, PotPlayer's 32/64-bit builds, MediaMonkey's engine). A missing entry only loses a fallback case.

## Known trade-offs

- **Private Apple API.** The adapter depends on one and runs under `/usr/bin/perl`. If a macOS update blocks the route or stops shipping perl, KuroCat is left with the list, which is narrower but never shows wrong headphones. See `third_party/mediaremote-adapter/VENDORED.md` for updating.
- **Muted media counts.** Anything that reports Playing counts on all three platforms, audible or not.
- **GarageBand playback.** It never registers with Now Playing, so it doesn't show headphones. A separate "composing" state for DAWs is a possible future feature.
- **Linux.** Any MPRIS source counts, including KDE Connect mirroring a phone's player. KuroCat is excluded by process ID only; it does not register an MPRIS player itself.
- **Fallback gaps on macOS.** Browsers aren't on the list, so while the stream isn't running (the first self-test, up to 8 s after launch; a restart, 2 s or more) browser playback has no headphones.
- **A hung adapter.** The stream writes only when something changes, so a stream that hangs without exiting can't be told apart from a long song. KuroCat keeps the last state until the stream exits.
- **Build.** `build.sh` needs `cmake` to build the adapter.
