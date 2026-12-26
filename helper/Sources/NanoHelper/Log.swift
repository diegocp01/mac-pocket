import Foundation

enum Log {
    static var verbose = false
    private static let start = Date()
    private static let queue = DispatchQueue(label: "nano.log")

    static func info(_ s: String) { emit("·", s) }
    static func warn(_ s: String) { emit("!", s) }
    static func debug(_ s: String) { if verbose { emit(" ", s) } }

    /// When started from Duo Mac.app there is no terminal, so also keep a log file
    /// (~/Library/Logs/Duo Mac/helper.log) — handy for debugging, phone errors included.
    private static let url: URL? = {
        guard ProcessInfo.processInfo.environment["NANO_LAUNCHER_APP"] != nil || CommandLine.arguments.contains("--log-file") else { return nil }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacPocket")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("helper.log")
    }()
    private static let maxSize: UInt64 = 4_000_000
    private static var file: FileHandle?   // queue
    private static var size: UInt64 = 0    // queue

    /// queue: adds a line to the file. At 4 MB, also while running, it becomes helper.old.log and a new one starts.
    private static func append(_ line: Data) {
        guard let url else { return }
        if file == nil || size > maxSize {
            let fm = FileManager.default
            try? file?.close()
            file = nil
            if let n = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64, n > maxSize {
                let old = url.deletingLastPathComponent().appendingPathComponent("helper.old.log")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            file = try? FileHandle(forWritingTo: url)
            size = (try? file?.seekToEnd()) ?? 0
        }
        // Not write(_:): with the disk full that raises an exception Swift can't catch.
        do {
            try file?.write(contentsOf: line)
            size += UInt64(line.count)
        } catch {}
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static func emit(_ mark: String, _ s: String) {
        let now = Date()
        let t = String(format: "%8.2f", now.timeIntervalSince(start))
        queue.async {
            print("[\(t)] \(mark) \(s)")
            append(Data("\(stamp.string(from: now)) \(mark) \(s)\n".utf8))
        }
    }
}

/// At most a few lines a minute of one kind: refused connections and strangers' messages can come in
/// floods, and each would otherwise cost a line (connections.log never rotates). Use from one queue.
final class LogBudget {
    private let perMinute: Int
    private var windowStart = Date.distantPast
    private var used = 0
    private var skipped = 0

    init(perMinute: Int) { self.perMinute = perMinute }

    func log(_ write: () -> Void) {
        let now = Date()
        if now.timeIntervalSince(windowStart) >= 60 {
            if skipped > 0 { Log.info("(\(skipped) more lines like that left out)") }
            windowStart = now
            used = 0
            skipped = 0
        }
        guard used < perMinute else { skipped += 1; return }
        used += 1
        write()
    }
}

enum NanoError: Error, LocalizedError {
    case noDisplay

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display found to capture."
        }
    }
}
