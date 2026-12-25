import AppKit
import CoreGraphics
import CGVirtualDisplayPrivate

/// The "Duo display": a virtual display shaped exactly like the phone's screen half.
/// The Mac's screens all mirror it, so the phone shows the whole desktop edge to edge
/// (and the Mac's own screens show the same desktop, letterboxed).
///
/// Display changes use `.forAppOnly`, and the virtual display belongs to this process,
/// so everything reverts by itself if the helper quits or crashes.
///
/// macOS can take many seconds over a display change (44 s once, 2026-12-24), so all of it happens on
/// `queue`, never on the main thread. Only `displayID` and `isActive` may be read from elsewhere.
final class NanoDisplay {
    let queue = DispatchQueue(label: "nano.display", qos: .userInitiated)
    private var display: CGVirtualDisplay? {
        didSet {
            let id = display?.displayID
            idLock.lock(); _displayID = id; idLock.unlock()
        }
    }
    private let idLock = NSLock()
    private var _displayID: CGDirectDisplayID?
    private(set) var points: (w: Int, h: Int)?
    /// Refresh rate to ask for: 120 when the phone shows 120 frames a second (the iPhone app), else 60.
    var hz = 60
    private var appliedHz = 0
    private(set) var mirrored: [CGDirectDisplayID] = []
    /// When the current Duo display was made: a fresh one is never "left from before".
    private(set) var createdAt = Date.distantPast
    private var serial: UInt32 = 1

    /// Any thread.
    var displayID: CGDirectDisplayID? { idLock.lock(); defer { idLock.unlock() }; return _displayID }
    var isActive: Bool { displayID != nil }

    /// Waits without freezing the app: a plain sleep on `queue` (which has no run loop to run), the run
    /// loop on the main thread (--nano-selftest).
    static func pause(_ seconds: TimeInterval) {
        if Thread.isMainThread { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        else { Thread.sleep(forTimeInterval: seconds) }
    }

    /// Whether the display got its sharp 2× mode (otherwise everything looks half size).
    private(set) var isRetina = false

    /// macOS took too long over the last setup: a sign the window server is in trouble.
    private(set) var stalled = false
    private var setupStarted = Date()
    private var settling: TimeInterval = 0      // our own waiting since then: not macOS being slow

    /// The heights this display offers for its width: every shape the phone has asked for (upright, sideways,
    /// folded…), so turning or folding it is a mode switch (0.4 s, capture carries on) instead of a new display
    /// (about 2 s, and capture starting over).
    private var shapes: [Int] = []
    private var appliedRate = 60

    /// Shapes seen before, per width and refresh rate, newest first (kept across launches).
    private static let shapesKey = "nanoShapes"
    private static func remember(width w: Int, height h: Int, hz: Int) -> [Int] {
        var all = UserDefaults.standard.dictionary(forKey: shapesKey) ?? [:]
        var list = (all["\(w)@\(hz)"] as? [Int]) ?? []
        list.removeAll { $0 == h }
        list.insert(h, at: 0)
        list = Array(list.prefix(6))
        all["\(w)@\(hz)"] = list
        UserDefaults.standard.set(all, forKey: shapesKey)
        return list
    }

    /// Whether `ensure` would replace the current display with a new one, rather than switch its mode.
    func wouldReplace(width w: Int, height h: Int) -> Bool {
        guard display != nil, let p = points else { return false }
        return p.w != w || appliedHz != hz || !shapes.contains(h)
    }

    /// Creates the display if needed and sets its size in points (rendered at 2×, Retina).
    /// `attempts`: how often to ask for the Retina mode. Fewer while trying out sizes: one macOS doesn't
    /// render sharp is refused every time.
    /// `mirror`: also have the Mac's screens mirror a new display, in the same step (see switchAndMirror).
    /// Returns the display ID, or nil if macOS refused.
    func ensure(width w: Int, height h: Int, attempts: Int = 4, mirror: Bool = false) -> CGDirectDisplayID? {
        setupStarted = Date()
        settling = 0
        stalled = false
        let heights = NanoDisplay.remember(width: w, height: h, hz: hz)
        // Replacing an existing display's modes often leaves it stuck in 1× mode (macOS refuses the Retina mode,
        // error 1001), but switching between modes it was made with works. So a shape it already offers is a mode
        // switch; another width, refresh rate or a new shape needs a fresh display, made with all known shapes.
        if wouldReplace(width: w, height: h) {
            retire()
            serial = serial % 4 + 1 // the old one may linger a moment: don't collide with it
        }
        if display == nil {
            finishRetiring(settle: true)
            let d = CGVirtualDisplayDescriptor()
            d.setDispatchQueue(DispatchQueue.main)
            d.name = "MacPocket"
            d.maxPixelsWide = 4096
            d.maxPixelsHigh = 4096
            d.sizeInMillimeters = CGSize(width: 300, height: 200)
            d.vendorID = 0x4E41  // stable IDs: macOS remembers the arrangement for this display
            d.productID = 0x4E4F
            // A Duo display left by an earlier run (macOS doesn't always remove it while the Mac is
            // locked with the lid closed) blocks a new one with the same serial: try the others.
            var made: CGVirtualDisplay?
            for k in 0..<4 {
                let n = UInt32((Int(serial) - 1 + k) % 4 + 1)
                d.serialNum = n
                if let v = CGVirtualDisplay(descriptor: d), v.displayID != 0 {
                    if k > 0 { Log.info("Duo display: serial \(serial) was taken, using \(n)") }
                    serial = n
                    made = v
                    break
                }
            }
            guard let v = made else {
                Log.warn("Couldn't create the Duo display")
                return nil
            }
            display = v
            points = nil
            Log.info("Duo display created (id \(v.displayID))")
            createdAt = Date()
            // Its modes, once: every known shape, Retina (2×) and 1×.
            func settings(_ rate: Int) -> CGVirtualDisplaySettings {
                let s = CGVirtualDisplaySettings()
                s.hiDPI = 1
                s.modes = heights.flatMap { hh in [
                    CGVirtualDisplayMode(width: UInt(w * 2), height: UInt(hh * 2), refreshRate: Double(rate)),
                    CGVirtualDisplayMode(width: UInt(w), height: UInt(hh), refreshRate: Double(rate)),
                ] }
                return s
            }
            var rate = hz
            if !v.apply(settings(rate)) {
                guard rate != 60, v.apply(settings(60)) else {
                    Log.warn("The Duo display rejected \(w)×\(h)")
                    display = nil
                    return nil
                }
                Log.warn("The Duo display rejected \(rate) Hz: 60 Hz instead")
                rate = 60
            }
            appliedHz = hz // what was asked (so a refusal isn't retried each time)
            appliedRate = rate
            shapes = heights
        }
        guard let v = display else { return nil }
        if points?.w != w || points?.h != h {
            // A shape it already offers, while the Mac's screens mirror it: try the switch as it is. Stopping and
            // starting the mirroring again around it takes 2–3 s. If macOS refuses (error 1001, as it can for a
            // mirrored display), the way below: stop mirroring, switch, and the caller mirrors again.
            if points != nil, !mirrored.isEmpty, switchMirrored(v.displayID, w, h) {
                points = (w, h)
                isRetina = true
                Log.info("Duo display switched to \(w)×\(h) pt at \(appliedRate) Hz (mirroring kept)")
                return v.displayID
            }
            stopMirroring()
            let switching = points != nil
            points = (w, h)
            if mirror, !switching, switchAndMirror(v.displayID, w, h) {
                isRetina = true
                Log.info("Duo display set to \(w)×\(h) pt at \(appliedRate) Hz, mirrored by \(mirrored.map(String.init).joined(separator: ", "))")
                return v.displayID
            }
            if stalled { isRetina = false; return v.displayID } // more display changes would only hang too
            isRetina = selectRetinaMode(v.displayID, w, h, attempts: attempts)
            Log.info("Duo display \(switching ? "switched" : "set") to \(w)×\(h) pt at \(appliedRate) Hz")
        }
        return v.displayID
    }

    /// One try at giving a new display its HiDPI w×h mode and having the Mac's screens mirror it, as one display
    /// change instead of two in a row: every app redraws after each, and the second one coming while macOS was
    /// still busy with the first is what hung the window server (2026-12-24). Quicker, too.
    /// False if it didn't take: then one after the other, as before.
    private func switchAndMirror(_ id: CGDirectDisplayID, _ w: Int, _ h: Int) -> Bool {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        var mode: CGDisplayMode?
        for _ in 0..<20 { // the modes of a new display take a moment to show up
            mode = ((CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? [])
                .first { $0.width == w && $0.height == h && $0.pixelWidth == w * 2 }
            if mode != nil { break }
            NanoDisplay.pause(0.05)
        }
        guard let mode, waitUntilReady(id, timeout: 2) else { return false }
        let targets = mirrorTargets(id)
        guard !targets.isEmpty else { return false }
        waitUntilCalm(timeout: 2)
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
        for t in targets { CGConfigureDisplayMirrorOfDisplay(cfg, t, id) }
        let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        checkStalled()
        guard r == .success else {
            Log.info("Duo display: size and mirroring in one step didn't take (\(r.rawValue)); one after the other")
            return false
        }
        mirrored = targets
        guard let cur = CGDisplayCopyDisplayMode(id), cur.width == w, cur.pixelWidth == w * 2,
              targets.allSatisfy({ CGDisplayMirrorsDisplay($0) == id }) else {
            Log.info("Duo display: size and mirroring in one step came out wrong; one after the other")
            stopMirroring()
            return false
        }
        return true
    }

    /// Waits until the window server answers promptly, a few times in a row: at once when it's idle, longer while
    /// it's still busy with an unlock, a wake or the last display change. At most `timeout`.
    private func waitUntilCalm(timeout: TimeInterval) {
        let start = Date()
        var prompt = 0
        while Date().timeIntervalSince(start) < timeout {
            let t = Date()
            _ = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            prompt = Date().timeIntervalSince(t) < 0.1 ? prompt + 1 : 0
            if prompt == 3 { break }
            NanoDisplay.pause(0.05)
        }
        let took = Date().timeIntervalSince(start)
        settling += min(took, timeout) // (longer: it hung on us, which does count)
        if took > 0.5 { Log.info("Waited \(Int(took * 1000)) ms for macOS to settle\(prompt < 3 ? " (still busy)" : "")") }
    }

    /// One try at switching a mirrored display to its HiDPI w×h mode: true if it took.
    private func switchMirrored(_ id: CGDirectDisplayID, _ w: Int, _ h: Int) -> Bool {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let m = ((CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? [])
                .first(where: { $0.width == w && $0.height == h && $0.pixelWidth == w * 2 }) else { return false }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(cfg, id, m, nil)
        let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        guard r == .success, let cur = CGDisplayCopyDisplayMode(id), cur.width == w, cur.pixelWidth == w * 2 else {
            Log.info("Duo display: switching while mirrored didn't take (\(r.rawValue)); the longer way")
            return false
        }
        return true
    }

    /// Prefers the HiDPI ("looks like w×h", 2× pixels) mode over the 1× one.
    @discardableResult
    private func selectRetinaMode(_ id: CGDirectDisplayID, _ w: Int, _ h: Int, attempts: Int) -> Bool {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        for _ in 0..<20 {
            let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
            // macOS only offers a Retina variant above a minimum size; below it there's nothing to pick.
            if !modes.isEmpty, !modes.contains(where: { $0.width == w * 2 || $0.width == w }) {
                NanoDisplay.pause(0.05)
                continue
            }
            if let m = modes.first(where: { $0.width == w && $0.height == h && $0.pixelWidth == w * 2 }) {
                if let cur = CGDisplayCopyDisplayMode(id), cur.width == m.width, cur.pixelWidth == m.pixelWidth { return true }
                // Right after new modes are applied the switch is sometimes refused: retry a few times.
                for attempt in 1...max(1, attempts) {
                    var cfg: CGDisplayConfigRef?
                    guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
                    CGConfigureDisplayWithDisplayMode(cfg, id, m, nil)
                    let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
                    if r == .success { return true }
                    Log.warn("Couldn't switch the Duo display mode (\(r.rawValue)), attempt \(attempt)")
                    // Each refused switch can hang for 10 s: stop once setting up has taken over 5 s.
                    if checkStalled() { return false }
                    if attempt < attempts { NanoDisplay.pause(0.25) }
                }
                return false
            }
            if modes.contains(where: { $0.width == w * 2 }) {
                Log.info("macOS offers no Retina mode at \(w)×\(h)")
                return false
            }
            // The new modes can take a moment to show up.
            NanoDisplay.pause(0.05)
        }
        Log.warn("No \(w)×\(h) mode on the Duo display")
        return false
    }

    /// Makes every other screen of the Mac (built-in and external) mirror the Duo display: one desktop,
    /// in the phone's shape, the same on all of them, and no part of it the phone can't reach.
    /// False if the Duo display isn't ready for it: asking anyway is what can hang macOS.
    @discardableResult
    func mirrorAllDisplays() -> Bool {
        guard let v = display, mirrored.isEmpty else { return true }
        if !NanoCore.lidClosed(), !waitUntilReady(v.displayID, timeout: 2) {
            Log.warn("The Duo display isn't awake yet: not mirroring to it")
            return false
        }
        let targets = mirrorTargets(v.displayID)
        guard !targets.isEmpty else { return true }
        waitUntilCalm(timeout: 2)
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return true }
        for t in targets { CGConfigureDisplayMirrorOfDisplay(cfg, t, v.displayID) }
        let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        checkStalled()
        if r == .success {
            mirrored = targets
            Log.info("Display\(targets.count > 1 ? "s" : "") \(targets.map(String.init).joined(separator: ", ")) now mirror the Duo display")
        } else {
            // -308: the window server itself died (macOS then logs the user out).
            Log.warn("Couldn't mirror the Mac's screens to the Duo display (\(r.rawValue))")
        }
        return true
    }

    /// The Mac's screens that should mirror the Duo display `id` and don't yet.
    private func mirrorTargets(_ id: CGDirectDisplayID) -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        // Not a screen that's switched off (the built-in one with the lid closed): mirroring it hangs
        // for 10 s and fails, and there's nothing to see on it anyway.
        // External screens too (2026-11-27: with only the built-in one mirroring, windows left on an
        // ARZOPA monitor were out of the phone's reach). They weren't what hung WindowServer: capture
        // briefly losing the display right after mirroring starts (it happens with the built-in screen
        // alone too) made the Duo display look asleep, and replacing it then did. See startStreaming.
        let lidClosed = NanoCore.lidClosed()
        return ids.prefix(Int(count)).filter {
            $0 != id && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay
                && CGDisplayIsAsleep($0) == 0 && !(lidClosed && CGDisplayIsBuiltin($0) != 0)
        }
    }

    /// Online, in use and awake: true as soon as it is.
    private func waitUntilReady(_ id: CGDirectDisplayID, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while CGDisplayIsOnline(id) == 0 || CGDisplayIsActive(id) == 0 || CGDisplayIsAsleep(id) != 0 {
            if Date() >= deadline { return false }
            NanoDisplay.pause(0.05)
        }
        return true
    }

    /// With the lid closed the built-in screen can't mirror anything, and the lock screen and menu bar
    /// stay on it, out of sight: put the Duo display where the main screen goes (origin 0,0) instead.
    func makeMain() {
        guard let v = display, CGMainDisplayID() != v.displayID else { return }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        CGConfigureDisplayOrigin(cfg, v.displayID, 0, 0)
        let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        checkStalled()
        if r == .success, CGMainDisplayID() == v.displayID {
            Log.info("The Duo display is now the main screen")
        } else {
            Log.warn("Couldn't make the Duo display the main screen (\(r.rawValue), main is \(CGMainDisplayID()))")
        }
    }

    /// Setting up has taken over 5 s since `ensure` began.
    @discardableResult
    private func checkStalled() -> Bool {
        if Date().timeIntervalSince(setupStarted) - settling > 5 { stalled = true }
        return stalled
    }

    private func stopMirroring() {
        guard !mirrored.isEmpty else { return }
        let list = mirrored
        mirrored = []
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        for m in list { CGConfigureDisplayMirrorOfDisplay(cfg, m, kCGNullDirectDisplay) }
        CGCompleteDisplayConfiguration(cfg, .forAppOnly)
    }

    /// Back to normal: stop mirroring and remove the virtual display.
    /// Always in two steps: the Mac's screens stop mirroring first, and the display itself goes once macOS has
    /// settled. Doing both at once hung WindowServer (2026-11-20, -24, -27: black screens, forced logout).
    /// `gently`: it goes 2 seconds later, without waiting for it here. Otherwise it's gone on return.
    func destroy(gently: Bool = false) {
        guard display != nil else { return }
        let wasMirrored = !mirrored.isEmpty
        retire()
        if gently && wasMirrored {
            Log.info("Duo display: Mac's screens back to their own; removing it in 2 s")
            let since = retiring?.since
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.retiring?.since == since else { return } // gone already
                self.finishRetiring(settle: false)
            }
        } else {
            finishRetiring(settle: true)
        }
    }

    /// A display on its way out: nothing mirrors it any more, and releasing it removes it.
    private var retiring: (display: CGVirtualDisplay, wasMirrored: Bool, since: Date)?

    private func retire() {
        guard let d = display else { return }
        finishRetiring(settle: false)
        let wasMirrored = !mirrored.isEmpty
        stopMirroring()
        retiring = (d, wasMirrored, Date())
        display = nil
        points = nil
    }

    /// Lets go of it: once macOS is done with the end of the mirroring if `settle`. Before a new display is made,
    /// so there are never two of them (the Mac's screens and the old one would all be told to mirror the new one).
    private func finishRetiring(settle: Bool) {
        guard let r = retiring else { return }
        if r.wasMirrored, settle {
            let left = 0.25 - Date().timeIntervalSince(r.since)
            if left > 0 {
                NanoDisplay.pause(left)
                settling += left
            }
            waitUntilCalm(timeout: 1)
        }
        retiring = nil
        Log.info("Duo display removed")
    }
}
