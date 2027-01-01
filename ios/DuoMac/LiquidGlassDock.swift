import SwiftUI
import UIKit

/// Shared live UI state mirrored from the MacPocket web session (`web/js/main.js`) to the native
/// iOS 26/27 SwiftUI Liquid Glass overlay.
@MainActor
final class PocketOverlayModel: ObservableObject {
    enum DockAlign: String {
        case left, center, right
    }

    @Published var visible = false
    /// The keyboard's top row has the controls: no floating bar.
    @Published var inKeys = false
    @Published var layout = "laptop"
    @Published var micEnabled = false
    @Published var micLive = false
    @Published var micStarting = false
    @Published var micInstalled = true
    @Published var micLevel: CGFloat = 0
    @Published var lidY: CGFloat = 460
    @Published var screenOnly = false
    @Published var sideways = false
    @Published var shy = false
    @Published var topInset: CGFloat = 0
    /// The iPhone Duo's inner screen: room for controls the size of iOS's own.
    @Published var roomy = false
    var buttonHeight: CGFloat { roomy ? 42 : 34 }
    var labelSize: CGFloat { roomy ? 13.5 : 11.5 }
    var symbolSize: CGFloat { roomy ? 16 : 13.5 }
    @Published var collapsed: Bool = UserDefaults.standard.bool(forKey: "macpocket.dockCollapsed") {
        didSet { UserDefaults.standard.set(collapsed, forKey: "macpocket.dockCollapsed") }
    }
    @Published var align: DockAlign = DockAlign(rawValue: UserDefaults.standard.string(forKey: "macpocket.dockAlign") ?? "right") ?? .right {
        didSet { UserDefaults.standard.set(align.rawValue, forKey: "macpocket.dockAlign") }
    }

    var onLayout: ((String) -> Void)?
    var onMicToggle: (() -> Void)?
    var onSettings: (() -> Void)?
    var onLayoutChange: (() -> Void)?

    func apply(_ m: [String: Any]) {
        let prevVisible = visible
        let prevInKeys = inKeys
        let prevLayout = layout
        let prevLid = lidY
        let prevScreenOnly = screenOnly
        let prevMicLive = micLive || micStarting
        let prevTop = topInset

        visible = m["visible"] as? Bool ?? visible
        inKeys = m["inKeys"] as? Bool ?? inKeys
        if let l = m["layout"] as? String { layout = l }
        micEnabled = m["micEnabled"] as? Bool ?? micEnabled
        micLive = m["micLive"] as? Bool ?? micLive
        micStarting = m["micStarting"] as? Bool ?? micStarting
        micInstalled = m["micInstalled"] as? Bool ?? micInstalled
        if let lvl = m["micLevel"] as? NSNumber { micLevel = CGFloat(max(0, min(1, lvl.doubleValue))) }
        if let y = m["lidY"] as? NSNumber { lidY = CGFloat(y.doubleValue) }
        screenOnly = m["screenOnly"] as? Bool ?? screenOnly
        sideways = m["sideways"] as? Bool ?? sideways
        shy = m["shy"] as? Bool ?? shy
        if let top = m["topInset"] as? NSNumber { topInset = CGFloat(top.doubleValue) }

        if prevVisible != visible || prevInKeys != inKeys || prevLayout != layout || abs(prevLid - lidY) > 0.5 || prevScreenOnly != screenOnly
            || prevMicLive != (micLive || micStarting) || abs(prevTop - topInset) > 0.5 {
            onLayoutChange?()
        }
    }
}

/// Transparent overlay container that lets every touch outside the Liquid Glass pills pass straight
/// through to the underlying WKWebView (Mac desktop, Space Black keyboard, and trackpad).
final class PocketGlassOverlayView: UIView {
    let model = PocketOverlayModel()
    private var dockHost: UIViewController?
    private var micHost: UIViewController?
    private var dragOffsetX: CGFloat = 0
    private var fold: Fold?
    private var covered: [CGRect] = []
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

    static var isSupported: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if #available(iOS 26.0, *) {
            setupGlassHosts()
        }
        model.onLayoutChange = { [weak self] in
            self?.reposition(animated: true)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func attach(to parent: UIViewController) {
        for vc in [dockHost, micHost].compactMap({ $0 }) where vc.parent == nil {
            parent.addChild(vc)
            vc.didMove(toParent: parent)
        }
    }

    @available(iOS 26.0, *)
    private func setupGlassHosts() {
        let dockVC = UIHostingController(rootView: MacPocketLiquidGlassDock(model: model, onSelectHaptic: { [weak self] in
            self?.selectionHaptic.selectionChanged()
        }, onImpactHaptic: { [weak self] in
            self?.impactHaptic.impactOccurred()
        }, onToggleCollapse: { [weak self] in
            self?.selectionHaptic.selectionChanged()
            self?.model.collapsed.toggle()
            self?.reposition(animated: true)
        }))
        dockVC.view.backgroundColor = .clear
        dockVC.view.isOpaque = false
        dockVC.safeAreaRegions = []
        addSubview(dockVC.view)
        dockHost = dockVC

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDockPan(_:)))
        pan.cancelsTouchesInView = false
        dockVC.view.addGestureRecognizer(pan)

        let micVC = UIHostingController(rootView: MacPocketMicLivePill(model: model, onTap: { [weak self] in
            self?.impactHaptic.impactOccurred()
            self?.model.onMicToggle?()
        }))
        micVC.view.backgroundColor = .clear
        micVC.view.isOpaque = false
        micVC.safeAreaRegions = []
        addSubview(micVC.view)
        micHost = micVC

        reposition(animated: false)
    }

    @objc private func handleDockPan(_ g: UIPanGestureRecognizer) {
        let tx = g.translation(in: self).x
        switch g.state {
        case .changed:
            if abs(tx) > 10 {
                dragOffsetX = max(-240, min(240, tx))
                reposition(animated: false)
            }
        case .ended, .cancelled:
            let finalX = (dockHost?.view.center.x ?? bounds.midX) + g.velocity(in: self).x * 0.08
            dragOffsetX = 0
            let ratio = finalX / max(1, bounds.width)
            let next: PocketOverlayModel.DockAlign = ratio < 0.34 ? .left : ratio > 0.66 ? .right : .center
            if next != model.align {
                model.align = next
                selectionHaptic.selectionChanged()
            }
            reposition(animated: true)
        default:
            break
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let roomy = min(bounds.width, bounds.height) >= 560
        if roomy != model.roomy {
            model.roomy = roomy
            DispatchQueue.main.async { [weak self] in self?.reposition(animated: false) } // its new size
        }
        reposition(animated: false)
    }

    /// The iPhone Duo's fold or a camera changed (Fold.swift).
    func regionsChanged(fold: Fold?, covered: [CGRect]) {
        self.fold = fold
        self.covered = covered
        reposition(animated: true)
    }

    /// The frame, moved off a fold that is bent and off a camera, by as little as that takes.
    private func clear(_ frame: CGRect) -> CGRect {
        var r = frame
        if let f = fold, f.active, r.intersects(f.frame) {
            if f.vertical {
                // To the side it was mostly on already.
                r.origin.x = r.midX < f.frame.midX ? f.frame.minX - r.width - 8 : f.frame.maxX + 8
            } else {
                r.origin.y = r.midY < f.frame.midY ? f.frame.minY - r.height - 8 : f.frame.maxY + 8
            }
        }
        // Beside a camera if there's room (it's in a corner), else below it.
        let hit = covered.filter { $0.intersects(r) }.reduce(CGRect.null) { $0.union($1) }
        if !hit.isNull {
            if hit.midX > bounds.midX, hit.minX - 8 - r.width >= 12 {
                r.origin.x = hit.minX - 8 - r.width
            } else if hit.midX <= bounds.midX, hit.maxX + 8 + r.width <= bounds.width - 12 {
                r.origin.x = hit.maxX + 8
            } else {
                r.origin.y = min(hit.maxY + 6, bounds.height - r.height - 12)
            }
        }
        return r
    }

    func reposition(animated: Bool) {
        guard let dockView = dockHost?.view, let micView = micHost?.view else { return }
        let W = bounds.width, H = bounds.height
        guard W > 0, H > 0 else { return }

        let dockSize = dockView.sizeThatFits(CGSize(width: W - 24, height: 64))
        let safeR = max(safeAreaInsets.right, 12)
        let safeL = max(safeAreaInsets.left, 12)
        let dockX: CGFloat
        switch model.align {
        case .left: dockX = safeL + dragOffsetX
        case .center: dockX = (W - dockSize.width) / 2 + dragOffsetX
        case .right: dockX = W - safeR - dockSize.width + dragOffsetX
        }
        let dockY: CGFloat
        if model.screenOnly {
            dockY = max(model.topInset >= 70 ? model.topInset - 36 : safeAreaInsets.top + 10, 12)
        } else if model.layout == "trackpad" {
            // Full Trackpad mode: move the Liquid Glass bar onto the bottom (horizontal) trackpad screen
            // so the upper (vertical) Mac desktop screen is 100% unobstructed.
            let safeB = max(safeAreaInsets.bottom, 12)
            dockY = max(12, min(H - dockSize.height - safeB, model.lidY + 12))
        } else {
            // Keyboard mode: stay on the upper (vertical) screen just above the fold seam.
            dockY = max(12, min(H - dockSize.height - 12, model.lidY - dockSize.height - 8))
        }

        let micSize = micView.sizeThatFits(CGSize(width: W - 32, height: 40))
        let micX = (W - micSize.width) / 2
        let micY = max(model.topInset >= 70 ? model.topInset - 36 : safeAreaInsets.top + 34, 12)

        let dockFrame = CGRect(x: dockX, y: dockY, width: dockSize.width, height: dockSize.height)
        let micFrame = CGRect(x: micX, y: micY, width: micSize.width, height: micSize.height)

        let apply = {
            // Dragged by a finger, the dock follows it; let go, it settles clear of the fold.
            dockView.frame = self.dragOffsetX == 0 ? self.clear(dockFrame) : dockFrame
            let showDock = self.model.visible && !self.model.inKeys
            dockView.alpha = showDock ? (self.model.shy ? 0.22 : 1.0) : 0
            dockView.isHidden = !showDock
            dockView.isUserInteractionEnabled = showDock && !self.model.shy

            let showMic = self.model.visible && (self.model.micLive || self.model.micStarting)
            micView.frame = self.clear(micFrame)
            micView.alpha = showMic ? 1.0 : 0
            micView.isHidden = !showMic
            micView.isUserInteractionEnabled = showMic
        }

        if animated {
            UIView.animate(withDuration: 0.32, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0.2,
                           options: [.beginFromCurrentState, .allowUserInteraction], animations: apply)
        } else {
            apply()
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for host in [dockHost?.view, micHost?.view].compactMap({ $0 }) {
            guard !host.isHidden, host.alpha > 0.05, host.isUserInteractionEnabled else { continue }
            let local = convert(point, to: host)
            if host.bounds.contains(local) {
                return host.hitTest(local, with: event)
            }
        }
        return nil
    }
}

// MARK: - SwiftUI Liquid Glass Controls (iOS 26 / iOS 27)

@available(iOS 26.0, *)
private struct MacPocketLiquidGlassDock: View {
    @ObservedObject var model: PocketOverlayModel
    let onSelectHaptic: () -> Void
    let onImpactHaptic: () -> Void
    let onToggleCollapse: () -> Void
    @Namespace private var glassNS

    private var keyboardActive: Bool {
        !model.screenOnly && (model.layout == "laptop" || model.layout == "keyboard")
    }
    private var trackpadActive: Bool {
        !model.screenOnly && model.layout == "trackpad"
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            if model.collapsed {
                Button(action: onToggleCollapse) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "ellipsis")
                            .font(.system(size: model.symbolSize, weight: .semibold))
                            .frame(width: model.buttonHeight + 4, height: model.buttonHeight + 4)
                            .contentShape(.circle)
                        if model.micLive || model.micEnabled {
                            Circle()
                                .fill(model.micLive ? Color.red : Color.green)
                                .frame(width: 7, height: 7)
                                .shadow(color: model.micLive ? .red : .green, radius: 4)
                                .offset(x: -5, y: 6)
                        }
                    }
                }
                .accessibilityLabel("Show controls")
                .foregroundStyle(.white)
                .glassEffect(
                    model.micLive ? .regular.tint(.red.opacity(0.45)).interactive() : .regular.interactive(),
                    in: .circle
                )
                .glassEffectID("pocket-dock", in: glassNS)
            } else {
                HStack(spacing: 2) {
                    modeButton(
                        symbol: "keyboard",
                        label: "Keys",
                        active: keyboardActive,
                        muted: model.sideways
                    ) {
                        onSelectHaptic()
                        model.onLayout?("laptop")
                    }

                    modeButton(
                        symbol: "rectangle.and.hand.point.up.left",
                        label: "Pad",
                        active: trackpadActive,
                        muted: model.sideways
                    ) {
                        onSelectHaptic()
                        model.onLayout?("trackpad")
                    }

                    Capsule()
                        .fill(.white.opacity(0.22))
                        .frame(width: 1, height: 18)
                        .padding(.horizontal, 3)

                    micButton

                    Button {
                        onImpactHaptic()
                        model.onSettings?()
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: model.symbolSize, weight: .semibold))
                            .frame(width: model.buttonHeight, height: model.buttonHeight)
                            .contentShape(.rect)
                    }
                    .accessibilityLabel("Settings")
                    .foregroundStyle(.white.opacity(0.9))

                    Button(action: onToggleCollapse) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: model.roomy ? 36 : 28, height: model.buttonHeight)
                            .contentShape(.rect)
                    }
                    .accessibilityLabel("Minimize controls")
                    .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 4)
                .glassEffect(
                    model.micLive ? .regular.tint(.red.opacity(0.28)).interactive() : .regular.interactive(),
                    in: .capsule
                )
                .glassEffectID("pocket-dock", in: glassNS)
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: model.collapsed)
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: model.layout)
        .animation(.easeInOut(duration: 0.22), value: model.micLive)
        .environment(\.colorScheme, .dark)
    }

    private func modeButton(symbol: String, label: String, active: Bool, muted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: model.symbolSize, weight: .semibold))
                Text(label)
                    .font(.system(size: model.labelSize, weight: .semibold))
            }
            .padding(.horizontal, model.roomy ? 13 : 10)
            .frame(height: model.buttonHeight)
            .contentShape(.capsule)
            .background {
                if active {
                    Capsule()
                        .fill(.white.opacity(0.24))
                        .overlay(Capsule().strokeBorder(.white.opacity(0.38), lineWidth: 0.75))
                }
            }
        }
        .foregroundStyle(active ? .white : .white.opacity(muted ? 0.42 : 0.85))
    }

    private var micButton: some View {
        Button {
            onImpactHaptic()
            model.onMicToggle?()
        } label: {
            HStack(spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: model.micLive ? "mic.fill" : (model.micEnabled ? "mic.fill" : "mic"))
                        .font(.system(size: model.symbolSize, weight: .semibold))
                    if model.micLive || model.micEnabled {
                        Circle()
                            .fill(model.micLive ? Color.white : Color.green)
                            .frame(width: 6, height: 6)
                            .shadow(color: model.micLive ? .white : .green, radius: 3)
                            .offset(x: 3, y: -2)
                    }
                }
                Text("Mic")
                    .font(.system(size: model.labelSize, weight: .semibold))
            }
            .padding(.horizontal, model.roomy ? 13 : 10)
            .frame(height: model.buttonHeight)
            .contentShape(.capsule)
            .background {
                if model.micLive {
                    Capsule()
                        .fill(Color.red.opacity(0.68))
                        .overlay(Capsule().strokeBorder(.white.opacity(0.45), lineWidth: 0.75))
                } else if model.micEnabled {
                    Capsule()
                        .fill(Color.green.opacity(0.28))
                        .overlay(Capsule().strokeBorder(Color.green.opacity(0.55), lineWidth: 0.75))
                }
            }
        }
        .foregroundStyle(.white.opacity(model.micInstalled ? 0.96 : 0.65))
    }
}

@available(iOS 26.0, *)
private struct MacPocketMicLivePill: View {
    @ObservedObject var model: PocketOverlayModel
    let onTap: () -> Void
    @State private var pulsing = false

    private let weights: [CGFloat] = [0.65, 1.0, 0.85, 0.55]

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.micStarting && !model.micLive ? Color.yellow : Color.red)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1.4))
                    .scaleEffect(pulsing ? 1.12 : 0.85)
                    .opacity(pulsing ? 1 : 0.6)

                HStack(spacing: 2.2) {
                    ForEach(0..<4, id: \.self) { i in
                        let h = max(0.24, min(1.0, 0.24 + model.micLevel * weights[i] * 1.15))
                        Capsule()
                            .fill(.white.opacity(0.95))
                            .frame(width: 2.4, height: 13 * h)
                            .animation(.easeOut(duration: 0.08), value: model.micLevel)
                    }
                }
                .frame(height: 14)

                Text(model.micStarting && !model.micLive ? "Starting Mic…" : "Mac Mic Live")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.leading, 10)
            .padding(.trailing, 13)
            .frame(height: 30)
        }
        .glassEffect(
            .regular.tint((model.micStarting && !model.micLive ? Color.orange : Color.red).opacity(0.55)).interactive(),
            in: .capsule
        )
        .onAppear {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
        .environment(\.colorScheme, .dark)
    }
}
