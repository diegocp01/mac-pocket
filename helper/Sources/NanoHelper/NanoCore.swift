import AppKit
import Carbon
import ApplicationServices
import IOKit.pwr_mgt
import IOKit.ps
import Network

/// Ties everything together: web server, current phone session, screen source, input and UI state.
final class NanoCore {
    let options: Options
    let store: ConfigStore
    let mac = MacInfo.current()
    let model = AppModel()
    let server: HTTPServer
    let source: FrameSource
    let injector: InputInjector
    let webRoot: URL
    let appIcon: NSImage?
    let microphone = Microphone()
    let speakers = MacSpeakers()
    let sameNetwork: LocalMode // local mode (same Wi-Fi or hotspot); `localMode` below is the testing setup
    private let pointerLook = MacPointer() // main thread

    private let configLock = NSLock()
    private var _config: NanoConfig
    var config: NanoConfig {
        configLock.lock(); defer { configLock.unlock() }
        return _config
    }

    private var keymap: KeymapInfo
    private var displays: [DisplayInfo] = []
    private var session: Session?            // net queue: the phone in control (has said hello)
    private var pending: [ObjectIdentifier: Session] = [:]  // net queue: connected, not yet said hello
    private let sinkLock = NSLock()
    private weak var sink: Session?          // receives captured frames
    private var awakeID: IOPMAssertionID = 0 // main thread
    private var awakeHeld = false
    private var reachID: IOPMAssertionID = 0 // main thread
    private var reachHeld = false
    private var lockScreenID: IOPMAssertionID = 0 // main thread
    private var captureRestarts: [Date] = []  // net queue
    private var captureStartedAt = Date.distantPast // net queue
    private var timers: [Timer] = []
    private var askedForScreen = false
    private var statTicks = 0                // net queue
    private var lastCaptured = 0
    private var lastSeen: [String: Date] = [:]  // net queue: device → when its last session ended
    let nano = NanoDisplay()                 // display queue (nano.queue), never the main thread
    let clipboard = ClipboardSync()          // main thread
    private var nanoTeardown: DispatchWorkItem?  // main thread
    /// When macOS last stalled setting up the Duo display: it's left alone for a while after that.
    private var nanoStalledAt = Date.distantPast  // display queue
    private var nanoRemade = false                // net queue: the Duo display was just made again after it couldn't be captured
    /// The phone in control is in Remote mode: the pointer roams the whole desktop (main thread).
    private var remoteMode = false

    private(set) var auth: AuthManager!      // net queue
    /// For the Mac's picture and the local-mode profile: only phones that have unlocked get links with it.
    private let fileKey = Crypto.randomToken(16)
    /// Whether this app holds its port (nil until the listener says). main thread
    private var listenerOK: Bool?
    let tailscale = Tailscale()
    private var tsStatus = Tailscale.Status()   // main thread
    private var tsRefreshing = false
    private var tsLastRefresh = Date.distantPast
    /// The window shows a pairing request: bring it forward (set by the app delegate). main thread
    var onPairingRequest: (() -> Void)?

    /// No input for this long ends the session; unlocking again needs passkey.
    static let idleLimit: TimeInterval = 30 * 60
    /// …unless something plays (sound, a video): then this long without a touch.
    static let mediaIdleLimit: TimeInterval = 4 * 3600

    /// Testing on this Mac (test pattern, or --lan): no Tailscale, plain http.
    var localMode: Bool { options.testPattern || options.lan }

    init(options: Options) {
        self.options = options
        store = ConfigStore(dir: options.configDir)
        _config = store.load()
        webRoot = WebRoot.locate(override: options.webRoot)
        appIcon = NSImage(contentsOf: webRoot.appendingPathComponent("icon-mac.png"))
        let src: FrameSource = options.testPattern ? TestPatternSource() : ScreenSource(displayIndex: options.displayIndex)
        source = src
        injector = InputInjector(dryRun: options.dryRun || options.testPattern, bounds: src.info.bounds)
        keymap = Keymap.current()
        server = HTTPServer(port: options.port ?? _config.port, localhostOnly: !options.lan, webRoot: webRoot)
        sameNetwork = LocalMode(port: (options.port ?? _config.port) + 2, configDir: store.dir, netQueue: server.queue)
        (src as? TestPatternSource)?.injector = injector
        installKeymap(keymap)
        source.onFrame = { [weak self] pb in self?.deliver(pb) }
        source.onAudio = { [weak self] sb in
            guard let self else { return }
            self.sinkLock.lock()
            let s = self.sink
            self.sinkLock.unlock()
            s?.ingest(audio: sb)
        }
        source.onError = { [weak self] err in self?.captureFailed(err, at: Date()) }
        auth = AuthManager(core: self, dir: store.dir)
    }

    // MARK: Lifecycle

    func start() {
        applyBuiltinTailscale()
        server.onWebSocket = { [weak self] ws, headers in self?.attach(ws, headers: headers) }
        server.onState = { [weak self] ok, err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.model.serverError = ok ? nil : err
                // Something else holds the port: never publish it as this Mac (Tailscale would forward the
                // phone to whatever answers there).
                guard self.listenerOK != ok else { return }
                self.listenerOK = ok
                self.applyBuiltinTailscale()
                self.tsLastRefresh = .distantPast
                self.refreshTailscale()
            }
        }
        server.start()
        // Local mode: the same connection straight over the Wi-Fi or hotspot (LocalMode).
        sameNetwork.onWebSocket = { [weak self] ws, headers in self?.attach(ws, headers: headers) }
        if options.testPattern { sameNetwork.origins = ["http://localhost:\(port)"] }
        server.dynamicFile = { [weak self] path, query in
            guard let self else { return nil }
            if path == "/build.json" { return (self.server.buildManifest(), "application/json") }
            // These only for the phone in use: the link (with its key) comes in the config, after unlocking.
            guard query["k"] == self.fileKey else { return nil }
            if path == "/mac-picture.png" { return MacInfo.picture.map { ($0, "image/png") } }
            guard path == "/macpocket-local.mobileconfig" || path == "/duo-mac-local.mobileconfig", let p = self.sameNetwork.profile() else { return nil }
            return (p, "application/x-apple-aspen-config")
        }
        sameNetwork.start()
        microphone.guardDefaultInput()
        Log.info("Serving the web app from \(webRoot.path)")
        if injector.dryRun { Log.info("Dry run: input is logged, not sent to macOS") }
        if options.lan { Log.warn("--lan: answering the local network over plain http (testing only)") }
        server.queue.async { self.devicesChanged() }
        DispatchQueue.main.async {
            self.refreshModel()
            self.startTimers()
            self.updateReachable()
            self.refreshTailscale()
        }
        // Resolution changes, displays plugged in, mirroring kicking in: keep geometry current.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            // Straight on the main thread: by way of the network queue, that queue (the phone's touches and
            // acks) stood still for as long as the main thread was busy.
            DispatchQueue.main.async {
                guard let self else { return }
                self.source.refreshInfo()
                self.updatePointerArea()
            }
        }
    }

    private var shuttingDown = false

    func retryServer() {
        server.retryNow()
    }

    func shutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        injector.releaseAll()
        let done = DispatchSemaphore(value: 0)
        server.queue.async {
            // Close the active phone session and stop listening on port 8890 immediately, before
            // anything slower runs (Tailscale, capture), so a quick relaunch never hits EADDRINUSE.
            self.session?.ws.close(code: 1001)
            self.session = nil
            self.server.stopOnQueue()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.5)
        sameNetwork.stop()
        source.stop()
        microphone.stop()
        speakers.mute(false)
        setAwake(false)
        if lockScreenID != 0 { IOPMAssertionRelease(lockScreenID) }
        // Bounded: with macOS stuck in a display change, quitting still works (the Duo display belongs to
        // this process, so it goes with it).
        let restored = DispatchSemaphore(value: 0)
        nano.queue.async { [nano] in
            nano.destroy()
            restored.signal()
        }
        if restored.wait(timeout: .now() + 1.5) == .timedOut { Log.warn("macOS is slow to remove the Duo display: quitting anyway") }
        // Nothing answers at the Mac's Tailscale address while the app isn't running, bounded so
        // quitting can never hang behind an in-flight Tailscale check.
        if !localMode { tailscale.stopServing(port: port, wait: true, maxWait: 2.5) }
        builtinTailnet?.stop()
    }

    private func startTimers() {
        timers.append(Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshPermissions()
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.keepDisplayOnWithLidClosed()
        })
        // Copy on one, paste on the other (Clipboard.swift).
        clipboard.send = { [weak self] m in self?.server.queue.async { self?.session?.send(m) } }
        // The keyboard language changed (fn on the phone, or on the Mac): new key labels for the phone.
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.keymap = Keymap.current()
            self.installKeymap(self.keymap)
            let json = self.keymap.json, name = Keymap.currentSourceName
            self.model.keyboardLayout = self.keymap.layoutName + (self.keymap.iso ? " · ISO" : "")
            self.server.queue.async { self.session?.send(["t": "keymap", "keyboard": json, "name": name]) }
        }
        // The app in front: the phone shows its keys (web/js/appkeys.js).
        noteFrontApp(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                                                          queue: .main) { [weak self] n in
            guard let self, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  self.noteFrontApp(app) else { return }
            let m = self.frontApp
            self.server.queue.async { self.session?.send(["t": "app", "app": m]) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            self?.screensAsleep = true
            self?.keepLockScreenOn(wake: true)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            self?.screensAsleep = false
            self?.screensWokeAt = Date()
        }
        // What changes Tailscale's state: another network, the Mac waking. (Checked now and then as well, below.)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in self?.recheckTailscale(after: 2) }
        networkMonitor.pathUpdateHandler = { [weak self] _ in self?.recheckTailscale(after: 2) }
        networkMonitor.start(queue: .main)
        timers.append(Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            guard let self, !self.tsRefreshing, !self.tsProbing else { return }
            let healthy = self.tsStatus.phase == .ready && self.tsStatus.reachable
            if Date().timeIntervalSince(self.tsLastRefresh) >= (healthy ? NanoCore.tailscaleFullCheck : 4) {
                self.refreshTailscale()
            } else if healthy, Date().timeIntervalSince(max(self.tsLastProbe, self.tsLastRefresh)) >= NanoCore.tailscaleProbe {
                self.probeTailscale()
            }
        })
        // Lets macOS run them together with other wake-ups.
        for t in timers { t.tolerance = t.timeInterval * 0.2 }
    }

    /// While it works: one request through Tailscale every 30 s, which notices any failure that keeps the phone
    /// out. The full check starts three `tailscale` commands, so it runs when that request fails, and
    /// otherwise only now and then (for the account and the list of phones).
    private static let tailscaleProbe: TimeInterval = 30
    private static let tailscaleFullCheck: TimeInterval = 240
    private var tsLastProbe = Date.distantPast   // main thread
    private var tsProbing = false                // main thread

    /// main thread
    private func probeTailscale() {
        guard !localMode, let host = tsStatus.dnsName else { return }
        tsProbing = true
        tailscale.answers(host: host) { [weak self] ok in
            guard let self else { return }
            self.tsProbing = false
            self.tsLastProbe = Date()
            guard !ok else { return }
            Log.info("Tailscale: no answer through it, checking")
            self.refreshTailscale()
        }
    }

    private let networkMonitor = NWPathMonitor() // main thread
    private var tsRecheck: DispatchWorkItem?     // main thread
    private var tsAgain = false                  // main thread: asked to check while a check was running

    /// main thread: check Tailscale soon, once for several reasons at the same time.
    private func recheckTailscale(after delay: TimeInterval) {
        tsRecheck?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshTailscale() }
        tsRecheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// main thread: the menu bar panel opened. Check, unless that was just done.
    func panelOpened() {
        refreshModel()
        if Date().timeIntervalSince(tsLastRefresh) > 10 { refreshTailscale() }
    }

    private var sessionTimers: [Timer] = []      // main thread

    /// net queue: a phone connected or left. The timers that only serve connections run only while there are any.
    private func sessionsChanged() {
        let busy = session != nil || !pending.isEmpty
        DispatchQueue.main.async {
            guard busy != !self.sessionTimers.isEmpty else { return }
            if busy {
                self.sessionTimers = [
                    Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                        self?.tickStats()
                        self?.keepLockScreenOn()
                    },
                    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.clipboard.tick() },
                ]
            } else {
                self.sessionTimers.forEach { $0.invalidate() }
                self.sessionTimers = []
                self.keepLockScreenOn() // lets go of the lock screen's display
            }
        }
    }

    // MARK: Pairing link and Tailscale

    var port: UInt16 { server.port }

    /// The link in the QR code; nil until Tailscale is ready (or while connections are off).
    func pairingURL() -> String? {
        let code = config.pairCode
        if options.testPattern { return "http://localhost:\(port)/?pair=\(code)" }
        if options.lan { return "http://\(mac.localHostName).local:\(port)/?pair=\(code)" }
        guard config.allowConnections, tsStatus.phase == .ready, let host = tsStatus.dnsName else { return nil }
        return "https://\(host)/?pair=\(code)"
    }

    /// main thread
    func refreshTailscale() {
        guard !localMode else { return }
        // One is running, and may have looked before whatever this is about: look again after it.
        guard !tsRefreshing else { tsAgain = true; return }
        tsRefreshing = true
        tsAgain = false
        tailscale.refresh(port: port, wantServe: config.allowConnections && listenerOK != false, previous: tsStatus) { [weak self] st in
            guard let self else { return }
            self.tsRefreshing = false
            self.tsLastRefresh = Date()
            if st.phase != self.tsStatus.phase || st.serving != self.tsStatus.serving {
                Log.info("Tailscale: \(st.phase)\(st.dnsName.map { " · \($0)" } ?? "")\(st.serving ? " · serving" : "")\(st.reachable ? " · reachable" : "")")
            }
            // Built-in Tailscale waiting to be signed in: open the sign-in page once, right away.
            if self.config.builtinTailscale, st.phase == .needsLogin, let u = st.authURL, u != self.openedLogin {
                self.openedLogin = u
                if let url = URL(string: u) { NSWorkspace.shared.open(url) }
            }
            if st != self.tsStatus {
                self.tsStatus = st
                self.refreshModel()
            }
            if self.tsAgain { self.recheckTailscale(after: 0.5) }
        }
    }

    func updateConfig(_ change: (inout NanoConfig) -> Void) {
        configLock.lock()
        change(&_config)
        let c = _config
        configLock.unlock()
        store.save(c)
    }

    /// A new pairing code: the old QR code can't start a pairing any more. Paired phones keep working.
    func resetPairing() {
        updateConfig { $0.pairCode = ConfigStore.newPairCode() }
        server.queue.async { self.auth.cancelPairing() }
        DispatchQueue.main.async { self.refreshModel() }
        Log.info("New pairing code created; the old QR code no longer works")
    }

    func printBanner() {
        guard let u = pairingURL() else {
            print("\n  MacPocket is waiting for Tailscale (sign in and turn on HTTPS), then shows a QR code.\n")
            return
        }
        print("")
        print(QR.terminal(QR.modules(u)))
        print("  MacPocket is ready. Scan the code with your iPhone's Camera, or open:")
        print("    \(u)")
        print("  Pairing code: \(ConfigStore.formatted(config.pairCode))")
        if options.testPattern { print("  (test pattern — nothing on this Mac is shown or controlled)") }
        else if injector.dryRun { print("  (dry run — input is only logged)") }
        print("")
    }

    // MARK: Security (see Auth.swift)

    /// net queue
    func closeSessions(where match: (Session) -> Bool, code: UInt16, message: [String: Any]?) {
        var all = Array(pending.values)
        if let s = session { all.append(s) }
        for s in all where match(s) {
            if let message { s.send(message) }
            s.ws.close(code: code)
            detach(s)
        }
    }

    /// net queue
    func showPairingRequest(_ r: AuthManager.PairRequest) {
        let prompt = PairingPrompt(id: r.id, name: r.name, from: r.from, match: r.match)
        DispatchQueue.main.async {
            let isNew = self.model.pairing?.id != prompt.id
            self.model.pairing = prompt
            if isNew {
                NSSound(named: "Ping")?.play()
                self.onPairingRequest?()
            }
        }
    }

    func clearPairingRequest() {
        DispatchQueue.main.async { self.model.pairing = nil }
    }

    /// main thread: the window's Allow / Deny
    func answerPairing(_ id: UUID, allow: Bool) {
        server.queue.async { self.auth.resolvePairing(id, allow: allow) }
    }

    /// main thread
    func removeDevice(_ id: String) {
        server.queue.async { self.auth.removeDevice(id) }
    }

    /// net queue: publishes the paired devices to the window
    func devicesChanged() {
        let day = DateFormatter()
        day.dateFormat = "d MMM"
        let time = DateFormatter()
        time.dateFormat = "d MMM, HH:mm"
        let rows = auth.store.devices.map { d -> DeviceRow in
            var parts: [String] = []
            let unlock = [d.passkey != nil ? "Passkey" : nil, d.pin != nil ? "PIN" : nil].compactMap { $0 }
            parts.append(unlock.isEmpty ? "No unlock method" : unlock.joined(separator: " + "))
            if let until = d.pinLockedUntil, until > Date() { parts.append("PIN paused after wrong tries") }
            parts.append("added \(day.string(from: d.addedAt))")
            if let seen = d.lastSeenAt { parts.append("last unlocked \(time.string(from: seen))") }
            return DeviceRow(id: d.id, name: d.name, detail: parts.joined(separator: " · "))
        }
        DispatchQueue.main.async { self.model.devices = rows }
    }

    /// main thread
    func setAllowConnections(_ on: Bool) {
        updateConfig { $0.allowConnections = on }
        if !on {
            server.queue.async {
                self.auth.cancelPairing()
                self.auth.revokeAllTickets()
                self.closeSessions(where: { _ in true }, code: 4004, message: ["t": "auth-fail", "reason": "off"])
            }
            auth.log.add("iPhone connections turned off on the Mac")
        } else {
            auth.log.add("iPhone connections turned on")
        }
        applyBuiltinTailscale()
        updateReachable()
        refreshModel()
        tsLastRefresh = .distantPast
        refreshTailscale()
    }

    // MARK: Tailscale built in (BuiltinTailnet.swift) or the Tailscale app

    private var builtinTailnet: BuiltinTailnet?
    private var openedLogin: String?

    /// main thread: start or stop the built-in device to match the settings.
    private func applyBuiltinTailscale() {
        let want = config.builtinTailscale && config.allowConnections && listenerOK != false && !localMode && !options.testPattern
        if want {
            if builtinTailnet == nil { builtinTailnet = BuiltinTailnet(configDir: store.dir, port: port) }
            builtinTailnet?.start()
            tailscale.builtin = builtinTailnet
        } else {
            builtinTailnet?.stop()
            tailscale.builtin = config.builtinTailscale ? builtinTailnet : nil
        }
    }

    /// main thread
    func setBuiltinTailscale(_ on: Bool) {
        updateConfig { $0.builtinTailscale = on }
        Log.info(on ? "Tailscale: built in (the Tailscale app isn't needed)" : "Tailscale: through the Tailscale app")
        applyBuiltinTailscale()
        tsStatus = Tailscale.Status()
        refreshModel()
        tsLastRefresh = .distantPast
        refreshTailscale()
    }

    /// The page's addresses the Mac answers on the local network: its Tailscale address now, and the
    /// ones it had before (the Tailscale app's, the built-in one's), so a phone opened at either works.
    private func knownOrigins() -> [String] {
        let key = "knownTailscaleNames"
        var names = UserDefaults.standard.stringArray(forKey: key) ?? []
        if let n = tsStatus.dnsName, !names.contains(n) {
            names.insert(n, at: 0)
            names = Array(names.prefix(3))
            UserDefaults.standard.set(names, forKey: key)
        }
        if let n = tsStatus.dnsName, let i = names.firstIndex(of: n), i > 0 { names.remove(at: i); names.insert(n, at: 0) }
        return names.map { "https://\($0)" }
    }

    /// main thread
    func setStayReachable(_ on: Bool) {
        updateConfig { $0.stayReachable = on }
        updateReachable()
        refreshModel()
    }

    /// While on, the Mac doesn't sleep by itself (the display still may), so the iPhone can reach it. main thread
    private func updateReachable() {
        // Never with the lid closed on battery: that's a Mac in a bag, and keeping it awake there
        // cooks it (2026-11-21). macOS's own clamshell sleep must win.
        let want = config.stayReachable && config.allowConnections && !localMode
            && !(NanoCore.lidClosed() && !NanoCore.onACPower())
        if want && !reachHeld {
            reachHeld = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                    "MacPocket: reachable from your iPhone" as CFString,
                                                    &reachID) == kIOReturnSuccess
        } else if !want && reachHeld {
            IOPMAssertionRelease(reachID)
            reachHeld = false
        }
    }

    // MARK: Sessions (net queue)

    /// A new connection waits in `pending` until it says hello; only then does it take over.
    /// (Connection attempts the phone already gave up on can still arrive late — they must not
    /// kick the live one.)
    private func attach(_ ws: WebSocketConnection, headers: [String: String]) {
        let peer = PeerInfo(headers: headers, socketRemote: ws.remote)
        let s = Session(core: self, ws: ws, userAgent: headers["user-agent"] ?? "", peer: peer)
        // Only a few connections may wait to sign in at once (each holds a buffer): the oldest one goes.
        let waiting = pending.values.filter { !$0.isAuthed }
        if waiting.count >= 8, let oldest = waiting.min(by: { $0.createdAt < $1.createdAt }) {
            oldest.ws.close()
            detach(oldest)
        }
        pending[ObjectIdentifier(s)] = s
        sessionsChanged()
        ws.onText = { [weak s] text in s?.handle(text: text) }
        ws.onBinary = { [weak s] data in s?.handle(binary: data) }
        ws.onClose = { [weak self, weak s] in
            guard let self, let s else { return }
            self.detach(s)
        }
        // build: which version of the web app this Mac serves (the phone's stored copy updates itself if older).
        s.send(["t": "welcome", "mac": mac.computerName, "build": server.build])
        if let b = PhoneBrowser(userAgent: headers["user-agent"] ?? "") {
            DispatchQueue.main.async { self.model.phoneBrowser = b }
        }
        Log.debug("Connection from \(peer.description)")
    }

    func isActive(_ s: Session) -> Bool { session === s }

    private func detach(_ s: Session) {
        defer { sessionsChanged() }
        s.end()
        auth.sessionGone(s)
        pending.removeValue(forKey: ObjectIdentifier(s))
        guard session === s else { return }
        session = nil
        setPhoneHere(false)
        DispatchQueue.main.async { self.clipboard.enabled = false }
        s.pointerEcho.stop()
        setSink(nil)
        source.stop()
        injector.releaseAll()
        if let id = s.deviceID { lastSeen[id] = Date() }
        Log.info("📱 \(s.clientName) disconnected")
        DispatchQueue.main.async {
            self.setMicrophone(false)
            self.speakers.mute(false)
            self.pointerLook.stop()
            self.scheduleNanoTeardown()
            self.setAwake(false)
            self.model.connected = false
            self.model.fps = 0
            self.model.kbps = 0
        }
    }

    private func setSink(_ s: Session?) {
        sinkLock.lock()
        sink = s
        sinkLock.unlock()
    }

    private func deliver(_ pb: CVPixelBuffer) {
        sinkLock.lock()
        let s = sink
        sinkLock.unlock()
        s?.ingest(pb)
    }

    /// The phone said hello: it takes control, gets a description of the Mac, and capture starts.
    /// `reshape`: the phone picked a desktop size (or this is the first hello), so the Duo display
    /// may change shape. Rotation and quality changes never reshape it.
    ///
    /// Waking the screens and setting up the Duo display can take seconds. That happens on the display
    /// queue, so the main thread and this (network) queue keep going, with the phone's input, acks and pings;
    /// before, they waited, and the late acks read as a slow network and cut the quality. net queue
    /// `picked`: someone just chose this Duo display, so it's tried even soon after macOS got stuck.
    func startStreaming(for s: Session, reshape: Bool = true, picked: Bool = false) {
        guard s.isAuthed else { return }
        if session !== s {
            guard pending.removeValue(forKey: ObjectIdentifier(s)) != nil else { return }
            if let old = session {
                Log.info("\(s.clientName) took over from the previous connection")
                old.kick()
                detach(old)
            }
            session = s
            Log.info("📱 \(s.clientName) connected from \(s.peer.description)")
            // Ask a moment later: the peer-to-peer path may still be setting up.
            if s.peer.viaTailscale { watchPath(of: s, after: 4) }
            if options.relayed { s.setRelayed(true) }
            // Tell whoever is at the Mac — but not again for a quick reconnect (fold, network change).
            let recent = s.deviceID.flatMap { lastSeen[$0] }.map { Date().timeIntervalSince($0) < 120 } ?? false
            let who = s.clientName, from = s.peer.local ? "on the same network" : s.peer.viaTailscale ? "through Tailscale" : "from this Mac"
            s.pointerEcho.start()
            DispatchQueue.main.async {
                self.pointerLook.start { [weak self, weak s] m in
                    self?.server.queue.async { s?.send(m) }
                }
                self.model.connected = true
                self.model.clientName = "\(s.clientName) · \(s.peer.description)"
                if !recent && !self.options.headless {
                    HUD.show(title: "\(who) is controlling this Mac", detail: "Connected \(from). End it from the MacPocket window or menu.")
                    NSSound(named: "Glass")?.play()
                }
            }
        }
        requestLock.lock()
        phoneHere = true
        latestRequest += 1
        let req = StreamRequest(id: latestRequest, reshape: reshape, picked: picked, nanoOn: s.nanoOn, nanoSize: s.nanoSize,
                                nanoPts: nanoPoints(for: s), fps: s.streamFPS, unlocked: NanoCore.unlockedForSure(),
                                remote: s.remote)
        requestLock.unlock()
        s.nanoWaitingForUnlock = false // tickStats asks again if it still has to wait
        displayQueue.async { [weak self, weak s] in
            guard let self, let s else { return }
            // Superseded by a newer start (the phone turned again): only the newest is carried out.
            self.requestLock.lock()
            let newest = self.latestRequest == req.id
            self.requestLock.unlock()
            guard newest else { return }
            let r = self.prepareDisplays(req, for: s)
            self.server.queue.async { self.finishStreaming(for: s, req, r) }
            // The phone left while this ran: its teardown may have found no Duo display to take down yet.
            if !self.isPhoneHere { DispatchQueue.main.async { if !self.isPhoneHere { self.scheduleNanoTeardown() } } }
        }
    }

    private var displayQueue: DispatchQueue { nano.queue }
    private let requestLock = NSLock()
    private var latestRequest = 0   // requestLock
    private var phoneHere = false   // requestLock: a phone is in control (so its Duo display stays)
    private var setupStep = 0       // requestLock: see watchSetup
    private var gaveUp = false      // requestLock

    private var isPhoneHere: Bool { requestLock.lock(); defer { requestLock.unlock() }; return phoneHere }
    private func setPhoneHere(_ on: Bool) { requestLock.lock(); phoneHere = on; requestLock.unlock() }

    /// A display change can't be cancelled once macOS has it, and it can hang (44 s once, 2026-12-24). If the
    /// step starting now isn't done in `setupLimit`, the phone gets the Mac's own screen meanwhile; the Duo
    /// display is taken down when macOS lets go (prepareDisplays). With the lid closed there's no other screen
    /// to show: the phone is told what it's waiting for. display queue
    private static let setupLimit: TimeInterval = 6
    private func watchSetup(_ req: StreamRequest, for s: Session, lidClosed: Bool = false) {
        requestLock.lock()
        setupStep += 1
        let step = setupStep
        requestLock.unlock()
        server.queue.asyncAfter(deadline: .now() + NanoCore.setupLimit) { [weak self, weak s] in
            guard let self else { return }
            self.requestLock.lock()
            let stuck = self.setupStep == step
            if stuck && !lidClosed { self.gaveUp = true }
            self.requestLock.unlock()
            guard stuck else { return }
            if lidClosed {
                Log.warn("macOS is slow to set up the Duo display with the lid closed")
                s?.send(["t": "notice", "level": "info", "code": "nano-slow",
                         "msg": "The Mac is taking a while to set up its screen. If nothing shows up, open its lid for a moment."])
                return
            }
            Log.warn("macOS is stuck setting up the Duo display: showing the Mac's own screen meanwhile")
            DispatchQueue.main.async {
                self.source.targetDisplayID = nil
                self.source.refreshInfo()
                self.updatePointerArea()
                self.server.queue.async {
                    guard let s else { return }
                    var r = DisplayResult()
                    r.nanoFailed = true
                    self.finishStreaming(for: s, req, r)
                }
            }
        }
    }

    /// display queue: the setup is over. True if it took so long that the phone was given the Mac's own screen.
    private func endSetup() -> Bool {
        requestLock.lock(); defer { requestLock.unlock() }
        setupStep += 1
        defer { gaveUp = false }
        return gaveUp
    }

    /// When macOS last got stuck setting up the Duo display. On 2026-12-24 its window server hung on itself while
    /// the Mac's screens started mirroring; macOS killed it after 40 s, which logs the user out. Nothing here
    /// can stop that once it has begun, so it isn't tried again for 10 minutes unless the phone picks a desktop
    /// size, also after logging in again (hence UserDefaults: this process doesn't survive it). display queue
    private static let hungKey = "duoDisplayHungAt", setupKey = "duoDisplaySetupAt"
    private static let hungPause: TimeInterval = 600
    private lazy var hungAt: Date = {
        guard !options.testPattern else { return .distantPast }
        let d = UserDefaults.standard
        // A setup that never finished: the app went down with the window server.
        if let began = d.object(forKey: NanoCore.setupKey) as? Date {
            d.removeObject(forKey: NanoCore.setupKey)
            Log.warn("The last Duo display setup never finished: leaving it alone for a while")
            d.set(began, forKey: NanoCore.hungKey)
        }
        return d.object(forKey: NanoCore.hungKey) as? Date ?? .distantPast
    }()
    private var simulatedHang = false            // display queue

    private func noteSetup(running: Bool) {
        guard !options.testPattern else { return }
        if running { UserDefaults.standard.set(Date(), forKey: NanoCore.setupKey) }
        else { UserDefaults.standard.removeObject(forKey: NanoCore.setupKey) }
    }

    private func noteHang() {
        hungAt = Date()
        if !options.testPattern { UserDefaults.standard.set(hungAt, forKey: NanoCore.hungKey) }
    }

    /// It works again: from here on it's kept through folds and turns as usual.
    private func noteSetupWorked() {
        guard hungAt != .distantPast else { return }
        hungAt = .distantPast
        if !options.testPattern { UserDefaults.standard.removeObject(forKey: NanoCore.hungKey) }
    }

    /// What a start asks for, read on the network queue (the session's fields belong to it).
    private struct StreamRequest {
        let id: Int
        let reshape: Bool
        let picked: Bool          // the phone just picked this Duo display (see startStreaming)
        let nanoOn: Bool
        let nanoSize: String
        let nanoPts: (w: Int, h: Int)
        let fps: Int
        let unlocked: Bool        // unlocked for sure (see unlockedForSure)
        let remote: Bool          // Remote mode: no video, no Duo display
    }

    /// What the display work did, for the network queue to finish with.
    private struct DisplayResult {
        var lidStalled = false
        var nanoFailed = false
        var nanoHung = false      // macOS got stuck on the Duo display a while ago: left alone
        var waitForUnlock = false
        var onDuo = false         // the phone gets the Duo display
    }

    /// display queue: wake the screens and set up (or take down) the Duo display.
    private func prepareDisplays(_ req: StreamRequest, for s: Session) -> DisplayResult {
        var r = DisplayResult()
        // A sleeping screen can't be captured (it shows up as "no display"): wake it, like touching the trackpad.
        if !NanoCore.lidClosed() {
            if NanoCore.wakeDisplays() { NanoCore.lastWake = Date() }
        } else {
            // Lid closed: the built-in screen stays off, but declared activity keeps the Mac (and the
            // Duo display about to show its lock screen) awake, as if someone touched the trackpad.
            var id: IOPMAssertionID = 0
            IOPMAssertionDeclareUserActivity("MacPocket: iPhone connected" as CFString, kIOPMUserActiveLocal, &id)
            NanoCore.nudgePointer()
            IOPMAssertionRelease(id)
        }
        // No Screen Recording permission yet: don't reshape the Mac's screen for nothing.
        // With the lid closed the Duo display is the only screen there is: try it again after 2 minutes
        // (each refused attempt freezes things for 10-20 s and drops the connection).
        let sinceStall = Date().timeIntervalSince(nanoStalledAt)
        r.lidStalled = NanoCore.lidClosed() && sinceStall < 120
        // Lid open: after the Duo display couldn't be captured, the Mac's own screen for a minute and a
        // half, unless the phone asks for a new shape (a layout or size change): then try again now.
        let stalled = r.lidStalled || (!NanoCore.lidClosed() && !req.reshape && sinceStall < 90)
        if r.lidStalled { return r } // nothing to capture, and touching the displays now would only freeze things again
        let hung = !NanoCore.lidClosed() && !req.picked && Date().timeIntervalSince(hungAt) < NanoCore.hungPause
        r.nanoHung = hung && req.nanoOn && !req.remote
        let wantNano = req.nanoOn && !req.remote && permissions().screen && !stalled && !hung
        var nanoPts = req.nanoPts
        // Keep the Duo display's shape unless the phone asked for a new one (a layout, size or orientation).
        if !req.reshape, let cur = nano.points {
            nanoPts = cur
        }
        let fps = req.fps
        if req.nanoOn && !req.remote { Log.info("Duo display request: \(req.nanoSize) → \(nanoPts.w)×\(nanoPts.h) at \(fps) fps\(req.reshape ? "" : " (shape kept)")") }
        var nanoFailed = false
        // Reconfiguring displays at the lock screen confuses macOS: wait until the Mac is unlocked
        // (the phone's keyboard can type the password); tickStats retries every second. Not with the
        // lid closed: the Mac's own screen is off for good then, so the Duo display is the only place
        // the lock screen can show.
        let lidClosed = NanoCore.lidClosed()
        // (Asked again here: waking the screens above took a while, and it may have been locked since.)
        let waitForUnlock = wantNano && !options.testPattern && !lidClosed && (!req.unlocked || NanoCore.screenIsLocked())
        if wantNano && lidClosed && NanoCore.screenIsLocked() { Log.info("Lid closed and Mac locked: the lock screen goes on the Duo display") }
        DispatchQueue.main.sync {
            self.nanoTeardown?.cancel()
            self.nanoTeardown = nil
        }
        // The display work itself: here, not on the main thread, which it would freeze (the window, the menu,
        // quitting) for as long as macOS takes.
        var target: CGDirectDisplayID?
        // A Duo display left from an earlier session that fell asleep (or went away) never wakes up,
        // and the Mac's own screens mirroring it stay black: replace it with a fresh one.
        // Not one made in the last minute, and only if it stays asleep for 3 s: right after the Mac's
        // screens start mirroring it, it can look asleep for a moment, and replacing it then left the
        // phone black and hung WindowServer (2026-11-27, with an external screen attached).
        if wantNano, !waitForUnlock, let old = nano.displayID,
           CGDisplayIsOnline(old) == 0
            || (Date().timeIntervalSince(nano.createdAt) > 60 && NanoCore.staysAsleep(old, for: 3)) {
            Log.info("The Duo display left from before is asleep: replacing it")
            source.stopAndWait(timeout: 1)
            nano.destroy(gently: true)
        }
        if waitForUnlock {
            // The Mac's own screen for now.
        } else if wantNano, let tp = source as? TestPatternSource {
            watchSetup(req, for: s)
            if options.simulate.contains("display-hang"), !simulatedHang {
                simulatedHang = true
                Thread.sleep(forTimeInterval: 9)
            }
            if endSetup() {
                noteHang()
            } else {
                DispatchQueue.main.sync { tp.nanoSize = CGSize(width: nanoPts.w, height: nanoPts.h) }
                target = 1
                noteSetupWorked()
            }
        } else if wantNano {
            nano.hz = fps
            // Replacing a display while it's being captured ends the capture with an error, and it took a
            // second to start over: stop it first.
            if nano.wouldReplace(width: nanoPts.w, height: nanoPts.h) { source.stopAndWait(timeout: 1) }
            noteSetup(running: true)
            watchSetup(req, for: s, lidClosed: lidClosed)
            // Smaller than what's known to work: a refusal is probably for good, so don't insist.
            let untried = UserDefaults.standard.integer(forKey: "nanoMinRetinaWidth") == 0 && nanoPts.w < NanoCore.usualMinWidth
            if var id = nano.ensure(width: nanoPts.w, height: nanoPts.h, attempts: untried ? 2 : 4) {
                // macOS refuses Retina mode below some size: go to one that usually works, then up 6% at a
                // time until it accepts. (6% steps from the start made the first connection take 9 s.)
                var tries = 0
                let stepped = !nano.isRetina
                while !nano.isRetina, !nano.stalled, tries < 10 {
                    watchSetup(req, for: s, lidClosed: lidClosed)
                    let w = max(NanoCore.usualMinWidth, (nanoPts.w * 106 / 100) & ~1)
                    let h = min(1800, nanoPts.h * w / nanoPts.w) & ~1
                    guard let next = nano.ensure(width: w, height: h, attempts: 2) else { break }
                    nanoPts = (w, h)
                    id = next
                    tries += 1
                    Log.info("Duo display: trying \(nanoPts.w)×\(nanoPts.h) for Retina mode")
                }
                if stepped && nano.isRetina {
                    UserDefaults.standard.set(nanoPts.w, forKey: "nanoMinRetinaWidth")
                    Log.info("Smallest sharp Duo display: \(nanoPts.w) pt wide (remembered)")
                }
                // Already in trouble: another display change would only hang too.
                if !nano.stalled || lidClosed {
                    watchSetup(req, for: s, lidClosed: lidClosed)
                    if !nano.mirrorAllDisplays() { nanoFailed = true }
                }
                if lidClosed { nano.makeMain() }
                target = id
                // macOS struggling to set it up (mode switches timing out, the window server
                // freezing): don't push on, show the Mac's own screen for a while.
                if nano.stalled && lidClosed {
                    Log.warn("macOS refuses display changes with the lid closed (its screen is switched off)")
                    nanoStalledAt = Date()
                } else if nano.stalled {
                    Log.warn("macOS was slow to set up the Duo display: showing the Mac's own screen instead")
                    nanoFailed = true
                }
            } else {
                nanoFailed = true
            }
            // Given up on meanwhile: the phone has been told, and shows the Mac's own screen already.
            let late = endSetup()
            if late || (nano.stalled && !lidClosed) { noteHang() }
            if late || (nanoFailed && nano.isActive) {
                nanoStalledAt = Date()
                source.stopAndWait(timeout: 1)
                nano.destroy(gently: true)
                target = nil
            }
            if late { nanoFailed = false } else if target != nil, !nano.stalled { noteSetupWorked() }
            noteSetup(running: false)
        } else {
            // In two steps, like when the phone goes: the Mac's screens off it first (see destroy).
            if nano.isActive { source.stopAndWait(timeout: 1) }
            nano.destroy(gently: true)
        }
        DispatchQueue.main.sync {
            self.source.targetDisplayID = target
            self.source.refreshInfo()
            self.remoteMode = req.remote
            self.updatePointerArea()
            self.keymap = Keymap.current()
            self.installKeymap(self.keymap)
            self.displays = self.options.testPattern ? [self.source.info] : DisplayInfo.all()
            self.model.nanoInfo = target == nil ? ""
                : "Duo display \(nanoPts.w) × \(nanoPts.h) — this Mac's screen mirrors it"
        }
        r.nanoFailed = nanoFailed
        r.waitForUnlock = waitForUnlock
        r.onDuo = target != nil && nano.isActive
        return r
    }

    /// net queue: tell the phone, and start capturing.
    private func finishStreaming(for s: Session, _ req: StreamRequest, _ r: DisplayResult) {
        guard session === s, s.isAuthed else { return }
        if r.lidStalled {
            s.send(["t": "notice", "level": "error", "code": "lid-closed",
                    "msg": "The Mac's lid is closed and macOS has switched its screen off, so it can't show anything. Open the lid for a moment, then tap Try again."])
            return
        }
        s.nanoWaitingForUnlock = r.waitForUnlock
        if r.nanoHung && req.reshape {
            s.send(["t": "notice", "level": "info", "code": "nano-paused",
                    "msg": "macOS got stuck setting up the Duo display, so this is the Mac's own screen for 10 minutes. To try sooner, pick another desktop size in Settings."])
        } else if r.nanoFailed {
            s.send(["t": "notice", "level": "info", "code": "nano-unavailable",
                    "msg": "The Duo display couldn't be created on this Mac; showing the Mac's screen instead."])
        } else if r.waitForUnlock && NanoCore.screenIsLocked() {
            s.send(["t": "notice", "level": "info", "code": "nano-locked",
                    "msg": "The Mac is locked: unlock it to switch to the full-size Duo display."])
        }
        let size = streamSize(for: s)
        s.send(configMessage(for: s, size: size))
        setSink(s)
        s.resetFlow()
        let (screenOK, inputOK) = permissions()
        if !inputOK {
            s.send(["t": "notice", "level": "warn", "code": "input-permission",
                    "msg": "Keyboard and trackpad are off. On the Mac: System Settings › Privacy & Security › Accessibility › turn on MacPocket."])
        }
        // Remote mode: nothing to capture. (A capture error from the stream just stopped is ignored:
        // captureFailed goes by captureStartedAt.)
        if req.remote {
            captureStartedAt = Date()
            source.stop()
            DispatchQueue.main.async { self.setAwake(self.config.keepAwake) }
            return
        }
        if !screenOK {
            s.send(["t": "notice", "level": "error", "code": "screen-permission",
                    "msg": "Screen Recording isn't allowed yet. On the Mac: System Settings › Privacy & Security › Screen & System Audio Recording › turn on MacPocket, then relaunch it."])
            DispatchQueue.main.async {
                if !self.askedForScreen {
                    self.askedForScreen = true
                    CGRequestScreenCaptureAccess()
                }
            }
            return
        }
        let startedAt = Date()
        captureStartedAt = startedAt
        let onDuo = r.onDuo
        source.start(width: size.w, height: size.h, fps: options.testPattern ? 30 : s.streamFPS) { [weak self, weak s] err in
            guard let self, let s else { return }
            guard let err else {
                if onDuo { self.server.queue.async { self.nanoRemade = false } }
                return
            }
            self.server.queue.async {
                // A newer start (the phone was folded or turned meanwhile) took over: that one counts.
                guard self.captureStartedAt == startedAt, self.session === s else { return }
                // Made and remade quickly (the phone turning, layouts changing), a new Duo display can
                // fail to show up for capture: make it once more before giving up on it.
                if onDuo, !NanoCore.lidClosed(), !self.nanoRemade, case NanoError.noDisplay = err {
                    Log.warn("The Duo display can't be captured yet: making it again")
                    self.nanoRemade = true
                    self.dropNano(stalled: false) // the start below waits its turn behind it
                    self.startStreaming(for: s)
                    return
                }
                // Still not: never leave the Mac's screens mirroring a display nobody sees. Put them
                // back and show the Mac's own screen (for a minute and a half, or until a new shape).
                if onDuo, !NanoCore.lidClosed(), case NanoError.noDisplay = err {
                    self.nanoRemade = false
                    Log.warn("The Duo display can't be captured: showing the Mac's own screen instead")
                    self.dropNano(stalled: true)
                    self.startStreaming(for: s, reshape: false)
                    s.send(["t": "notice", "level": "info", "code": "nano-unavailable",
                            "msg": "The Duo display couldn't be created on this Mac; showing the Mac's screen instead."])
                    return
                }
                self.reportCaptureError(err, to: s)
            }
        }
        DispatchQueue.main.async { self.setAwake(self.config.keepAwake) }
    }

    /// Takes the Duo display away on the display queue (any thread).
    private func dropNano(stalled: Bool) {
        displayQueue.async {
            if stalled { self.nanoStalledAt = Date() }
            self.nano.destroy(gently: true)
            DispatchQueue.main.sync { self.source.targetDisplayID = nil }
        }
    }

    /// Whether Tailscale carries the session peer to peer or through a relay can change while it runs
    /// (it often starts relayed and goes direct a few seconds later): checked every 20 s, and each change
    /// is logged and shown on the phone.
    private func watchPath(of s: Session, after delay: TimeInterval, last: Tailscale.Path? = nil) {
        server.queue.asyncAfter(deadline: .now() + delay) { [weak self, weak s] in
            guard let self, let s, self.session === s else { return }
            self.tailscale.path(to: s.peer.address, replyQueue: self.server.queue) { [weak self, weak s] p in
                guard let self, let s, self.session === s else { return }
                if let p, p != last {
                    Log.info("Network path to \(s.clientName): \(p.description)")
                    s.send(p.json)
                    s.setRelayed(!p.direct)
                }
                self.watchPath(of: s, after: 20, last: p ?? last)
            }
        }
    }

    /// Wakes the Mac's screens if they're asleep and waits (up to 3 s) until they're on, then (up to
    /// 1.5 s) for the lock screen to go away by itself, as it does within the "require password" delay.
    @discardableResult
    static func wakeDisplays() -> Bool {
        guard CGDisplayIsAsleep(CGMainDisplayID()) != 0 else { return false }
        // A Duo display that fell asleep at the lock screen stays asleep while the Mac's own screens
        // are on, whatever activity is declared: switch them all off, so they wake up together.
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        if ids.prefix(Int(count)).contains(where: { CGDisplayIsAsleep($0) == 0 }) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["displaysleepnow"]
            try? p.run()
            p.waitUntilExit()
            usleep(500_000)
        }
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("Duo Mac: iPhone connected" as CFString, kIOPMUserActiveLocal, &id)
        nudgePointer()
        let deadline = Date().addingTimeInterval(3)
        while CGDisplayIsAsleep(CGMainDisplayID()) != 0 && Date() < deadline { usleep(100_000) }
        Log.info(CGDisplayIsAsleep(CGMainDisplayID()) != 0 ? "The Mac's screen didn't wake up" : "Woke the Mac's screen")
        IOPMAssertionRelease(id)
        let unlockBy = Date().addingTimeInterval(1.5)
        while screenIsLocked() && Date() < unlockBy { usleep(100_000) }
        return true
    }

    /// Declared activity alone lights the screens for some seconds only, and within the "require
    /// password" delay the half-gone lock screen then switches them off again. Moving the pointer a
    /// point and back is input, as if someone touched the trackpad.
    static func nudgePointer() {
        guard let at = CGEvent(source: nil)?.location else { return }
        let src = CGEventSource(stateID: .hidSystemState)
        for p in [CGPoint(x: at.x + (at.x > 0 ? -1 : 1), y: at.y), at] {
            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
    }

    /// At the lock screen macOS turns the display off 10 s after the last user activity, whatever
    /// the "keep the display on" assertion says, and a display that's off can't be captured. So
    /// while the phone is connected to a locked Mac, keep declaring activity: macOS still switches
    /// the display off every 30 s, and declaring again turns it back on within half a second.
    /// `wake`: the screens just went to sleep. main thread
    private func keepLockScreenOn(wake: Bool = false) {
        if model.connected && NanoCore.screenIsLocked() {
            if lockScreenID == 0 || wake || CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
                IOPMAssertionDeclareUserActivity("MacPocket: iPhone at the lock screen" as CFString, kIOPMUserActiveLocal, &lockScreenID)
                if wake || CGDisplayIsAsleep(CGMainDisplayID()) != 0 { NanoCore.nudgePointer() }
            }
        } else if lockScreenID != 0 {
            IOPMAssertionRelease(lockScreenID)
            lockScreenID = 0
        }
    }

    /// The MacBook's lid is shut: its built-in screen is off and can't be woken.
    static func lidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let v = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (v as? Bool) ?? false
    }

    static func onACPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (type as String) == kIOPMACPowerKey
    }

    static func screenIsLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? false || (d["kCGSSessionOnConsoleKey"] as? Bool) == false
    }

    /// When the screens were last woken (display queue writes it, the network queue reads it).
    static var lastWake: Date {
        get { wakeLock.lock(); defer { wakeLock.unlock() }; return _lastWake }
        set { wakeLock.lock(); _lastWake = newValue; wakeLock.unlock() }
    }
    private static var _lastWake = Date.distantPast
    private static let wakeLock = NSLock()
    private static var unlockedSince: Date?
    private static var lockedAt = Date.distantPast

    /// Unlocked, screen on, and steadily so for 2 s: right after the screen wakes the session can briefly
    /// look unlocked while the lock screen is up, and reconfiguring displays there goes wrong.
    static func unlockedForSure() -> Bool {
        let ok = !screenIsLocked() && CGDisplayIsAsleep(CGMainDisplayID()) == 0
        if !ok { unlockedSince = nil; lockedAt = Date(); return false }
        let since = unlockedSince ?? Date()
        unlockedSince = since
        // Reshaping the displays 3 s after waking them once froze macOS's window server: wait 5.
        // Just unlocked: 5 as well. Mirroring about 3 s after unlocking hung the window server (2026-12-24, hungAt).
        let settle: TimeInterval = Date().timeIntervalSince(lockedAt) < 60 ? 5 : 2
        return Date().timeIntervalSince(since) >= settle && Date().timeIntervalSince(lastWake) >= 5
    }

    /// The smallest width macOS usually renders sharp (Macs differ).
    private static let usualMinWidth = 804

    /// Desktop size of the Duo display in points: a fixed width per size choice,
    /// height from the phone's screen area so it fills it exactly.
    private func nanoPoints(for s: Session, size: String? = nil) -> (w: Int, h: Int) {
        let aspect = s.box.height > 0 ? s.box.width / s.box.height : 1.4
        // Larger text = the smallest desktop macOS still renders sharp (found and remembered on first
        // use); Default and More space are a bit roomier.
        let smallest = max(540, Double(UserDefaults.standard.integer(forKey: "nanoMinRetinaWidth")))
        let width: Double
        switch size ?? s.nanoSize {
        case "large": width = smallest
        case "more": width = smallest * 1.3
        default: width = smallest * 1.12
        }
        // Not too wide (a very wide, short desktop breaks macOS window placement), but as tall as a
        // phone held upright, so Screen only fills even a regular iPhone edge to edge.
        let h = min(1800, max(480, width / max(0.45, min(aspect, 1.8))))
        return (Int(width) & ~1, Int(h.rounded()) & ~1)
    }

    /// After the phone leaves, keep the Duo display for 10 minutes (folding, a call, walking about: most come back
    /// within that, and then it's there at once instead of being made again), then put everything back. Sooner if
    /// someone uses the Mac itself meanwhile: its normal screen comes back at the first touch. main thread
    private var screensAsleep = false
    private var screensWokeAt = Date.distantPast
    private var teardownWaiting = false

    private func scheduleNanoTeardown(after delay: TimeInterval = 600) {
        nanoTeardown?.cancel()
        guard nano.isActive || source.targetDisplayID != nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Don't take away the only screen of a Mac with its lid closed, nor reconfigure while the
            // Mac's own screens sleep: try again soon. Locked is no reason to wait: kept at the lock
            // screen, the Duo display fell asleep and the Mac's screen mirroring it stayed black.
            // The online list: a screen mirroring the Duo display isn't in the active one, and taking the Duo
            // display away while that screen sleeps hung WindowServer (2026-11-20: 40 s, then a forced logout).
            // CGDisplayIsAsleep isn't enough: a screen mirroring the Duo display reports the Duo
            // display's state (never asleep), so also go by macOS's own screen sleep and wake, and
            // give the screens a few seconds after waking (the hangs of 2026-11-24 and -27 came
            // with the screens off, or just waking from the very key press that started this).
            let own = DisplayInfo.onlineDisplays().filter { $0 != self.nano.displayID }
            let settling = self.screensAsleep || Date().timeIntervalSince(self.screensWokeAt) < 5
            if NanoCore.lidClosed() || own.isEmpty || settling || own.allSatisfy({ CGDisplayIsAsleep($0) != 0 }) {
                if !self.teardownWaiting { Log.info("Mac's screen off, waking or lid closed: keeping the Duo display for now") }
                self.teardownWaiting = true
                self.nanoTeardown = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, self.nanoTeardown == nil, !self.model.connected else { return }
                    self.scheduleNanoTeardown(after: 0)
                }
                return
            }
            self.teardownWaiting = false
            self.displayQueue.async {
                // A phone came back meanwhile: the Duo display is its again.
                guard !self.isPhoneHere else { return }
                self.nano.destroy(gently: true)
                DispatchQueue.main.async {
                    self.source.targetDisplayID = nil
                    self.model.nanoInfo = ""
                    self.source.refreshInfo()
                    self.updatePointerArea()
                }
            }
        }
        nanoTeardown = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        watchLocalUse(since: Date(), item: item)
    }

    /// main thread: every 2 s while the Duo display waits for the phone, look for keyboard, mouse or trackpad
    /// input at the Mac itself (nothing comes from the phone meanwhile).
    private func watchLocalUse(since left: Date, item: DispatchWorkItem) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.nanoTeardown === item, !item.isCancelled, !self.model.connected else { return }
            let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
            if idle < Date().timeIntervalSince(left) - 1.5 {
                Log.info("Someone is using the Mac: putting its own screen back")
                // perform() first: a cancelled work item no longer runs, even when performed by hand.
                self.nanoTeardown = nil
                item.perform()
                item.cancel()
                return
            }
            self.watchLocalUse(since: left, item: item)
        }
    }

    /// The phone ended the session: hang up and put the Mac's screen back immediately.
    func endSession(_ s: Session) {
        guard session === s else { return }
        Log.info("📱 \(s.clientName) ended the session")
        s.ws.close()
        detach(s)
        DispatchQueue.main.async {
            self.nanoTeardown?.perform()
            self.nanoTeardown?.cancel()
            self.nanoTeardown = nil
        }
    }

    /// Button on the Mac: end the phone's session and put the Mac's screen back right now.
    func restoreScreenNow() {
        server.queue.async {
            if let s = self.session {
                self.endSession(s)
            } else {
                DispatchQueue.main.async {
                    if let item = self.nanoTeardown {
                        self.nanoTeardown = nil
                        item.perform()
                        item.cancel()
                    } else if self.nano.isActive || self.source.targetDisplayID != nil {
                        // Nothing pending (it was dropped): put the screen back now all the same.
                        self.scheduleNanoTeardown(after: 0)
                    }
                }
            }
        }
    }

    /// The phone picked another display to show/control.
    func switchDisplay(_ s: Session, index: Int) {
        guard session === s, !options.testPattern else { return }
        let count = DisplayInfo.activeDisplays().count
        guard index >= 0, index < count else { return }
        Log.info("Switching to display \(index)")
        source.stop()
        DispatchQueue.main.async { self.source.displayIndex = index } // before the start below reads it there
        s.refresh()
        startStreaming(for: s)
    }

    /// Box size or quality changed (rotation, hinge position, settings).
    func reconfigure(_ s: Session) {
        guard session === s, !s.remote else { return }
        if s.nanoOn {
            startStreaming(for: s, reshape: false) // keeps the Duo display's shape, resizes the stream
            return
        }
        let size = streamSize(for: s)
        s.send(["t": "stream", "stream": [size.w, size.h], "quality": s.quality.rawValue])
        source.resize(width: size.w, height: size.h)
        s.refresh()
    }

    private func reportCaptureError(_ err: Error, to s: Session) {
        let ns = err as NSError
        Log.warn("Screen capture failed: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        let msg: String
        if ns.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" && ns.code == -3801 {
            msg = "Screen Recording isn't allowed yet. On the Mac: System Settings › Privacy & Security › Screen & System Audio Recording › turn on MacPocket, then relaunch it."
        } else {
            msg = "The Mac couldn't capture its screen: \(ns.localizedDescription)"
        }
        s.send(["t": "notice", "level": "error", "code": "capture", "msg": msg])
    }

    /// Another app keeps the Mac's screen on (a video playing in a browser, TV, QuickTime…). Any thread.
    static func videoPlaying() -> Bool {
        var byProcess: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess,
              let all = byProcess?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        let me = getpid()
        return all.contains { pid, list in
            pid.int32Value != me && list.contains { ($0["AssertType"] as? String) == "PreventUserIdleDisplaySleep" }
        }
    }

    /// display queue. True if `id` is still asleep after `seconds`.
    static func staysAsleep(_ id: CGDirectDisplayID, for seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while CGDisplayIsAsleep(id) != 0 {
            if Date() >= deadline { return true }
            NanoDisplay.pause(0.1)
        }
        return false
    }

    /// Capture stopped by itself (Stop in the menu bar recording indicator, display unplugged…).
    /// The phone shows "Try again", which says hello again and restarts capture. When the screen
    /// went to sleep (the lock screen switches it off every 30 s), capture restarts by itself.
    private func captureFailed(_ err: Error, at failedAt: Date) {
        server.queue.async {
            guard let s = self.session else { return }
            let ns = err as NSError
            // The stream of a Duo display being replaced (the phone was folded or turned): capture
            // has already started again on the new one.
            if self.captureStartedAt > failedAt {
                Log.debug("Capture of the replaced display ended: \(ns.localizedDescription)")
                return
            }
            Log.warn("Screen capture stopped: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            self.captureRestarts.removeAll { Date().timeIntervalSince($0) > 60 }
            if ns.code == -3815 && self.captureRestarts.count < 5 {   // SCStreamError.noCaptureSource
                self.captureRestarts.append(Date())
                // Often just the displays settling after the Mac's screens started mirroring the Duo
                // display: give them a second before capturing again.
                Log.info("The captured screen went away (asleep, or the displays settling): capturing again in 1 s")
                self.server.queue.asyncAfter(deadline: .now() + 1) {
                    guard let s2 = self.session, s2 === s else { return }
                    self.startStreaming(for: s, reshape: false)
                }
                return
            }
            s.send(["t": "notice", "level": "error", "code": "capture",
                    "msg": "Screen sharing stopped on the Mac (\(ns.localizedDescription)). Tap Try again to restart it."])
        }
    }

    /// Stream resolution: the phone's screen area, but never below the Mac's own point
    /// resolution in "balanced" (so pinch-zoom stays sharp), capped by a pixel budget per quality.
    /// On the Duo display: its own pixels, as macOS draws them (no second resizing), up to 3.8 million, which
    /// this Mac's encoder handles 85 times a second. At 120 frames a second (Smooth): at most 2 million, which it
    /// encodes in 8 ms, so all 120 get out (at 2.8 million it managed about 85); Sharp keeps the full picture.
    private func streamSize(for s: Session) -> (w: Int, h: Int) {
        let info = source.info
        let ptW = max(info.bounds.width, 320), ptH = max(info.bounds.height, 200)
        let aspect = ptW / ptH
        let fitW = min(s.box.width, s.box.height * aspect)
        let onDuo = source.targetDisplayID != nil
        var w: Double
        switch s.quality {
        case .fast: w = min(fitW, ptW)
        case .balanced: w = onDuo ? Double(info.pixelSize.width) : min(max(fitW, ptW), Double(info.pixelSize.width))
        case .sharp: w = Double(info.pixelSize.width)
        }
        var h = w / aspect
        var budget = s.quality.maxPixels
        if onDuo && s.quality != .fast { budget = max(budget, 3_800_000) }
        if s.streamFPS >= 120 && s.quality != .sharp { budget = min(budget, 2_000_000) }
        if w * h > budget {
            let k = (budget / (w * h)).squareRoot()
            w *= k
            h *= k
        }
        return (max(160, Int(w) & ~1), max(100, Int(h) & ~1))
    }

    private let frontLock = NSLock()
    private var _frontApp: [String: Any] = [:]
    /// The app in front on the Mac (any thread): its bundle ID and name.
    var frontApp: [String: Any] { frontLock.lock(); defer { frontLock.unlock() }; return _frontApp }

    /// main thread. Duo Mac's own windows don't count: the keys stay those of the app you were in.
    @discardableResult
    private func noteFrontApp(_ app: NSRunningApplication?) -> Bool {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return false }
        frontLock.lock(); defer { frontLock.unlock() }
        _frontApp = ["id": app.bundleIdentifier ?? "", "name": app.localizedName ?? ""]
        return true
    }

    /// main thread. Where the phone's pointer may go: the screen it shows, or in Remote mode every screen.
    private func updatePointerArea() {
        if remoteMode {
            let screens = DisplayInfo.activeDisplays().map { CGDisplayBounds($0) }.filter { $0.width > 0 }
            if !screens.isEmpty { injector.setDesktop(screens); return }
        }
        // (A display just replaced has no size for a moment: keep the last one.)
        let b = source.info.bounds
        if b.width > 0 && b.height > 0 { injector.bounds = b }
    }

    private func configMessage(for s: Session, size: (w: Int, h: Int)) -> [String: Any] {
        let info = source.info
        var display: [String: Any] = [
            "pt": [info.bounds.width, info.bounds.height],
            "px": [info.pixelSize.width, info.pixelSize.height],
            "name": info.name,
        ]
        if let n = info.notch, info.bounds.width > 0 {
            display["notch"] = [n.width / info.bounds.width, n.height / info.bounds.height]
        }
        let (screenOK, inputOK) = permissions()
        let current = displays.firstIndex(where: { $0.displayID == info.displayID }) ?? 0
        let list: [[String: Any]] = displays.enumerated().map { i, d in
            ["i": i, "name": d.name, "pt": [d.bounds.width, d.bounds.height], "main": d.displayID == CGMainDisplayID()]
        }
        return [
            "t": "config", "v": 1,
            "displays": list,
            "displayIndex": current,
            "nano": source.targetDisplayID != nil,
            "remote": s.remote,
            "stream": [size.w, size.h],
            "quality": s.quality.rawValue,
            "display": display,
            "mac": ["name": mac.computerName, "model": mac.model, "product": mac.product, "chip": mac.chip,
                    "memory": mac.memoryGB, "os": mac.osVersion],
            "keyboard": keymap.json,
            "test": options.testPattern,
            "dryRun": injector.dryRun,
            "perms": ["screen": screenOK, "input": inputOK],
            "mic": ["installed": Microphone.isInstalled, "update": Microphone.needsUpdate],
            "local": sameNetwork.info ?? [:],
            "files": ["picture": "/mac-picture.png?k=\(fileKey)", "profile": "/macpocket-local.mobileconfig?k=\(fileKey)"],
            "route": s.peer.local ? "local" : s.peer.viaTailscale ? "tailscale" : "direct",
            "app": frontApp,
            // What each Desktop size would be at this shape (Settings shows it under each choice).
            "nanoSizes": Dictionary(uniqueKeysWithValues: ["large", "default", "more"].map { k in
                let p = nanoPoints(for: s, size: k); return (k, [p.w, p.h])
            }),
        ]
    }

    private func installKeymap(_ km: KeymapInfo) {
        injector.label = { code, shift, option in km.label(code, shift: shift, option: option) }
    }

    // MARK: Permissions, stats, power

    func permissions() -> (screen: Bool, input: Bool) {
        let screen = options.testPattern || CGPreflightScreenCaptureAccess()
        let input = injector.dryRun || AXIsProcessTrusted()
        return (screen, input)
    }

    /// main thread
    func refreshModel() {
        if !options.testPattern {
            sameNetwork.origins = knownOrigins()
            // Where the iPhone app opens (tools/ios-app.sh builds it with this address).
            if let u = tsStatus.url { try? Data((u + "/").utf8).write(to: store.dir.appendingPathComponent("url.txt"), options: .atomic) }
        }
        let url = pairingURL()
        if url != model.url || (url != nil && model.qr == nil) {
            model.url = url ?? ""
            model.qr = url.flatMap { QR.image($0) }
        }
        let c = config
        model.pairCode = ConfigStore.formatted(c.pairCode)
        model.tailscale = tsStatus
        model.localMode = localMode
        model.allowConnections = c.allowConnections
        model.stayReachable = c.stayReachable
        model.keepAwake = c.keepAwake
        model.builtinTailscale = c.builtinTailscale
        model.testMode = options.testPattern
        model.dryRun = injector.dryRun
        model.keyboardLayout = keymap.layoutName + (keymap.iso ? " · ISO" : "")
        model.micInstalled = Microphone.isInstalled
        model.micNeedsUpdate = Microphone.needsUpdate
        model.localAddress = (sameNetwork.info?["hosts"] as? [String])?.joined(separator: " · ") ?? ""
        refreshPermissions()
    }

    // MARK: The iPhone's microphone

    /// Where build.sh puts the driver: next to the installed helper (or in build/ when run from there).
    var microphoneDriverSource: URL? {
        let candidates = [webRoot.deletingLastPathComponent().appendingPathComponent(Microphone.driverName),
                          URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
                              .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(Microphone.driverName)]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The phone turned its microphone on or off (or went away). main thread
    func setMicrophone(_ on: Bool, for s: Session? = nil) {
        Log.info("Microphone: the iPhone turned it \(on ? "on" : "off")")
        if on {
            let ok = microphone.start()
            let listen = microphone.listening
            microphone.onListening = { [weak self, weak s] listen in
                self?.server.queue.async { s?.send(["t": "mic-listen", "on": listen]) }
            }
            server.queue.async {
                s?.send(["t": "mic", "on": ok, "installed": Microphone.isInstalled, "update": Microphone.needsUpdate])
                if ok { s?.send(["t": "mic-listen", "on": listen]) }
            }
        } else {
            microphone.stop()
        }
        model.micActive = microphone.active
    }

    /// The phone plays the Mac's sound: mute the Mac's own speakers meanwhile. (Not with the test
    /// pattern: a test phone doesn't get the Mac's sound, so the real speakers are left alone.) main thread
    func muteSpeakers(_ on: Bool) {
        guard !options.testPattern else { return }
        speakers.mute(on)
    }

    /// The microphone was just installed (or updated): tell the phone, so its setting works right away.
    func microphoneInstalled() {
        let msg: [String: Any] = ["t": "mic", "installed": Microphone.isInstalled, "update": Microphone.needsUpdate, "status": true]
        server.queue.async { self.session?.send(msg) }
    }

    /// main thread
    private func refreshPermissions() {
        let (screen, input) = permissions()
        if model.screenOK != screen || model.inputOK != input {
            model.screenOK = screen
            model.inputOK = input
            server.queue.async { self.session?.send(["t": "perms", "screen": screen, "input": input]) }
        }
    }

    /// main thread
    private func tickStats() {
        server.queue.async {
            // Silent ones, and ones that haven't unlocked after 5 minutes (pairing takes 2 at most):
            // a stranger can't keep a connection open just by pinging.
            for p in self.pending.values where Date().timeIntervalSince(p.lastMessageAt) > 10
                || (!p.isAuthed && Date().timeIntervalSince(p.createdAt) > p.signInWindow) {
                p.ws.close()
                self.detach(p)
            }
            guard let s = self.session else { return }
            if let id = s.deviceID { self.auth.keepTicketsFresh(for: id) }
            let sinceTouch = Date().timeIntervalSince(s.lastInputAt)
            let playing = Date().timeIntervalSince(s.lastMediaAt) < 60
            // Remote mode sends no picture or sound to the phone: a video playing on the Mac (an app
            // keeping its screen on) counts instead.
            if sinceTouch > NanoCore.idleLimit && !((playing || (s.remote && NanoCore.videoPlaying())) && sinceTouch < NanoCore.mediaIdleLimit) {
                self.auth.log.add("\(s.clientName) disconnected after \(Int(NanoCore.idleLimit / 60)) minutes without use")
                if let id = s.deviceID { self.auth.revokeTickets(id) }
                s.send(["t": "notice", "level": "info", "code": "idle",
                        "msg": "Disconnected after \(Int(NanoCore.idleLimit / 60)) minutes without use."])
                s.ws.close(code: 4002)
                self.detach(s)
                return
            }
            if s.nanoWaitingForUnlock && NanoCore.unlockedForSure() {
                Log.info("Mac unlocked: switching to the Duo display")
                self.startStreaming(for: s)
            }
            // The phone pings every 2 s; silence means it was folded shut, backgrounded or left the Wi-Fi.
            if Date().timeIntervalSince(s.lastMessageAt) > 8 {
                Log.info("📱 \(s.clientName) went quiet; closing the connection")
                s.ws.close()
                self.detach(s)
                return
            }
            self.statTicks += 1
            let captured = self.source.framesCaptured
            if self.statTicks % 5 == 0 {
                Log.debug("Stats: captured \((captured - self.lastCaptured) / 5)/s")
                self.lastCaptured = captured
            }
            s.takeStats { frames, bytes, encode, rtt, qscale in
                // Only when the picture suffers; always with --verbose.
                let slow = frames > 0 && (qscale < 0.7 || rtt > 0.25 || encode / Double(frames) > 0.03)
                if Log.verbose ? self.statTicks % 5 == 0 : slow {
                    let line = "Stats: sent \(frames) fps, \(bytes / 1024) KB/s, encode \(frames > 0 ? Int(encode / Double(frames) * 1000) : 0) ms, frame round trip \(Int(rtt * 1000)) ms, quality \(Int(qscale * 100))%"
                    if Log.verbose { Log.debug(line) } else { s.slowStats.log { Log.info("Slow: " + line) } }
                }
                let kbps = Double(bytes) / 1024
                let ms = frames > 0 ? encode / Double(frames) * 1000 : 0
                s.send(["t": "stats", "fps": frames, "kbps": Int(kbps), "encodeMs": (ms * 10).rounded() / 10,
                        "frameRtt": Int(rtt * 1000), "q": Int(qscale * 100)])
                DispatchQueue.main.async {
                    self.model.fps = Double(frames)
                    self.model.kbps = kbps
                }
            }
        }
    }

    /// main thread
    func setAwake(_ on: Bool) {
        if on && !awakeHeld {
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "MacPocket: iPhone connected" as CFString, &awakeID)
            awakeHeld = r == kIOReturnSuccess
        } else if !on && awakeHeld {
            IOPMAssertionRelease(awakeID)
            awakeHeld = false
        }
    }

    private var lidDisplayID: IOPMAssertionID = 0

    /// A Mac kept awake with its lid closed (in a bag, on a hotspot) still switches its display off
    /// after the idle delay, and then refuses every display change: nothing can turn it back on
    /// remotely, so the Duo display can't be set up. Keep the display "on" while the lid is closed
    /// (the built-in panel stays dark either way). main thread
    /// Only on mains power: on battery a closed MacBook is in a bag, and must be allowed to sleep
    /// (it overheated in one on 2026-11-21 with this held).
    private func keepDisplayOnWithLidClosed() {
        updateReachable()
        let closed = NanoCore.lidClosed() && NanoCore.onACPower()
        if closed && lidDisplayID == 0 {
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "MacPocket: lid closed, ready for the iPhone" as CFString, &lidDisplayID)
            if r == kIOReturnSuccess { Log.info("Lid closed: keeping the display on for the iPhone") } else { lidDisplayID = 0 }
        } else if !closed && lidDisplayID != 0 {
            IOPMAssertionRelease(lidDisplayID)
            lidDisplayID = 0
            if NanoCore.lidClosed() { Log.info("Lid closed on battery: letting the Mac sleep") }
        }
    }

    /// main thread
    func setKeepAwake(_ on: Bool) {
        updateConfig { $0.keepAwake = on }
        model.keepAwake = on
        if !on { setAwake(false) } else if model.connected { setAwake(true) }
    }

}

enum WebRoot {
    /// The `web` folder next to (or above) the executable, so the helper works from the build folder
    /// and from `swift run` alike.
    static func locate(override: String?) -> URL {
        if let o = override { return URL(fileURLWithPath: o).standardizedFileURL }
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        var dir = exe.resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("web")
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("index.html").path) {
                return candidate.standardizedFileURL
            }
            dir.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("web")
    }
}
