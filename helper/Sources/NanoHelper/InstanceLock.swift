import Darwin
import Foundation

/// Single-instance guard per port using an advisory POSIX `flock` lock file.
///
/// Prevents a second copy of MacPocket from colliding with itself on port 8890:
/// - If a healthy MacPocket is already running on the same port, activates it and asks the new
///   process to exit cleanly instead of showing a bogus "Port 8890 is used by another app" error.
/// - If an earlier MacPocket process is stuck/unresponsive (e.g., hung during shutdown) and not
///   answering `/healthz`, cleans it up safely and takes over the port.
final class InstanceLock {
    private var fd: Int32
    private let path: String

    private init(fd: Int32, path: String) {
        self.fd = fd
        self.path = path
    }

    deinit {
        release()
    }

    func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    enum Result {
        /// This process now owns the instance lock for `port` and should keep running.
        case acquired(InstanceLock)
        /// A healthy MacPocket instance is already serving `port` (and was activated); exit 0.
        case alreadyRunning(pid: pid_t)
        /// Could not create/acquire the lock file; fall back to normal startup with bind retries.
        case unavailable
    }

    static func acquire(dir: URL, port: UInt16, headless: Bool) -> Result {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = dir.appendingPathComponent("instance-\(port).lock")
        // O_CLOEXEC keeps child processes (watchdog, tailscale CLI) from inheriting the lock fd.
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .unavailable }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            writePID(to: fd)
            return .acquired(InstanceLock(fd: fd, path: lockURL.path))
        }

        // Wait briefly in case a previous MacPocket instance is mid-shutdown (e.g., Relaunch).
        if waitForLock(fd, seconds: 1.5) {
            writePID(to: fd)
            return .acquired(InstanceLock(fd: fd, path: lockURL.path))
        }

        let holder = readPID(from: fd)
        if probeHealth(port: port, timeout: 1.0) {
            if !headless {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("com.macpocket.app.show"), object: nil, userInfo: nil, deliverImmediately: true)
            }
            Log.info("MacPocket is already running on port \(port)\(holder > 0 ? " (pid \(holder))" : ""); activating existing instance")
            close(fd)
            return .alreadyRunning(pid: holder)
        }

        // Lock is held, but `/healthz` didn't answer: the previous MacPocket process is wedged.
        if holder > 1, holder != getpid(), isMacPocketProcess(holder) {
            Log.warn("Replacing unresponsive MacPocket instance (pid \(holder)) on port \(port)")
            Watchdog.markCleanExit(for: holder)
            _ = kill(holder, SIGTERM)
            if waitForLock(fd, seconds: 1.5) {
                writePID(to: fd)
                return .acquired(InstanceLock(fd: fd, path: lockURL.path))
            }
            if kill(holder, 0) == 0 {
                _ = kill(holder, SIGKILL)
                if waitForLock(fd, seconds: 1.0) {
                    writePID(to: fd)
                    return .acquired(InstanceLock(fd: fd, path: lockURL.path))
                }
            }
        }

        close(fd)
        return .unavailable
    }

    private static func waitForLock(_ fd: Int32, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
            usleep(120_000)
        }
        return flock(fd, LOCK_EX | LOCK_NB) == 0
    }

    private static func writePID(to fd: Int32) {
        let text = "\(getpid())\n"
        _ = lseek(fd, 0, SEEK_SET)
        _ = ftruncate(fd, 0)
        _ = text.withCString { ptr in
            write(fd, ptr, strlen(ptr))
        }
    }

    private static func readPID(from fd: Int32) -> pid_t {
        _ = lseek(fd, 0, SEEK_SET)
        var buf = [CChar](repeating: 0, count: 32)
        let n = read(fd, &buf, buf.count - 1)
        guard n > 0 else { return 0 }
        let s = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        return pid_t(Int32(s) ?? 0)
    }

    /// Checks whether `http://127.0.0.1:<port>/healthz` responds with `200 ok`.
    private static func probeHealth(port: UInt16, timeout: TimeInterval) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/healthz") else { return false }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg)
        let done = DispatchSemaphore(value: 0)
        var ok = false
        session.dataTask(with: url) { data, resp, _ in
            ok = (resp as? HTTPURLResponse)?.statusCode == 200
                && data.map { String(decoding: $0, as: UTF8.self) } == "ok"
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + timeout + 0.3)
        session.invalidateAndCancel()
        return ok
    }

    /// Confirms `pid` actually points to a MacPocket / NanoHelper binary before signalling it.
    private static func isMacPocketProcess(_ pid: pid_t) -> Bool {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return false }
        let path = String(cString: buf)
        let base = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        return base == "macpocket" || base == "nanohelper" || base == "duo mac"
    }
}
