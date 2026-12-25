import AppKit
import CGVirtualDisplayPrivate

/// Many apps drawing all the time, and redrawing at each display change.
enum Flood {
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var layers: [CALayer] = []
        var windows: [NSWindow] = []
        for k in 0..<4 {
            let w = NSWindow(contentRect: NSRect(x: 40 * k + Int.random(in: 0...300), y: 40 * k, width: 500, height: 400),
                             styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            w.contentView!.wantsLayer = true
            for _ in 0..<30 {
                let l = CALayer()
                l.frame = CGRect(x: .random(in: 0...450), y: .random(in: 0...350), width: 60, height: 60)
                l.shadowOpacity = 0.6
                w.contentView!.layer!.addSublayer(l)
                layers.append(l)
            }
            w.orderFrontRegardless()
            windows.append(w)
        }
        let t = Timer(timeInterval: 1 / 120, repeats: true) { _ in
            for l in layers {
                l.backgroundColor = CGColor(red: .random(in: 0...1), green: .random(in: 0...1), blue: 0.5, alpha: 0.8)
                l.position.x += .random(in: -5...5)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            for w in windows { w.setFrame(w.frame.offsetBy(dx: .random(in: -40...40), dy: 0).insetBy(dx: .random(in: -30...30), dy: 0), display: true, animate: true) }
        }
        app.run()
        exit(0)
    }
}

enum Stress {
    static var phase = "start", since = Date()
    static let lock = NSLock()
    static func enter(_ p: String) { lock.lock(); phase = p; since = Date(); lock.unlock() }

    static func run(_ ways: String, seconds: Double, floods: Int) -> Never {
        let all = ways.split(separator: ",").map(String.init)
        var way = all[0]
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var kids: [Process] = []
        for _ in 0..<floods {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            p.arguments = ["--flood"]
            try? p.run()
            kids.append(p)
        }
        var mirrors: [String: [Double]] = [:], modes_: [String: [Double]] = [:], totals: [String: [Double]] = [:], errors: [String: Int] = [:]
        func summary(_ why: String) {
            func d(_ x: [Double]) -> String {
                let s = x.sorted(); guard !s.isEmpty else { return "none" }
                return String(format: "n %d med %.0f p90 %.0f p99 %.0f max %.0f ms", s.count, s[s.count / 2], s[Int(Double(s.count) * 0.9)], s[Int(Double(s.count) * 0.99)], s.last!)
            }
            print("RESULT \(why) (last way \(way)) errors \(errors)")
            for w in all { print("RESULT   \(w): mirror \(d(mirrors[w] ?? [])) | mode \(d(modes_[w] ?? [])) | to mirrored \(d(totals[w] ?? []))") }
        }
        DispatchQueue.global().async {
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                lock.lock(); let p = phase, t = Date().timeIntervalSince(since); lock.unlock()
                if t > 12 { summary("HANG in \(p)"); kids.forEach { kill($0.processIdentifier, SIGKILL) }; exit(3) }
            }
        }
        let q = DispatchQueue(label: "stress")
        q.async {
            Thread.sleep(forTimeInterval: 4)
            let end = Date().addingTimeInterval(seconds)
            var n = 0
            let nd = NanoDisplay()
            while Date() < end {
                n += 1
                way = all[n % all.count]
                let t0 = Date()
                func ms(_ t: Date) -> Double { Date().timeIntervalSince(t) * 1000 }
                if way == "pr" {
                    let w = [900, 1000, 1280, 804][n / all.count % 4], h = [640, 700, 910, 1140][n / all.count % 4]
                    enter("pr")
                    if nd.ensure(width: w, height: h, mirror: true) == nil || !nd.mirrorAllDisplays() { errors["pr: failed", default: 0] += 1 }
                    totals["pr", default: []].append(ms(t0))
                    if !nd.isRetina || nd.mirrored.isEmpty || nd.stalled { errors["pr: retina \(nd.isRetina) mirrored \(nd.mirrored) stalled \(nd.stalled)", default: 0] += 1 }
                    enter("hold"); Thread.sleep(forTimeInterval: 0.6)
                    enter("pr destroy"); let t = Date(); nd.destroy(); modes_["pr", default: []].append(ms(t))
                    enter("pause"); Thread.sleep(forTimeInterval: 0.4)
                    continue
                }
                enter("create")
                let d = CGVirtualDisplayDescriptor()
                d.setDispatchQueue(DispatchQueue.main)
                d.name = "MacPocket"; d.maxPixelsWide = 4096; d.maxPixelsHigh = 4096
                d.sizeInMillimeters = CGSize(width: 300, height: 200)
                d.vendorID = 0x4E41; d.productID = 0x4E4F; d.serialNum = UInt32(n % 4 + 1)
                var held: CGVirtualDisplay? = CGVirtualDisplay(descriptor: d)
                guard let id = held?.displayID, id != 0 else { errors["create", default: 0] += 1; Thread.sleep(forTimeInterval: 1); continue }
                let st = CGVirtualDisplaySettings()
                st.hiDPI = 1
                let w = [900, 1000, 1280, 804][n / all.count % 4], h = [640, 700, 910, 1140][n / all.count % 4]
                st.modes = [CGVirtualDisplayMode(width: UInt(w * 2), height: UInt(h * 2), refreshRate: 60), CGVirtualDisplayMode(width: UInt(w), height: UInt(h), refreshRate: 60)]
                if held?.apply(st) != true { errors["apply", default: 0] += 1 }
                // Its modes show up a moment later.
                let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
                var m: CGDisplayMode?
                for _ in 0..<20 {
                    let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
                    m = modes.first { $0.width == w && $0.pixelWidth == w * 2 } ?? modes.first { $0.width == w }
                    if m != nil { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if n <= 3 { print("cycle \(n): online \(CGDisplayIsOnline(id)) mode \(m.map { "\($0.width)/\($0.pixelWidth)" } ?? "none") current \(CGDisplayCopyDisplayMode(id).map { "\($0.width)/\($0.pixelWidth)" } ?? "none")") }
                func targets() -> [CGDirectDisplayID] { DisplayInfo.onlineDisplays().filter { $0 != id && CGDisplayMirrorsDisplay($0) == 0 } }
                var cfg: CGDisplayConfigRef?
                if way != "one", let m {
                    enter("mode")
                    let t = Date()
                    CGBeginDisplayConfiguration(&cfg)
                    CGConfigureDisplayWithDisplayMode(cfg, id, m, nil)
                    let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
                    modes_[way, default: []].append(ms(t))
                    if r != .success { errors["\(way): mode \(r.rawValue)", default: 0] += 1 }
                }
                if way == "gap" { enter("gap"); Thread.sleep(forTimeInterval: 1.5) }
                enter("mirror")
                let t = Date()
                let list = targets()
                CGBeginDisplayConfiguration(&cfg)
                if way == "one", let m { CGConfigureDisplayWithDisplayMode(cfg, id, m, nil) }
                for x in list { CGConfigureDisplayMirrorOfDisplay(cfg, x, id) }
                let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
                mirrors[way, default: []].append(ms(t)); totals[way, default: []].append(ms(t0))
                if let c = CGDisplayCopyDisplayMode(id), c.width == w, c.pixelWidth == w * 2, CGDisplayMirrorsDisplay(list.first ?? 0) == id { } else { errors["\(way): wrong result", default: 0] += 1 }
                if r != .success { errors["\(way): mirror \(r.rawValue)", default: 0] += 1 }
                if n <= 3 { print("cycle \(n): mirrored \(list) result \(r.rawValue) now \(CGDisplayCopyDisplayMode(id).map { "\($0.width)/\($0.pixelWidth)" } ?? "none") bounds \(CGDisplayBounds(id))") }
                enter("hold"); Thread.sleep(forTimeInterval: 0.6)
                enter("unmirror")
                CGBeginDisplayConfiguration(&cfg)
                for x in list { CGConfigureDisplayMirrorOfDisplay(cfg, x, kCGNullDirectDisplay) }
                CGCompleteDisplayConfiguration(cfg, .forAppOnly)
                if way != "atonce" { enter("settle"); Thread.sleep(forTimeInterval: 0.5) }
                enter("release")
                held = nil
                enter("pause"); Thread.sleep(forTimeInterval: 0.4)
                if n % 25 == 0 { summary("after \(n)") }
            }
            summary("DONE \(n) cycles")
            kids.forEach { kill($0.processIdentifier, SIGKILL) }
            exit(0)
        }
        app.run()
        exit(0)
    }
}
