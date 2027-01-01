import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics

enum Quality: String {
    case fast, balanced, sharp

    var jpegQuality: Double {
        switch self {
        case .fast: return 0.5
        case .balanced: return 0.7
        case .sharp: return 0.85
        }
    }

    /// H.264 bitrate on a clear link (bits/s); lowered while the link is congested.
    var videoBitrate: Double {
        switch self {
        case .fast: return 2_500_000
        case .balanced: return 5_000_000
        case .sharp: return 9_000_000
        }
    }

    /// Quality used to re-send regions once they stop changing, so still text looks crisp.
    var refineQuality: Double {
        switch self {
        case .fast: return 0.72
        case .balanced: return 0.9
        case .sharp: return 0.95
        }
    }

    var maxPixels: Double {
        switch self {
        case .fast: return 800_000
        case .balanced: return 2_000_000
        case .sharp: return 3_800_000
        }
    }
}

/// One connected phone: protocol handling, flow control and the frame pipeline.
///
/// Pipeline: capture thread copies each new frame into `pending`; the encode queue swaps it out,
/// diffs it against `reference` (what the phone already shows), JPEG-encodes only the changed
/// tiles and sends them. Unacknowledged frames are capped (`canSend`), so on a slow network we
/// skip stale frames instead of building up lag.
final class Session {
    private static var counter = 0
    let id: Int
    let ws: WebSocketConnection
    unowned let core: NanoCore
    let peer: PeerInfo

    /// How far this connection got: paired device or not, unlocked or not (see Auth.swift).
    enum Stage {
        case anonymous
        case known(String)               // device key checked, waiting for passkey / PIN
        case waiting                     // asked to pair, waiting for Allow on the Mac
        case approved(PendingDevice)     // allowed, setting up passkey / PIN
        case authed(String)              // unlocked: may control the Mac
    }

    // net queue
    var clientName: String
    var stage: Stage = .anonymous
    var challenge: (bytes: [UInt8], at: Date)?
    let createdAt = Date()
    private(set) var lastInputAt = Date()
    private var logsBeforeAuth = 0
    private(set) var quality: Quality = .balanced
    /// The phone wants the Mac's sound (net queue sets it; read on the capture queue).
    private var macSound: Bool {
        get { soundLock.lock(); defer { soundLock.unlock() }; return _macSound }
        set { soundLock.lock(); _macSound = newValue; soundLock.unlock() }
    }
    private var _macSound = false
    /// The phone decodes Opus (WebCodecs): the sound goes out as Opus, an eighth of the plain samples.
    private var soundOpus: Bool {
        get { soundLock.lock(); defer { soundLock.unlock() }; return _soundOpus }
        set { soundLock.lock(); _soundOpus = newValue; soundLock.unlock() }
    }
    private var _soundOpus = false
    private let soundLock = NSLock()
    private var opus: OpusEncoder?          // capture (audio) queue

    /// The Mac's sound (ScreenCaptureKit, 48 kHz), to the phone: Opus when it can decode that, else
    /// plain 24 kHz samples (MacSound). Silence isn't sent. Audio capture queue.
    func ingest(audio sb: CMSampleBuffer) {
        soundIn += 1
        if let fd = CMSampleBufferGetFormatDescription(sb), let a = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
            soundRate = Int(a.mSampleRate)
        }
        defer { reportSound() }
        guard macSound, isAuthed else { opus = nil; return }
        if soundOpus {
            if opus == nil { opus = OpusEncoder(); if opus == nil { Log.info("Sound: the Opus encoder couldn't start, sending plain sound") } }
            if let o = opus {
                let packets = o.encode(sb)
                if !packets.isEmpty { noteMedia() }
                soundOut += packets.count
                for p in packets { ws.send(binary: p) }
                return
            }
        }
        opus = nil
        guard let d = MacSound.encode(sb) else { return }
        noteMedia()
        soundOut += 1
        ws.send(binary: d)
    }

    // Sound diagnostics (capture thread): every 10 s while sound comes in, what came in and what went out.
    private var soundIn = 0, soundOut = 0, soundRate = 0, soundReportAt = Date()
    private func reportSound() {
        guard Date().timeIntervalSince(soundReportAt) >= 10 else { return }
        Log.debug("Sound: \(soundIn) pieces in at \(soundRate) Hz, \(soundOut) packets to the phone (\(soundOpus ? "Opus" : "plain")\(macSound ? "" : ", sound off on the phone")\(isAuthed ? "" : ", locked"))")
        soundIn = 0; soundOut = 0; soundReportAt = Date()
    }

    // Something is playing (sound, a video, a slideshow): that counts as use for the idle limit, up to a point
    // (see NanoCore.tickStats). Any thread.
    private let mediaLock = NSLock()
    private var _lastMediaAt = Date.distantPast
    var lastMediaAt: Date { mediaLock.lock(); defer { mediaLock.unlock() }; return _lastMediaAt }
    private func noteMedia() { mediaLock.lock(); _lastMediaAt = Date(); mediaLock.unlock() }
    private(set) var box = CGSize(width: 1280, height: 800)
    /// The phone wants the Duo display (a virtual display shaped like its screen) and how roomy.
    private(set) var nanoOn = false
    /// Frames a second the phone can show: 120 from the iPhone app on a ProMotion screen (net queue).
    private(set) var maxFPS = 60
    /// What to capture and send: 120 only as H.264 to a phone that shows 120 (any thread).
    var streamFPS: Int {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return videoMode && maxFPS >= 120 ? 120 : 60
    }
    private(set) var nanoSize = "default"   // large (bigger text) | default | more (more space)
    /// Remote mode: the phone is just a trackpad and keyboard for a Mac whose screen is elsewhere (a TV
    /// over AirPlay): no video, no Duo display, and the pointer goes anywhere on the desktop (net queue).
    private(set) var remote = false
    var nanoWaitingForUnlock = false
    private(set) var lastMessageAt = Date()

    // shared with the capture thread
    private let pendingLock = NSLock()
    private var pending: FrameBuffer?
    private var hasPending = false
    // Video mode (the phone decodes H.264): the capture thread hands over the pixel buffer itself.
    private var videoMode = false
    /// The phone's app decodes HEVC in hardware: same speed here, a third less data (pendingLock).
    private var hevc = false
    private var pendingPB: CVPixelBuffer?
    private var latestPB: CVPixelBuffer?      // the newest capture, in either mode (to switch to video on a still screen)

    // encode queue, video mode
    private var encoder: H264Encoder?
    private var lastPB: CVPixelBuffer?        // the picture the phone has (or is getting)
    private var encoding = false              // a frame is in the encoder
    private var needKey = true                // next frame must be a key frame
    private var videoFailures = 0             // encoder failures in a row (see videoFailed)
    private static let maxVideoFailures = 3
    private var retryVideoAt = Date.distantPast
    private var videoRetries = 0              // times video was tried again after falling back to JPEG
    private var videoChoice = 0               // pendingLock: goes up when the phone picks video or JPEG
    private lazy var simulatedFailures = core.options.simulate.contains("encoder-failure") ? Session.maxVideoFailures : 0
    private var redo = false                  // the encoder skipped the last picture: encode it again
    private var sharpenLeft = 0               // re-encodes of a still picture, so it sharpens
    private var lastEncodeAt = Date.distantPast
    private var capTimer = false              // a held-back small change is waiting for its turn
    // Through a Tailscale relay: big changes go out coarse, then one sharp frame (see pumpVideo).
    private var relayed = false
    private var soft = false                  // coarse frames went out since the last sharp one
    private var sharpDue = false              // the change stopped: the next encode is the sharp frame
    private var sharpGeneration = 0
    private var coarseRun = (frames: 0, bytes: 0)
    private static let relayLog = LogBudget(perMinute: 6)

    // encode queue
    private let encodeQueue = DispatchQueue(label: "nano.encode", qos: .userInteractive)
    private var working: FrameBuffer?
    private var reference: FrameBuffer?
    private var forceFull = true
    private var outstanding: [UInt32: (at: Date, bytes: Int)] = [:]   // sent, not yet acknowledged
    // Adapting to the network (mobile data, Tailscale relays): round trip measured from frame acks.
    private var srtt = 0.0                    // smoothed round trip, seconds
    private var minRtt = Double.infinity      // the link's own latency, without queueing
    private var recentRtts: [(at: Date, rtt: Double)] = []  // relayed: ordinary frames, the last half second
    private var qualityScale = 1.0            // JPEG quality is lowered while the link is congested
    private var lastAdapt = Date()
    private var congestedFor = 0              // adaptation steps in a row
    /// The round trip queues are judged by. Through a relay, one late ack (it stalls now and then)
    /// or a big frame's own transfer time says nothing about queues: there it's the lowest recent
    /// round trip of an ordinary frame, so only a queue that stays counts.
    private var queueRtt: Double { relayed ? recentRtts.map(\.rtt).min() ?? srtt : srtt }
    /// Queues are building up (acks take much longer than the link's base latency).
    private var congested: Bool { queueRtt > minRtt * 2 + 0.08 }
    /// How much may be in flight: fps ≈ frames in flight / round trip, so on a long round trip
    /// (mobile data, ~100 ms) a few frames in flight mean a low frame rate. The budget is a
    /// congestion window in bytes, delay-based: it grows by what's acknowledged while the round
    /// trip stays near the link's own latency, and shrinks as soon as queues build up (the round
    /// trip grows), so the network's buffers don't fill and add lag. Always at least 2 frames.
    private var canSend: Bool {
        let n = outstanding.count
        if n < 2 { return true }
        if n >= (congested ? 4 : maxInFlight) { return false }
        return outstanding.values.reduce(0) { $0 + $1.bytes } < Int(window)
    }
    private var window = 64_000.0             // bytes allowed in flight
    /// Frames in flight on a clear link: 12, or more on a long round trip (roaming 5G through a far
    /// relay, ~0.45 s), so the picture keeps moving at up to ~60 fps instead of ~25. The delay before a
    /// touch shows stays what the route makes it; the bytes window and the congestion check still apply.
    private var maxInFlight: Int { minRtt.isFinite ? max(12, min(40, Int(minRtt * 70))) : 12 }
    private var lastCut = Date.distantPast
    private var resynced = false              // already resynced during the current silence
    private var lastSendAt = Date.distantPast
    private var frameNo: UInt32 = 0
    private var ended = false
    private var statFrames = 0
    private var statBytes = 0
    private var statEncode = 0.0
    // Regions sent at normal quality that haven't been re-sent sharp yet.
    private var blurry: [IRect] = []
    private var refineGeneration = 0

    init(core: NanoCore, ws: WebSocketConnection, userAgent: String, peer: PeerInfo) {
        Session.counter += 1
        id = Session.counter
        self.core = core
        self.ws = ws
        self.peer = peer
        clientName = Session.deviceName(from: userAgent)
    }

    var isAuthed: Bool {
        if case .authed = stage { return true }
        return false
    }

    /// How long a connection may take to sign in: a pairing waits for Allow on the Mac and the passkey setup.
    var signInWindow: TimeInterval {
        switch stage {
        case .anonymous: return 120
        case .known: return 180
        default: return 300
        }
    }

    var deviceID: String? {
        switch stage {
        case .authed(let id), .known(let id): return id
        default: return nil
        }
    }

    static func deviceName(from ua: String) -> String {
        if ua.contains("iPhone") { return "iPhone" }
        if ua.contains("iPad") { return "iPad" }
        if ua.contains("Android") { return "Android phone" }
        if ua.contains("Macintosh") { return "Mac browser" }
        return "Browser"
    }

    func send(_ json: [String: Any]) { ws.send(json: json) }

    /// Another device took over: close with code 4001 so the phone doesn't fight back.
    func kick() {
        send(["t": "kicked"])
        ws.close(code: 4001)
    }

    /// Where the pointer really is, for the pointer the phone draws (see MacPointer).
    private(set) lazy var pointerEcho = PointerEcho(injector: core.injector) { [weak self] m in self?.send(m) }

    func end() {
        pointerEcho.stop()
        encodeQueue.async {
            self.ended = true
            self.reference = nil
            self.working = nil
            self.encoder?.invalidate()
            self.encoder = nil
            self.lastPB = nil
        }
        pendingLock.lock()
        pendingPB = nil
        latestPB = nil
        pending = nil
        hasPending = false
        pendingLock.unlock()
    }

    // MARK: Messages from the phone (net queue)

    private static let strangerLogs = LogBudget(perMinute: 30)
    private static let authTypes: Set<String> = ["auth", "auth-passkey", "auth-pin", "pair", "passkey-begin",
                                                 "passkey-register", "pin-set", "pair-finish", "lock", "forget"]
    private static let pairingTypes: Set<String> = ["pair", "passkey-begin", "passkey-register", "pin-set", "pair-finish"]
    private static let inputTypes: Set<String> = ["m", "a", "b", "c", "s", "z", "k", "txt", "aux", "act"]

    /// Binary messages: "M" + 16-bit 24 kHz audio from the phone's microphone.
    func handle(binary data: Data) {
        guard isAuthed, core.isActive(self), data.first == 0x4D else { return }
        core.microphone.feed(data.dropFirst())
    }

    func handle(text: String) {
        lastMessageAt = Date()
        guard let data = text.data(using: .utf8),
              let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let t = m["t"] as? String else { return }
        switch t {
        case "ping":
            // Echo only a plain number (before sign-in, anyone can send this).
            let ts = (m["ts"] as? NSNumber)?.doubleValue ?? 0
            return send(["t": "pong", "ts": ts.isFinite ? ts : 0])
        case "log":
            let level = (m["level"] as? String ?? "log").prefix(8)
            let msg = (m["msg"] as? String ?? "").prefix(800).replacingOccurrences(of: "\n", with: " ")
            let line = "📱 \(level): \(msg)"
            // Unlimited once unlocked. Before that, a few lines per connection (pairing problems) and
            // a budget for all of those connections together, so strangers can't fill the log.
            if isAuthed { return Log.info(line) }
            logsBeforeAuth += 1
            guard logsBeforeAuth <= 20 else { return }
            return Session.strangerLogs.log { Log.info(line) }
        case _ where Session.authTypes.contains(t):
            // On the local network (anyone on a shared Wi-Fi can reach it), paired iPhones may unlock,
            // but nobody can start pairing: that's only through Tailscale.
            if peer.local && Session.pairingTypes.contains(t) { return }
            return core.auth.handle(t, m, from: self)
        case "prefs":
            if isAuthed { core.auth.savePrefs(m["v"], for: clientName) }
            return
        default:
            break
        }
        // Everything else needs an unlocked phone, and only the phone in control may send input
        // (another unlocked connection may be about to say hello and take over).
        guard isAuthed, core.isActive(self) || t == "hello" else { return }
        if Session.inputTypes.contains(t) { lastInputAt = Date() }
        let inj = core.injector
        switch t {
        case "m":
            inj.moveBy(dx: num(m["x"]), dy: num(m["y"]))
            pointerEcho.applied(m["q"])
        case "a":
            inj.moveTo(nx: num(m["x"]), ny: num(m["y"]))
            pointerEcho.applied(m["q"])
        case "b": inj.button(int(m["b"]), down: int(m["d"]) == 1, clicks: int(m["n"], 1), flags: Session.flags(int(m["mod"])))
        case "c": inj.click(int(m["b"]), clicks: int(m["n"], 1), flags: Session.flags(int(m["mod"])))
        case "s":
            // p: "e" the fingers lifted, "me" the glide stopped; m: 1 a glide (momentum) step.
            if let p = m["p"] as? String { inj.scrollEnded(momentum: p == "me") }
            else { inj.scroll(dx: num(m["x"]), dy: num(m["y"]), momentum: int(m["m"]) == 1) }
        case "k": inj.key(UInt16(clamping: int(m["c"])), down: int(m["d"]) == 1, flags: Session.flags(int(m["mod"])), isRepeat: int(m["r"]) == 1)
        case "txt": if let s = m["s"] as? String, !s.isEmpty { inj.type(s) }
        case "aux": inj.aux(Int32(clamping: int(m["k"])), down: int(m["d"]) == 1)
        case "act": if let a = m["a"] as? String { inj.action(a) }
        case "rel": inj.releaseAll()
        case "shot":
            let r = CGRect(x: num(m["x"]), y: num(m["y"]), width: num(m["w"]), height: num(m["h"]))
            Screenshot.capture(display: core.source.info, rect: r) { [weak self] ok in
                self?.core.server.queue.async { self?.send(["t": "shot-done", "ok": ok]) }
            }
        case "sound":
            macSound = (m["on"] as? Bool) ?? false
            if let c = m["codec"] as? String { soundOpus = c == "opus" }
            let sound = macSound
            DispatchQueue.main.async { [weak self] in self?.core.muteSpeakers(sound) }
        case "z": if let p = m["p"] as? String { inj.magnify(phase: p, amount: num(m["m"])) }
        case "mic":
            let on = (m["on"] as? Bool) ?? false
            DispatchQueue.main.async { [weak self] in self?.core.setMicrophone(on, for: self) }
        case "hit":
            // Where the phone's finger just went down (or under the pointer, from the trackpad): is it
            // a text field? Without the keyboard layout the phone then shows its own keyboard.
            // Off the network queue: Accessibility can be slow.
            let id = m["id"] ?? 0, x = num(m["x"]), y = num(m["y"]), atPointer = m["x"] == nil
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let text = atPointer ? inj.isTextFieldUnderPointer() : inj.isTextField(nx: x, ny: y)
                self?.send(["t": "hit", "id": id, "text": text])
            }
        case "ack": ack(UInt32(truncatingIfNeeded: int(m["f"])))
        case "hello":
            // HEVC off for now: the iPhone shows the encoder's padding (the picture's width rounded up to a
            // whole block) as a dotted strip on the right edge. H.264 doesn't. Re-enable once that's handled.
            pendingLock.lock(); hevc = false && ((m["hevc"] as? Bool) ?? false); pendingLock.unlock()
            soundOpus = (m["soundCodec"] as? String) == "opus"
            setVideo((m["codec"] as? String) == "h264")
            macSound = (m["sound"] as? Bool) ?? false
            maxFPS = int(m["fps"], 60) >= 120 ? 120 : 60
            let clip = (m["clip"] as? Bool) ?? false
            DispatchQueue.main.async { [weak self] in self?.core.clipboard.enabled = clip }
            let sound = macSound
            DispatchQueue.main.async { [weak self] in self?.core.muteSpeakers(sound) }
            readBox(m["box"])
            if let q = (m["q"] as? String).flatMap(Quality.init(rawValue:)) { quality = q }
            readNano(m["nano"])
            remote = (m["remote"] as? Bool) ?? false
            core.startStreaming(for: self)
        case "mode":
            // Remote mode on or off (the Layout setting), with the Duo display wanted otherwise.
            remote = (m["remote"] as? Bool) ?? false
            readNano(m["nano"])
            readBox(m["box"])
            Log.info("📱 \(clientName): \(remote ? "Remote mode (trackpad and keyboard only)" : "screen on the phone again")")
            core.startStreaming(for: self)
        case "nano":
            let before = (nanoOn, nanoSize)
            readNano(m)
            readBox(m["box"])
            core.startStreaming(for: self, picked: before != (nanoOn, nanoSize))
        case "resize":
            readBox(m["box"])
            core.reconfigure(self)
        case "quality":
            if let q = (m["q"] as? String).flatMap(Quality.init(rawValue:)) {
                quality = q
                core.reconfigure(self)
            }
        case "refresh": refresh()
        case "codec":
            let before = streamFPS
            setVideo((m["c"] as? String) == "h264")
            if streamFPS != before { core.startStreaming(for: self, reshape: false) }
        case "clip":
            DispatchQueue.main.async { [weak self] in self?.core.clipboard.apply(m) }
        case "clip-sync":
            let on = (m["on"] as? Bool) ?? false
            DispatchQueue.main.async { [weak self] in self?.core.clipboard.enabled = on }
        case "fps":
            let before = streamFPS
            maxFPS = int(m["fps"], 60) >= 120 ? 120 : 60
            if streamFPS != before {
                Log.info("📱 \(clientName): \(streamFPS) frames a second")
                core.startStreaming(for: self, reshape: false)
            }
        case "key": requestKeyFrame()
        case "bye": core.endSession(self)
        case "display": core.switchDisplay(self, index: int(m["i"], -1))
        default:
            Log.debug("Unknown message \(t)")
        }
    }

    private func readNano(_ v: Any?) {
        guard let n = v as? [String: Any] else { return }
        // `chosen`: turned on by hand. Pages from before it was off by default ask for the Duo display by
        // themselves, and a phone can go on showing its stored old page for a while after an update: the
        // Mac's screen must not change size for those.
        let on = (n["on"] as? Bool) ?? false, chosen = (n["chosen"] as? Bool) ?? false
        if on && !chosen { Log.info("📱 \(clientName): an older page asked for the Duo display: keeping the Mac's own screen") }
        nanoOn = on && chosen
        if let size = n["size"] as? String, ["large", "default", "more"].contains(size) { nanoSize = size }
    }

    private func readBox(_ v: Any?) {
        guard let a = v as? [Any], a.count == 2 else { return }
        box = CGSize(width: min(20_000, max(240, num(a[0]))), height: min(20_000, max(160, num(a[1]))))
    }

    /// Numbers from the phone. Never infinite or NaN ("1e999" reads as infinity): turning one into an integer
    /// later (mouse deltas, scroll steps) would crash the app. Large but finite values are clamped where used.
    private func num(_ v: Any?) -> Double {
        let d = (v as? NSNumber)?.doubleValue ?? 0
        return d.isFinite ? max(-1e6, min(1e6, d)) : 0
    }
    private func int(_ v: Any?, _ d: Int = 0) -> Int {
        guard let n = v as? NSNumber, n.doubleValue.isFinite, abs(n.doubleValue) < 1e15 else { return d }
        return n.intValue
    }

    static func flags(_ mask: Int) -> CGEventFlags {
        var f: CGEventFlags = []
        if mask & 1 != 0 { f.insert(.maskShift) }
        if mask & 2 != 0 { f.insert(.maskControl) }
        if mask & 4 != 0 { f.insert(.maskAlternate) }
        if mask & 8 != 0 { f.insert(.maskCommand) }
        return f
    }

    // MARK: Frames

    /// Capture thread.
    func ingest(_ pb: CVPixelBuffer) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        pendingLock.lock()
        latestPB = pb
        if videoMode {
            pendingPB = pb
            hasPending = true
            pendingLock.unlock()
            encodeQueue.async { self.pump() }
            return
        }
        if pending == nil || pending!.width != w || pending!.height != h {
            pending = FrameBuffer(width: w, height: h)
        }
        pending!.copy(from: pb)
        hasPending = true
        pendingLock.unlock()
        encodeQueue.async { self.pump() }
    }

    private func ack(_ id: UInt32) {
        encodeQueue.async {
            if let o = self.outstanding.removeValue(forKey: id) {
                self.resynced = false
                self.measure(rtt: Date().timeIntervalSince(o.at), bytes: o.bytes)
                self.adjustWindow(acked: o.bytes)
            }
            self.pump()
        }
    }

    /// encode queue
    private func measure(rtt: Double, bytes: Int) {
        srtt = srtt == 0 ? rtt : srtt * 0.8 + rtt * 0.2
        // Slowly forget the minimum, so a network change (Wi-Fi → 5G) is picked up.
        minRtt = min(minRtt == .infinity ? rtt : minRtt * 1.002, rtt)
        let now = Date()
        if relayed && bytes < 32_000 {
            recentRtts.append((now, rtt))
            // The last half second, but at least 4 (after a still moment there are few).
            while recentRtts.count > 4 && now.timeIntervalSince(recentRtts[0].at) > 0.5 { recentRtts.removeFirst() }
        }
        guard now.timeIntervalSince(lastAdapt) > 0.4 else { return }
        lastAdapt = now
        if congested {
            congestedFor += 1
            // Through a relay only once it lasts: its stalls pass by themselves.
            if !relayed || congestedFor >= 2 { qualityScale = max(0.45, qualityScale * 0.85) }
        } else {
            congestedFor = 0
            if queueRtt < minRtt * 1.5 + 0.04 { qualityScale = min(1, qualityScale + (relayed ? 0.1 : 0.05)) }
        }
        encoder?.setBitrate(videoBitrate)
    }

    /// encode queue
    private func adjustWindow(acked: Int) {
        // Queueing: the round trip is ~50 ms over the link's own. On mobile data that's already
        // felt, so back off then rather than when it has doubled (which let 16 frames pile up).
        if queueRtt > minRtt * 1.3 + 0.05 {
            // At most one cut per round trip: the acks in flight still reflect the old window.
            guard Date().timeIntervalSince(lastCut) > max(srtt, 0.05) else { return }
            window = max(32_000, window * 0.7)
            lastCut = Date()
        } else if queueRtt < minRtt * 1.2 + 0.02 {
            window = min(2_000_000, window + Double(acked))
        }
    }

    /// The Tailscale path is relayed (or went direct): see pumpVideo and queueRtt.
    func setRelayed(_ on: Bool) {
        encodeQueue.async {
            self.relayed = on
            if !on { self.recentRtts.removeAll() }
        }
    }

    func refresh() {
        encodeQueue.async {
            self.forceFull = true
            self.needKey = true
            self.pump()
        }
    }

    /// Capture (re)started (a new shape, the Duo display, the screen woke): frames still in flight belong to the
    /// old picture and their late acks would read as a slow network and cut the quality. Start the measuring over;
    /// the link's own latency (minRtt) is kept.
    func resetFlow() {
        encodeQueue.async {
            self.outstanding.removeAll()
            self.srtt = 0
            self.recentRtts.removeAll()
            self.congestedFor = 0
            self.qualityScale = 1
            self.lastAdapt = Date()
            self.resynced = false
            self.encoder?.setBitrate(self.videoBitrate)
            self.pump()
        }
    }

    /// The phone can decode H.264 (or stopped wanting it): switch how frames are sent.
    func setVideo(_ on: Bool) {
        pendingLock.lock()
        videoChoice += 1
        pendingLock.unlock()
        encodeQueue.async { self.videoRetries = 0 }
        switchVideo(on)
    }

    private func switchVideo(_ on: Bool) {
        pendingLock.lock()
        let changed = videoMode != on
        videoMode = on
        pendingPB = nil
        hasPending = false
        let latest = latestPB
        pendingLock.unlock()
        guard changed else { return }
        pendingLock.lock(); let codec = hevc ? "HEVC" : "H.264"; pendingLock.unlock()
        Log.info("📱 \(clientName): \(on ? "\(codec) video" : "JPEG tiles")\(soundOpus ? ", Opus sound" : "")")
        encodeQueue.async {
            self.encoder?.invalidate()
            self.encoder = nil
            self.lastPB = on ? latest : nil // start from the picture on screen, even if it's still
            self.needKey = true
            self.forceFull = true
            self.reference = nil
            self.videoFailures = 0
            if !on, let latest { // JPEG: start from the picture on screen too
                let f = FrameBuffer(width: CVPixelBufferGetWidth(latest), height: CVPixelBufferGetHeight(latest))
                f.copy(from: latest)
                self.reference = f
            }
            self.outstanding.removeAll()
            self.pump()
        }
    }

    /// The phone's decoder lost track (an error, a gap): start again from a key frame.
    func requestKeyFrame() {
        encodeQueue.async {
            self.needKey = true
            self.pump()
        }
    }

    // Twice the frames don't need twice the bits (each says less), but a bit more.
    private var videoBitrate: Int { Int(quality.videoBitrate * qualityScale * (streamFPS >= 120 ? 1.4 : 1)) }

    /// encode queue
    private func pump() {
        guard !ended else { return }
        if !canSend {
            // No acks for a while (lost message, busy phone): resync once, then wait for an ack
            // before trying again so a sleeping phone doesn't get buried in frames.
            // (On a slow link a frame can legitimately take a while: don't resend a big full frame too soon.)
            guard !resynced, Date().timeIntervalSince(lastSendAt) > max(2.5, srtt * 4) else { return }
            Log.debug("No frame acks for a while; resyncing")
            outstanding.removeAll()
            resynced = true
            forceFull = true
            needKey = true
        }
        pendingLock.lock()
        if videoMode {
            pendingLock.unlock()
            return pumpVideo()
        }
        let fresh = hasPending
        if fresh {
            swap(&pending, &working)
            hasPending = false
        }
        pendingLock.unlock()

        if fresh, let frame = working {
            encodeAndSend(frame)
            swap(&working, &reference)
        } else if forceFull, let ref = reference {
            encodeAndSend(ref)
        }
    }

    /// encode queue
    private func encodeAndSend(_ frame: FrameBuffer) {
        let w = frame.width, h = frame.height
        let full = forceFull || reference == nil || reference!.width != w || reference!.height != h || reference === frame
        var rects: [IRect]
        if full {
            rects = [IRect(x: 0, y: 0, w: w, h: h)]
        } else {
            rects = TileDiff.diff(frame, reference!)
            if rects.isEmpty { return }
            if rects.reduce(0, { $0 + $1.area }) > w * h * 55 / 100 {
                rects = [IRect(x: 0, y: 0, w: w, h: h)]
            }
        }
        forceFull = false
        if full { blurry = [IRect(x: 0, y: 0, w: w, h: h)] } else { addBlurry(rects) }
        send(frame: frame, rects: TileDiff.split(rects), quality: max(0.3, quality.jpegQuality * qualityScale), full: full)
        scheduleRefine()
    }

    private func addBlurry(_ rects: [IRect]) {
        blurry.append(contentsOf: rects)
        if blurry.count > 40 { blurry = TileDiff.merge(blurry) }
    }

    /// Once the screen has been still for a moment, re-send the recently changed areas at high quality.
    private func scheduleRefine(after delay: Double = 0.3) {
        refineGeneration += 1
        let gen = refineGeneration
        encodeQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, gen == self.refineGeneration, !self.ended else { return }
            self.refine()
        }
    }

    /// encode queue
    private func refine() {
        if encoder != nil { return sharpen() }
        guard !blurry.isEmpty, let ref = reference else { return }
        pendingLock.lock()
        let busy = hasPending
        pendingLock.unlock()
        if busy || !outstanding.isEmpty || congested {
            scheduleRefine(after: 0.2)
            return
        }
        let rects = TileDiff.merge(blurry)
        blurry = []
        let area = rects.reduce(0) { $0 + $1.area }
        let full = area > ref.width * ref.height * 6 / 10
        let todo = full ? [IRect(x: 0, y: 0, w: ref.width, h: ref.height)] : rects
        send(frame: ref, rects: TileDiff.split(todo), quality: quality.refineQuality, full: false)
    }

    /// encode queue: JPEG-encode `rects` of `frame` and send them as one message.
    private func send(frame: FrameBuffer, rects: [IRect], quality q: Double, full: Bool) {
        let w = frame.width, h = frame.height
        let t0 = Date()
        var payloads = [Data?](repeating: nil, count: rects.count)
        payloads.withUnsafeMutableBufferPointer { buf in
            DispatchQueue.concurrentPerform(iterations: rects.count) { i in
                buf[i] = JPEGEncoder.encode(frame, rects[i], quality: q)
            }
        }
        statEncode += Date().timeIntervalSince(t0)

        var parts: [(IRect, Data)] = []
        for (r, p) in zip(rects, payloads) { if let p { parts.append((r, p)) } }
        guard parts.count == rects.count else {
            Log.warn("JPEG encoding failed; sending a full frame next")
            forceFull = true
            return
        }

        let (cx, cy) = pointer(w, h)

        frameNo &+= 1
        let total = parts.reduce(0) { $0 + $1.1.count }
        var msg = Data(capacity: 16 + parts.count * 12 + total)
        msg.append(1)                          // type: frame
        msg.append(full ? 1 : 0)               // flags: bit0 = full frame
        msg.appendLE(UInt16(parts.count))
        msg.appendLE(frameNo)
        msg.appendLE(UInt16(w))
        msg.appendLE(UInt16(h))
        msg.appendLE(cx)
        msg.appendLE(cy)
        for (r, p) in parts {
            msg.appendLE(UInt16(r.x)); msg.appendLE(UInt16(r.y))
            msg.appendLE(UInt16(r.w)); msg.appendLE(UInt16(r.h))
            msg.appendLE(UInt32(p.count))
        }
        for (_, p) in parts { msg.append(p) }
        ws.send(binary: msg)

        outstanding[frameNo] = (Date(), msg.count)
        lastSendAt = Date()
        statFrames += 1
        statBytes += msg.count
    }

    // MARK: Video (H.264)

    /// encode queue: encode the newest picture, one at a time and within the in-flight budget.
    private func pumpVideo() {
        guard !encoding, Date() >= retryVideoAt else { return }
        pendingLock.lock()
        var fresh = hasPending ? pendingPB : nil
        pendingLock.unlock()
        // A small change (a spinner, a blinking cursor, a slowly moving wallpaper) right after the last frame
        // waits for its turn: at most 30 of those a second instead of 60–120, which saves both batteries. A
        // change after a pause still goes out at once, and so does anything bigger. Not while you're moving
        // the pointer, scrolling or typing (the last second): the pointer and the letters move at full speed.
        if let f = fresh, let last = lastPB, !needKey, Date().timeIntervalSince(lastInputAt) > 1 {
            let share = Session.changedShare(f, last)
            if share > 0.05 { noteMedia() }
            let wait = 1.0 / 30 - Date().timeIntervalSince(lastEncodeAt)
            if share < 0.005, wait > 0 {
                if !capTimer {
                    capTimer = true
                    encodeQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
                        guard let self else { return }
                        self.capTimer = false
                        self.pump()
                    }
                }
                return
            }
        }
        pendingLock.lock()
        if fresh != nil, pendingPB === fresh { pendingPB = nil; hasPending = false } else if hasPending {
            fresh = pendingPB // a newer one came in meanwhile
            pendingPB = nil
            hasPending = false
        }
        pendingLock.unlock()
        // The sharp frame waits while the link is queued up (unless nothing is in flight any more).
        let sharp = sharpDue && (outstanding.isEmpty || !congested)
        // Nothing new, but the phone needs a key frame (a refresh, a decoder error), the sharp frame
        // or the picture the encoder skipped: the last picture.
        guard let pb = fresh ?? (needKey || sharp || redo ? lastPB : nil) else { return }
        redo = false
        // Through a relay a big change (switching screens, scrolling, a video) goes out coarse: about
        // a third of the data, so it arrives sooner and the motion keeps flowing. 0.2 s after the
        // last one, one sharp frame. The rest of the time (typing, a moving wallpaper) as usual,
        // but no finer than text needs.
        let big = relayed && fresh != nil && lastPB.map { Session.changedShare(pb, $0) > 0.05 } ?? false
        lastPB = pb
        let detail = big ? .coarse : sharp ? .sharp : usualDetail
        encodeVideo(pb, detail: detail)
        if big {
            soft = true
            sharpDue = false
            scheduleSharp()
        } else if sharp {
            soft = false
            sharpDue = false
        }
        sharpenLeft = detail == usualDetail ? 2 : 0
        scheduleRefine()
    }

    /// Through a relay, no finer than text needs (see H264Encoder.Detail).
    private var usualDetail: H264Encoder.Detail { relayed ? .enough : .normal }

    /// encode queue
    private func scheduleSharp() {
        sharpGeneration += 1
        let gen = sharpGeneration
        encodeQueue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, gen == self.sharpGeneration, !self.ended, self.soft else { return }
            self.sharpDue = true
            self.pump()
        }
    }

    /// Share of the picture that changed a lot (sampled every 8 pixels, green channel): high when
    /// switching screens (60–90 %), sliding between Spaces or scrolling (5–40 %), about 0 when typing
    /// or under a slowly moving wallpaper.
    private static func changedShare(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        guard a !== b, CVPixelBufferGetPixelFormatType(a) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_32BGRA else { return 0 }
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        guard w == CVPixelBufferGetWidth(b), h == CVPixelBufferGetHeight(b) else { return 1 }
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        guard let pa = CVPixelBufferGetBaseAddress(a)?.assumingMemoryBound(to: UInt8.self),
              let pb = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let ra = CVPixelBufferGetBytesPerRow(a), rb = CVPixelBufferGetBytesPerRow(b)
        var changed = 0, total = 0
        for y in stride(from: 4, to: h, by: 8) {
            let rowA = pa + y * ra + 1, rowB = pb + y * rb + 1
            for x in stride(from: 16, to: w * 4, by: 32) {
                if abs(Int(rowA[x]) - Int(rowB[x])) > 24 { changed += 1 }
                total += 1
            }
        }
        return total > 0 ? Double(changed) / Double(total) : 0
    }

    /// encode queue
    private func encodeVideo(_ pb: CVPixelBuffer, detail: H264Encoder.Detail) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let fps = streamFPS
        pendingLock.lock(); let wantHEVC = hevc; pendingLock.unlock()
        if encoder == nil || encoder!.width != w || encoder!.height != h || encoder!.fps != fps || encoder!.hevc != wantHEVC {
            encoder?.invalidate()
            encoder = H264Encoder(width: w, height: h, bitrate: videoBitrate, fps: fps, hevc: wantHEVC)
            if encoder == nil && wantHEVC { // this Mac can't: H.264 from now on
                pendingLock.lock(); hevc = false; pendingLock.unlock()
                encoder = H264Encoder(width: w, height: h, bitrate: videoBitrate, fps: fps)
            }
            needKey = true
            if simulatedFailures > 0 {
                simulatedFailures -= 1
                return videoFailed()
            }
            guard encoder != nil else { return videoFailed() }
        }
        let key = needKey
        needKey = false
        encoding = true
        lastEncodeAt = Date()
        let t0 = Date()
        encoder!.encode(pb, key: key, detail: detail) { [weak self] result in
            guard let self else { return }
            self.encodeQueue.async {
                self.encoding = false
                self.statEncode += Date().timeIntervalSince(t0)
                switch result {
                case .frame(let out) where !self.ended:
                    self.videoFailures = 0
                    self.sendVideo(out, w, h)
                    self.noteDetail(detail, bytes: out.data.count)
                case .skipped:
                    // Dropped by the rate control: the phone's pictures still follow on. Encode that
                    // picture again, unless the sharp frame (tried again) will show it anyway.
                    if key { self.needKey = true }
                    if detail == .sharp { self.soft = true; self.sharpDue = true } else if detail != .coarse { self.redo = true }
                case .failed where !self.ended:
                    return self.videoFailed()
                default:
                    self.needKey = true
                }
                self.pump()
            }
        }
    }

    /// encode queue: the encoder broke (or can't be made). A broken one stays broken, so make a new one, after
    /// a moment; when that keeps failing, JPEG tiles, which need no encoder.
    private func videoFailed() {
        encoder?.invalidate()
        encoder = nil
        needKey = true
        videoFailures += 1
        guard videoFailures < Session.maxVideoFailures else {
            Log.warn("The video encoder failed \(videoFailures) times in a row: sending JPEG tiles instead")
            switchVideo(false)
            // What broke it (sleep, a graphics reset) usually passes: try again after 1, 2 and 4 minutes,
            // unless the phone picks something else meanwhile.
            guard videoRetries < 3 else { return }
            let minutes = Double(1 << videoRetries)
            videoRetries += 1
            pendingLock.lock(); let choice = videoChoice; pendingLock.unlock()
            let delay = core.options.simulate.contains("encoder-failure") ? 3 : minutes * 60
            encodeQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.ended else { return }
                self.pendingLock.lock(); let same = self.videoChoice == choice; self.pendingLock.unlock()
                guard same else { return }
                Log.info("Trying video again")
                self.switchVideo(true)
            }
            return
        }
        Log.warn("The video encoder failed: making a new one")
        retryVideoAt = Date().addingTimeInterval(0.25 * Double(videoFailures))
        encodeQueue.asyncAfter(deadline: .now() + 0.25 * Double(videoFailures) + 0.01) { [weak self] in self?.pump() }
    }

    /// encode queue: what a change cost through the relay, for the log (a few lines a minute).
    private func noteDetail(_ detail: H264Encoder.Detail, bytes: Int) {
        switch detail {
        case .coarse:
            coarseRun.frames += 1
            coarseRun.bytes += bytes
        case .sharp:
            let run = coarseRun
            coarseRun = (0, 0)
            Session.relayLog.log {
                Log.info("Relayed: a big change went out as \(run.frames) coarse frame(s), \(run.bytes / 1024) KB, then a sharp one, \(bytes / 1024) KB")
            }
        case .normal, .enough:
            break
        }
    }

    /// encode queue: once the screen has been still for a moment, encode the same picture again
    /// (twice): the encoder spends those bits on detail, so text that moved comes back crisp.
    private func sharpen() {
        guard sharpenLeft > 0, let pb = lastPB else { return }
        pendingLock.lock()
        let busy = hasPending
        pendingLock.unlock()
        if busy || encoding || !outstanding.isEmpty || congested {
            scheduleRefine(after: 0.2)
            return
        }
        sharpenLeft -= 1
        encodeVideo(pb, detail: usualDetail)
        if sharpenLeft > 0 { scheduleRefine(after: 0.25) }
    }

    /// encode queue. Messages: [4] config (before each key frame), [3] a frame:
    ///   [4][codec length][width u16][height u16][codec ascii][avcC]
    ///   [3][flags: bit0 key][0 u16][frame u32][width u16][height u16][pointer x u16][pointer y u16][AVCC]
    private func sendVideo(_ out: H264Encoder.Output, _ w: Int, _ h: Int) {
        if let c = out.config {
            var cfg = Data()
            cfg.append(4)
            cfg.append(UInt8(c.codec.utf8.count))
            cfg.appendLE(UInt16(w))
            cfg.appendLE(UInt16(h))
            cfg.append(contentsOf: Array(c.codec.utf8))
            cfg.append(c.avcC)
            ws.send(binary: cfg)
        }
        let (cx, cy) = pointer(w, h)
        frameNo &+= 1
        var msg = Data(capacity: 16 + out.data.count)
        msg.append(3)
        msg.append(out.key ? 1 : 0)
        msg.appendLE(UInt16(0))
        msg.appendLE(frameNo)
        msg.appendLE(UInt16(w))
        msg.appendLE(UInt16(h))
        msg.appendLE(cx)
        msg.appendLE(cy)
        msg.append(out.data)
        ws.send(binary: msg)
        outstanding[frameNo] = (Date(), msg.count)
        lastSendAt = Date()
        statFrames += 1
        statBytes += msg.count
    }

    /// Pointer position in stream pixels, so the phone can keep it in view when zoomed in.
    private func pointer(_ w: Int, _ h: Int) -> (UInt16, UInt16) {
        let bounds = core.injector.bounds
        let loc = core.injector.pointerLocation()
        guard bounds.width > 0, bounds.contains(loc) else { return (.max, .max) }
        return (UInt16(clamping: Int((loc.x - bounds.minX) / bounds.width * Double(w))),
                UInt16(clamping: Int((loc.y - bounds.minY) / bounds.height * Double(h))))
    }

    /// The log lines about a slow picture: a few a minute. encode queue
    let slowStats = LogBudget(perMinute: 4)

    /// Returns and resets counters (frames, bytes, seconds spent encoding), plus round trip and quality scale.
    func takeStats(_ done: @escaping (Int, Int, Double, Double, Double) -> Void) {
        encodeQueue.async {
            let s = (self.statFrames, self.statBytes, self.statEncode)
            self.statFrames = 0
            self.statBytes = 0
            self.statEncode = 0
            done(s.0, s.1, s.2, self.srtt, self.qualityScale)
        }
    }
}
