// Build & run (macOS):
//   swiftc -O Sources/NowPlayingMonitor.swift tests/now-playing/main.swift -o /tmp/now_playing_test && /tmp/now_playing_test
// Covers the parts of NowPlayingMonitor that don't need the adapter: how a `stream --no-diff` line
// becomes "playing" (the headphones rule on macOS) and the restart backoff.
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    if !ok { print("FAIL: \(what)"); failures += 1 }
}

typealias State = NowPlayingMonitor.State
let own = "com.chanke.kurocat"
func parse(_ json: String) -> State? { NowPlayingMonitor.state(fromLine: Data(json.utf8), ownBundleID: own) }
func data(_ payload: String) -> State? { parse(#"{"type":"data","diff":false,"payload":"# + payload + "}") }

// Playback rule: playing == true and, if reported, playbackRate > 0. KuroCat never counts.
check(data(#"{"bundleIdentifier":"com.apple.Music","playing":true,"playbackRate":1}"#) == State(playing: true),
      "playing at rate 1 counts")
check(data(#"{"bundleIdentifier":"com.apple.Music","playing":false,"playbackRate":0}"#)
          == State(playing: false, pausedAppIDs: ["com.apple.music"]),
      "paused app is reported (lowercased) so its output stream can be vetoed")
check(data(#"{"bundleIdentifier":"com.apple.WebKit.GPU","parentApplicationBundleIdentifier":"com.apple.Safari","playing":true,"playbackRate":0}"#)
          == State(playing: false, pausedAppIDs: ["com.apple.webkit.gpu", "com.apple.safari"]),
      "Safari's playing:true at rate 0 right after a pause is paused, with app and parent IDs")
check(data(#"{"bundleIdentifier":"org.videolan.vlc","playing":true}"#) == State(playing: true),
      "an app that reports no rate still counts")
check(data("{}") == State(), "empty payload: nothing playing")
check(parse(#"{"type":"data","diff":false}"#) == State(), "missing payload: nothing playing")
check(data(#"{"bundleIdentifier":"com.chanke.kurocat","playing":true,"playbackRate":1}"#) == State(),
      "KuroCat itself never counts")
check(data(#"{"bundleIdentifier":"com.chanke.kurocat.mediaremote-testclient","playing":true,"playbackRate":1}"#) == State(),
      "the adapter's test client (launched by KuroCat) never counts")
check(data(#"{"bundleIdentifier":"com.example.helper","parentApplicationBundleIdentifier":"com.chanke.kurocat","playing":true}"#) == State(),
      "anything whose parent is KuroCat never counts")
check(data(#"{"bundleIdentifier":"com.chanke.kurocatfan","playing":true,"playbackRate":1}"#) == State(playing: true),
      "the KuroCat prefix match stops at a dot boundary")
check(parse("") == nil && parse("not json") == nil, "non-JSON lines are ignored")

// Backoff: a stream that keeps dying within a minute backs off to 60 s, even if it printed a line
// first (it always prints an initial snapshot), and re-runs the self-test every third quick exit.
var b = NowPlayingMonitor.Backoff()
let quick = (0..<8).map { _ in b.streamExited(ranFor: 5) }
check(quick.map(\.delay) == [2, 4, 8, 16, 32, 60, 60, 60], "quick exits double the delay up to 60 s")
check(quick.map(\.retest) == [false, false, true, false, false, true, false, false],
      "every third quick exit in a row re-runs the self-test")
check(b.streamExited(ranFor: 3600) == (delay: 2, retest: false), "a stream that ran for a minute+ restarts after 2 s")
check(b.streamExited(ranFor: 5).delay == 4, "after a healthy run the doubling starts over")

var t = NowPlayingMonitor.Backoff()
let failed = (0..<11).map { _ in t.selfTestFailed() }
check(failed == [2, 4, 8, 16, 32, 64, 128, 256, 512, 600, 600], "failed self-tests back off up to 10 min")
t.selfTestPassed()
check(t.selfTestFailed() == 2, "a passing self-test resets its own backoff")
check(t.streamExited(ranFor: 5).delay == 2, "self-test backoff doesn't leak into stream restarts")

if failures == 0 { print("PASS: now-playing rule and backoff") }
exit(failures == 0 ? 0 : 1)
