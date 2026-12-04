import Foundation
import Darwin

/// System "Now Playing" state (what the play/pause key controls), read through the bundled
/// `third_party/mediaremote-adapter` (`/usr/bin/perl` loads its framework; works on 15.4+, no prompt).
/// Music players and browsers register while they play; idle DAWs, calls and KuroCat do not.
///
/// `start()` runs the adapter's self-test, then keeps one `stream` process alive. `state` reads
/// "nothing playing" whenever that stream isn't running (self-test pending or failed, stream
/// restarting). Every failure is retried with backoff (`Backoff`), so a slow first self-test right
/// after login is not final.
final class NowPlayingMonitor {
    /// What the system Now Playing entry says.
    struct State: Equatable {
        var playing = false
        /// The entry's bundle IDs (lowercased: the app and its parent) while it reports paused or
        /// stopped. Callers use them to veto weaker signals for that app.
        var pausedAppIDs: [String] = []
    }

    /// Retry delays for the adapter. A stream that stays up for a minute counts as healthy and
    /// resets its delay; one that exits sooner doubles it (2 s up to 60 s), and three quick exits in
    /// a row re-run the self-test first. Failed self-tests back off separately (2 s up to 10 min).
    struct Backoff {
        private var streamDelay: TimeInterval = 2
        private var selfTestDelay: TimeInterval = 2
        private var quickExits = 0

        mutating func streamExited(ranFor: TimeInterval) -> (delay: TimeInterval, retest: Bool) {
            if ranFor >= 60 {
                streamDelay = 2
                quickExits = 0
            } else {
                quickExits += 1
            }
            let delay = streamDelay
            streamDelay = min(streamDelay * 2, 60)
            let retest = quickExits >= 3
            if retest { quickExits = 0 }
            return (delay, retest)
        }

        mutating func selfTestFailed() -> TimeInterval {
            let delay = selfTestDelay
            selfTestDelay = min(selfTestDelay * 2, 600)
            return delay
        }

        mutating func selfTestPassed() { selfTestDelay = 2 }
    }

    private static let paths: (script: String, framework: String, testClient: String)? = {
        let b = Bundle.main
        guard let script = b.url(forResource: "mediaremote-adapter", withExtension: "pl"),
              let fw = b.privateFrameworksURL?.appendingPathComponent("MediaRemoteAdapter.framework"),
              let client = b.url(forAuxiliaryExecutable: "MediaRemoteAdapterTestClient"),
              FileManager.default.fileExists(atPath: fw.path) else { return nil }
        return (script.path, fw.path, client.path)
    }()

    private let ownBundleID = (Bundle.main.bundleIdentifier ?? "").lowercased()
    private let queue = DispatchQueue(label: "com.kurocat.nowplaying", qos: .utility)

    // Shared with the caller's thread: guarded by `lock`.
    private let lock = NSLock()
    private var wanted = false
    private var testProcess: Process?
    private var stream: Process?
    private var current = State()

    // Only touched on `queue`.
    private var verified = false             // self-test passed and the stream has not proven broken since
    private var backoff = Backoff()
    private var retryPending = false
    private var streamStartedAt: TimeInterval = 0
    private var lineBuffer = Data()

    /// The current Now Playing state; empty while the stream isn't running.
    var state: State {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    /// Idempotent. Safe to call every poll.
    func start() {
        lock.lock()
        let alreadyWanted = wanted
        wanted = true
        lock.unlock()
        if !alreadyWanted { queue.async { [self] in attempt() } }
    }

    /// Sends SIGTERM to the stream before returning (the adapter exits on it); doesn't wait.
    func stop() {
        lock.lock()
        wanted = false
        let proc = stream
        let test = testProcess
        testProcess = nil
        stream = nil
        current = State()
        lock.unlock()
        if let proc { Self.terminate(proc) }
        if let test { Self.terminate(test) }
    }

    private static func terminate(_ proc: Process) {
        guard proc.isRunning else { return }
        proc.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
    }

    /// One `stream --no-diff` line (`{"type":"data","diff":false,"payload":{...}}`) as a state, or
    /// nil if it isn't JSON. `--no-diff` makes every line the full current state; an empty payload
    /// means nothing is playing. Playing means `playing == true` and, if the app reports a rate,
    /// `playbackRate > 0` (Safari sends `playing: true, playbackRate: 0` right after a pause).
    /// Muted media still counts. KuroCat and anything it launches (`<own ID>.*`, such as the
    /// adapter's test client) are ignored.
    static func state(fromLine line: Data, ownBundleID: String) -> State? {
        guard !line.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        guard let p = obj["payload"] as? [String: Any] else { return State() }
        let ids = [p["bundleIdentifier"], p["parentApplicationBundleIdentifier"]]
            .compactMap { ($0 as? String)?.lowercased() }
            .filter { !$0.isEmpty }
        if !ownBundleID.isEmpty,
           ids.contains(where: { $0 == ownBundleID || $0.hasPrefix(ownBundleID + ".") }) {
            return State()
        }
        var playing = (p["playing"] as? Bool) == true
        if let rate = p["playbackRate"] as? Double, rate <= 0 { playing = false }
        return State(playing: playing, pausedAppIDs: playing ? [] : ids)
    }

    // MARK: - Private (all on `queue` unless noted)

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// Self-test if needed, then launch the stream. Any failure schedules another attempt.
    private func attempt() {
        guard withLock({ wanted && stream == nil }) else { return }
        if !verified {
            verified = runSelfTest()
            guard verified else { return scheduleAttempt(in: backoff.selfTestFailed()) }
            backoff.selfTestPassed()
        }
        launchStream()
    }

    /// At most one retry is pending; `delay` is only evaluated (and the backoff advanced) when this
    /// call schedules one.
    private func scheduleAttempt(in delay: @autoclosure () -> TimeInterval) {
        guard !retryPending else { return }
        retryPending = true
        queue.asyncAfter(deadline: .now() + delay()) { [weak self] in
            guard let self else { return }
            self.retryPending = false
            self.attempt()
        }
    }

    /// `/usr/bin/perl` is what still gets MediaRemote access on 15.4+, so the adapter runs under it.
    private static func adapterProcess(_ args: [String]) -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = args
        proc.standardError = FileHandle.nullDevice
        return proc
    }

    private func runSelfTest() -> Bool {
        guard let p = Self.paths else { return false }
        let proc = Self.adapterProcess([p.script, p.framework, p.testClient, "test"])
        proc.standardOutput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        lock.lock()
        guard wanted else { lock.unlock(); return false }
        do { try proc.run(); testProcess = proc } catch { lock.unlock(); return false }
        lock.unlock()
        defer { withLock { if testProcess === proc { testProcess = nil } } }
        if done.wait(timeout: .now() + 8) == .timedOut {
            Self.terminate(proc)
            return false
        }
        return proc.terminationStatus == 0
    }

    private func launchStream() {
        guard let p = Self.paths else { return }
        // --allow-missing-title: untagged local files have no title but still count as playing.
        let proc = Self.adapterProcess([p.script, p.framework, "stream",
                                        "--no-diff", "--no-artwork", "--allow-missing-title", "--debounce=200"])
        let out = Pipe()
        proc.standardOutput = out
        out.fileHandleForReading.readabilityHandler = { [weak self, weak proc] h in
            let chunk = h.availableData
            guard let self, let proc, !chunk.isEmpty else { return }
            self.queue.async { self.consume(chunk, from: proc) }
        }
        proc.terminationHandler = { [weak self] finished in
            out.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            self.queue.async { self.streamExited(finished) }
        }

        lock.lock()
        defer { lock.unlock() }
        guard wanted && stream == nil else { return }
        do {
            try proc.run()
        } catch {
            verified = false
            scheduleAttempt(in: backoff.selfTestFailed())
            return
        }
        stream = proc
        streamStartedAt = ProcessInfo.processInfo.systemUptime
        lineBuffer.removeAll()
    }

    private func streamExited(_ finished: Process) {
        lock.lock()
        guard stream === finished else { lock.unlock(); return }  // stopped on purpose
        stream = nil
        current = State()
        let restart = wanted
        lock.unlock()
        let exit = backoff.streamExited(ranFor: ProcessInfo.processInfo.systemUptime - streamStartedAt)
        if exit.retest { verified = false }  // e.g. a macOS update closed the route: self-test before relaunching
        if restart { scheduleAttempt(in: exit.delay) }
    }

    /// Ignores output from a stream that has since been stopped or replaced.
    private func consume(_ chunk: Data, from proc: Process) {
        guard withLock({ stream === proc }) else { return }
        lineBuffer.append(chunk)
        while let nl = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer.subdata(in: lineBuffer.startIndex..<nl)
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            handle(line, from: proc)
        }
    }

    private func handle(_ line: Data, from proc: Process) {
        guard let now = Self.state(fromLine: line, ownBundleID: ownBundleID) else { return }
        withLock { if stream === proc { current = now } }
    }
}
