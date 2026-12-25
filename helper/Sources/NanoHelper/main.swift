import AppKit

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

let options = Options.parse(Array(CommandLine.arguments.dropFirst()))
Log.verbose = options.verbose

if CommandLine.arguments.contains("--selftest-auth") {
    exit(AuthSelfTest.run() ? 0 : 1)
}

let app = NSApplication.shared
let core = NanoCore(options: options)

// Clean shutdown on Ctrl-C / kill: release any held keys or mouse buttons first.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        // Asked to quit (Duo Mac.app quitting, the installer, pkill): not a crash, so it stays closed.
        Watchdog.markCleanExit()
        core.shutdown()
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

// Takes the Duo display through what a phone does with it (made, mirrored, turned, resized, removed), off the
// main thread like the app does, and reports what macOS did with it. The Mac's screens flicker meanwhile.
if CommandLine.arguments.contains("--nano-selftest") {
    var ok = true
    func report(_ label: String) {
        print("— \(label)")
        for id in DisplayInfo.onlineDisplays() {
            let m = CGDisplayCopyDisplayMode(id)
            print(String(format: "  display %u  bounds %@  mode %dx%d pt / %dx%d px  main=%d builtin=%d mirrors=%u",
                         id, NSStringFromRect(CGDisplayBounds(id)), m?.width ?? 0, m?.height ?? 0,
                         m?.pixelWidth ?? 0, m?.pixelHeight ?? 0, CGDisplayIsMain(id), CGDisplayIsBuiltin(id),
                         CGDisplayMirrorsDisplay(id)))
        }
    }
    let nd = NanoDisplay()
    var finished = false
    nd.queue.async {
        func step(_ label: String, _ body: () -> Bool) {
            let t = Date()
            let good = body()
            if !good { ok = false }
            print("\(good ? "ok  " : "FAIL") \(label) (\(Int(Date().timeIntervalSince(t) * 1000)) ms)")
        }
        let before = DisplayInfo.onlineDisplays().count
        report("before")
        func mirrors() -> Bool { DisplayInfo.onlineDisplays().allSatisfy { $0 == nd.displayID || CGDisplayMirrorsDisplay($0) == nd.displayID } }
        step("created and mirrored") {
            nd.ensure(width: 1280, height: 910, mirror: true) != nil && nd.mirrorAllDisplays() && !nd.stalled && mirrors()
        }
        print("     sharp: \(nd.isRetina)")
        report("mirroring")
        step("another shape") { nd.ensure(width: 1280, height: 800, mirror: true) != nil && nd.mirrorAllDisplays() && mirrors() }
        step("a shape it has") { nd.ensure(width: 1280, height: 910, mirror: true) != nil && nd.mirrorAllDisplays() && mirrors() }
        step("another size") { nd.ensure(width: 1400, height: 1000, mirror: true) != nil && nd.mirrorAllDisplays() && !nd.stalled && mirrors() }
        report("another size")
        step("removed") {
            nd.destroy()
            NanoDisplay.pause(2)
            return DisplayInfo.onlineDisplays().count == before
        }
        report("after")
        DispatchQueue.main.async { finished = true }
    }
    // The main thread stays free all along.
    var last = Date(), longest: TimeInterval = 0
    while !finished {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        longest = max(longest, Date().timeIntervalSince(last))
        last = Date()
    }
    print("main thread: longest wait \(Int(longest * 1000)) ms")
    exit(ok && longest < 1 ? 0 : 1)
}

if CommandLine.arguments.contains("--flood") { Flood.run() }
if let i = CommandLine.arguments.firstIndex(of: "--stress") {
    Stress.run(CommandLine.arguments[i + 1], seconds: Double(CommandLine.arguments[i + 2])!, floods: Int(CommandLine.arguments[i + 3])!)
}

if let path = options.snapshotUI {
    UISnapshot.render(core: core, to: path)
    exit(0)
}

// Keep a single MacPocket helper per port: if a healthy copy is already running, bring it forward
// and exit cleanly; if an old copy is wedged, clean it up so this instance takes over port 8890.
let instanceLock: InstanceLock?
switch InstanceLock.acquire(dir: core.store.dir, port: core.port, headless: options.headless) {
case .acquired(let lock):
    instanceLock = lock
case .alreadyRunning:
    exit(0)
case .unavailable:
    instanceLock = nil
}
_ = instanceLock

// Started by Duo Mac.app (not a test run): open it again if the helper crashes. (At login, Login Items opens it.)
if ProcessInfo.processInfo.environment["NANO_LAUNCHER_APP"] != nil {
    Watchdog.start()
    LoginItem.removeOldAgent()
}

let delegate = AppDelegate(core: core, headless: options.headless)
app.delegate = delegate
app.setActivationPolicy(options.headless ? .prohibited : .regular)
app.run()
