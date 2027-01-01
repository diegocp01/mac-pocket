import AppKit

/// "Check for Updates…" in the menu bar panel. There are no releases: the newest version is the main branch on
/// GitHub, so a merged pull request is an update. build.sh notes the commit it installed (version.txt, next to
/// the helper). When main has commits that one lacks, the source is fetched into a folder of its own (never the
/// user's checkout, which may have work in it), built and installed by its own build.sh, and MacPocket quits and
/// opens again. Until the build has succeeded nothing is replaced, and the running version carries on.
///
/// MacPocket.app, the launcher, is left alone: a rebuilt one would lose its macOS permissions.
final class Updater {
    enum State: Equatable {
        case idle
        case checking
        case working(String)      // what it's doing
        case upToDate
        case failed(String)

        var busy: Bool {
            switch self {
            case .checking, .working: return true
            default: return false
            }
        }
    }

    enum Check: Equatable {
        case upToDate
        case available([String])  // what's new: titles of merged pull requests, newest first
        case unknownBuild         // not a commit GitHub has: built from local changes, or before version.txt
        case failed(String)
    }

    static let repo = "diegocp01/mac-pocket"

    private static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MacPocket")
    }
    private static var source: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/MacPocket/source")
    }
    static var logFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacPocket/update.log")
    }

    /// The commit installed on disk; not always the one running (./build.sh may have been run since).
    static func installedCommit() -> String? {
        guard let s = try? String(contentsOf: support.appendingPathComponent("version.txt"), encoding: .utf8) else { return nil }
        let c = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return c.count == 40 && c.allSatisfy(\.isHexDigit) ? c : nil
    }
    /// The commit this process was started from. Read once, at launch (see main.swift).
    static let runningCommit = installedCommit()

    private(set) var state = State.idle {
        didSet { onChange?(state) }
    }
    /// main thread
    var onChange: ((State) -> Void)?
    /// The new version is installed: quit and open it. main thread
    var restart: (() -> Void)?
    /// Asks before replacing a build GitHub doesn't know. main thread
    var confirmReplace: (() -> Bool)?

    /// main thread
    func run() {
        guard !state.busy else { return }
        state = .checking
        Updater.check { result in
            DispatchQueue.main.async { self.checked(result) }
        }
    }

    /// The last answer was seen: a new look at the panel starts afresh (an error stays until the next try).
    func panelOpened() {
        if state == .upToDate { state = .idle }
    }

    private func checked(_ result: Check) {
        switch result {
        case .failed(let why):
            fail(why)
        case .upToDate where Updater.installedCommit() != Updater.runningCommit:
            // ./build.sh already installed it while this one was running.
            finish()
        case .upToDate:
            Log.info("Updates: already the latest version")
            state = .upToDate
        case .available(let titles):
            Log.info("Updates: new on GitHub: \(titles.isEmpty ? "changes" : titles.joined(separator: " | "))")
            install()
        case .unknownBuild:
            if confirmReplace?() ?? true { install() } else { state = .idle }
        }
    }

    private func install() {
        state = .working("Downloading the update…")
        DispatchQueue.global(qos: .userInitiated).async {
            try? FileManager.default.createDirectory(at: Updater.logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: Updater.logFile.path, contents: nil) // one update per log
            guard Updater.sh("xcode-select -p") else {
                return self.failLater("Updating needs Apple's Command Line Tools: run xcode-select --install in Terminal.")
            }
            guard Updater.sh(Updater.download, [Updater.source.path, "https://github.com/\(Updater.repo).git"]) else {
                return self.failLater("The update couldn't be downloaded. Details are in the update log.")
            }
            DispatchQueue.main.async { self.state = .working("Building the update… (a minute or two)") }
            guard Updater.sh("cd \"$1\" && ./build.sh --helper-only", [Updater.source.path]) else {
                return self.failLater("The update couldn't be built, so this version stays. Details are in the update log.")
            }
            DispatchQueue.main.async { self.finish() }
        }
    }

    private func finish() {
        Log.info("Updates: version \(Updater.installedCommit()?.prefix(7) ?? "?") is installed, restarting")
        state = .working("Restarting…")
        restart?()
    }

    private func failLater(_ why: String) { DispatchQueue.main.async { self.fail(why) } }

    private func fail(_ why: String) {
        Log.warn("Updates: \(why)")
        state = .failed(why)
    }

    // MARK: GitHub

    /// Does main have commits the installed version lacks? Sends nothing but that commit's ID. Calls back on any thread.
    static func check(_ done: @escaping (Check) -> Void) {
        guard let mine = installedCommit() else { return done(.unknownBuild) }
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/compare/\(mine)...main")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("MacPocket", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error { return done(.failed("GitHub can't be reached: \(error.localizedDescription)")) }
            done(read(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()))
        }.resume()
    }

    /// GitHub's answer about main compared with the installed commit.
    static func read(status: Int, _ data: Data) -> Check {
        switch status {
        case 200: break
        case 404: return .unknownBuild
        case 403, 429: return .failed("GitHub is limiting requests from this network. Try again in an hour.")
        default: return .failed("GitHub answered with an error (\(status)). Try again later.")
        }
        guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let how = m["status"] as? String else {
            return .failed("GitHub's answer couldn't be read. Try again later.")
        }
        // behind: a branch that has all of main and more. diverged: main moved on (or the branch was squashed into it).
        guard how == "ahead" || how == "diverged" else { return .upToDate }
        let titles = ((m["commits"] as? [[String: Any]]) ?? []).reversed().compactMap { c -> String? in
            guard let text = (c["commit"] as? [String: Any])?["message"] as? String else { return nil }
            let lines = text.split(separator: "\n").map(String.init)
            return lines.first?.hasPrefix("Merge pull request #") == true ? lines.dropFirst().first ?? lines[0] : nil
        }
        return .available(titles)
    }

    // MARK: Commands

    /// $1 the folder, $2 the repository. Fetches just the newest commit; a folder that's no use is made again.
    private static let download = #"""
        src="${1:?}"
        export GIT_TERMINAL_PROMPT=0 GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=30
        if [ -d "$src/.git" ] && git -C "$src" fetch --depth 1 "$2" main && git -C "$src" checkout -q -f --detach FETCH_HEAD; then exit 0; fi
        rm -rf "$src" && mkdir -p "$(dirname "$src")" && git clone --depth 1 --branch main "$2" "$src"
        """#

    /// Runs a shell script to its end, with its output in the update log. Not on the main thread.
    private static func sh(_ script: String, _ args: [String] = []) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script, "macpocket-update"] + args
        var env = ProcessInfo.processInfo.environment
        env["NANO_LAUNCHER_APP"] = nil
        // Apps start with a bare PATH: where Homebrew puts Go (build.sh uses it for the built-in Tailscale).
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let log = try? FileHandle(forWritingTo: logFile)
        _ = try? log?.seekToEnd()
        p.standardOutput = log ?? FileHandle.nullDevice
        p.standardError = log ?? FileHandle.nullDevice
        defer { try? log?.close() }
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    // MARK: --update

    /// `MacPocket --update` in Terminal: the same without the menu (and without restarting the app).
    static func runInTerminal() -> Never {
        let u = Updater()
        u.onChange = { s in
            switch s {
            case .idle: break
            case .checking: print("Checking for updates…")
            case .working(let what): print(what)
            case .upToDate: print("MacPocket is up to date (\(installedCommit()?.prefix(7) ?? "?"))."); exit(0)
            case .failed(let why): print("\(why)\n\(logFile.path)"); exit(1)
            }
        }
        u.restart = { print("Installed \(installedCommit()?.prefix(7) ?? "?"). Quit and open MacPocket to use it."); exit(0) }
        u.run()
        RunLoop.main.run()
        exit(1)
    }

    /// Part of --selftest-auth's run: reading GitHub's answers.
    static func selfTest(_ check: (String, Bool) -> Void) {
        func answer(_ status: String, _ messages: [String] = []) -> Data {
            try! JSONSerialization.data(withJSONObject: ["status": status, "commits": messages.map { ["commit": ["message": $0]] }])
        }
        check("update: same commit", read(status: 200, answer("identical")) == .upToDate)
        check("update: unmerged branch is ahead of main", read(status: 200, answer("behind")) == .upToDate)
        check("update: merged pull requests, newest first",
              read(status: 200, answer("ahead", ["Merge pull request #1 from a/b\n\nFirst", "A commit", "Merge pull request #2 from a/c\n\nSecond"]))
                == .available(["Second", "First"]))
        check("update: squashed branch", read(status: 200, answer("diverged", ["Title (#3)"])) == .available([]))
        check("update: a commit GitHub doesn't have", read(status: 404, Data()) == .unknownBuild)
        if case .failed = read(status: 200, Data("?".utf8)) { check("update: unreadable answer", true) } else { check("update: unreadable answer", false) }
    }
}
