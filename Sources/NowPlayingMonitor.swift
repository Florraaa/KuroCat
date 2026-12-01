import Foundation

/// Reads the system "Now Playing" state (what the play/pause key controls) through the bundled
/// `third_party/mediaremote-adapter`: `/usr/bin/perl` loads `MediaRemoteAdapter.framework`, which
/// can still read MediaRemote on macOS 15.4+. No permission prompt is involved.
///
/// Apps register with Now Playing only while they play media (music players, browsers via
/// Media Session). Idle DAWs, calls, games and KuroCat's own key/purr sounds do not, so this
/// signal does not fire for "an output stream is open but silent".
///
/// Lifecycle: `start()` runs the adapter's self-test once, then keeps one `stream` process alive
/// (restarting it with backoff if it exits). If the self-test fails, `availability` becomes
/// `.unavailable` and callers should use their fallback.
final class NowPlayingMonitor {
    enum Availability { case unknown, available, unavailable }

    private let lock = NSLock()
    private var _availability: Availability = .unknown
    private var _isPlaying = false
    private var wanted = false
    private var testStarted = false
    private var process: Process?
    private var restartDelay: TimeInterval = 2
    private var lineBuffer = Data()
    private let queue = DispatchQueue(label: "com.kurocat.nowplaying", qos: .utility)
    private let ownBundleID = (Bundle.main.bundleIdentifier ?? "").lowercased()

    var availability: Availability {
        lock.lock(); defer { lock.unlock() }
        return _availability
    }

    /// True while some app other than KuroCat reports active playback.
    var isPlaying: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isPlaying
    }

    private struct Paths {
        let script: String, framework: String, testClient: String
    }

    private static let paths: Paths? = {
        let b = Bundle.main
        guard let script = b.url(forResource: "mediaremote-adapter", withExtension: "pl"),
              let fw = b.privateFrameworksURL?.appendingPathComponent("MediaRemoteAdapter.framework"),
              let client = b.url(forAuxiliaryExecutable: "MediaRemoteAdapterTestClient"),
              FileManager.default.fileExists(atPath: fw.path) else { return nil }
        return Paths(script: script.path, framework: fw.path, testClient: client.path)
    }()

    /// Idempotent. Safe to call every poll.
    func start() {
        queue.async { [self] in
            guard !wanted else { return }
            wanted = true
            if !testStarted {
                testStarted = true
                let ok = Self.runSelfTest()
                setAvailability(ok ? .available : .unavailable)
            }
            if availability == .available { launchStream() }
        }
    }

    func stop() {
        queue.async { [self] in
            wanted = false
            process?.terminate()
            process = nil
            setPlaying(false)
        }
    }

    // MARK: - Private (all on `queue`)

    private static func runSelfTest() -> Bool {
        guard let p = paths else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = [p.script, p.framework, p.testClient, "test"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do { try proc.run() } catch { return false }
        if done.wait(timeout: .now() + 8) == .timedOut {
            proc.terminate()
            return false
        }
        return proc.terminationStatus == 0
    }

    private func launchStream() {
        guard wanted, process == nil, let p = Self.paths else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = [p.script, p.framework, "stream", "--no-diff", "--no-artwork", "--debounce=200"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        lineBuffer.removeAll()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self, !chunk.isEmpty else { return }
            self.queue.async { self.consume(chunk) }
        }
        proc.terminationHandler = { [weak self] finished in
            out.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            self.queue.async { self.streamExited(finished) }
        }
        do {
            try proc.run()
            process = proc
        } catch {
            setAvailability(.unavailable)
        }
    }

    private func streamExited(_ finished: Process) {
        guard process === finished else { return }
        process = nil
        setPlaying(false)
        guard wanted else { return }
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 60)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.launchStream() }
    }

    private func consume(_ chunk: Data) {
        lineBuffer.append(chunk)
        while let nl = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer.subdata(in: lineBuffer.startIndex..<nl)
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            handle(line)
        }
    }

    private func handle(_ line: Data) {
        guard !line.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        restartDelay = 2  // stream is healthy
        // `--no-diff`: every update is the full current state; a missing/null payload = nothing playing.
        setPlaying(Self.isActivePlayback(obj["payload"] as? [String: Any], ownBundleID: ownBundleID))
    }

    /// Playing only when `playing == true` and the rate (if reported) is above zero. Safari was seen
    /// sending `playing: true, playbackRate: 0` right after pausing.
    static func isActivePlayback(_ payload: [String: Any]?, ownBundleID: String) -> Bool {
        guard let p = payload, (p["playing"] as? Bool) == true else { return false }
        if let rate = p["playbackRate"] as? Double, rate <= 0 { return false }
        let ids = [p["bundleIdentifier"], p["parentApplicationBundleIdentifier"]]
            .compactMap { ($0 as? String)?.lowercased() }
        if !ownBundleID.isEmpty && ids.contains(ownBundleID) { return false }
        return true
    }

    private func setAvailability(_ a: Availability) {
        lock.lock(); _availability = a; lock.unlock()
    }

    private func setPlaying(_ v: Bool) {
        lock.lock(); _isPlaying = v; lock.unlock()
    }
}
