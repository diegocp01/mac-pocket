import UIKit

/// Where the iPhone Duo's fold crosses the app, as iOS says (never guessed as half the screen).
struct Fold: Equatable {
    /// The strip to keep keys and buttons out of (points, in the root view).
    var frame: CGRect
    /// The phone is partly folded: something across the fold is hard to read and tap. Flat open, the fold
    /// is still there but nothing needs to move.
    var active: Bool
    /// The fold runs up and down (held sideways, like a book), instead of across (upright, like a laptop).
    var vertical: Bool { frame.height > frame.width }
}

/// The app's root view: follows the fold and the camera, which only UIKit knows (web pages can't ask yet:
/// Safari 27.1 has the fold behind a feature flag). Both stay empty on every other iPhone, before iOS 27.1,
/// and in a copy built with an older Xcode, where everything is laid out as before.
final class FoldingView: UIView {
    private(set) var fold: Fold?
    /// What covers the page right now: a camera in use, the cover screen's camera.
    private(set) var covered: [CGRect] = []
    var onChange: (() -> Void)?
    private var lastSize = CGSize.zero

    override class var requiresConstraintBasedLayout: Bool { true }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastSize {
            lastSize = bounds.size
            setNeedsUpdateConstraints()
        }
    }

    // UIKit runs this again whenever a region read here changes.
    override func updateConstraints() {
        super.updateConstraints()
        readRegions()
    }

    private func readRegions() {
        #if DUO_FOLD
        guard #available(iOS 27.1, *) else { return }
        // Inactive ones too: the seam then stays in one place as the phone folds and unfolds.
        let f = reservedRegions(kind: .division, options: .includeInactive).first.map { Fold(frame: $0.frame, active: $0.isActive) }
        let c = reservedRegions(kind: .occlusion).map(\.frame)
        guard f != fold || c != covered else { return }
        fold = f
        covered = c
        // Not from inside the layout pass that is reading them.
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
        #endif
    }
}
