import RDesign
import SwiftUI
import UIKit

/// Swipe toward the trailing edge on one of Rick's messages to reply to it, as Messages does.
/// swift-chat's own reply swipe opens a thread over the conversation, which Rick has no use for, so this is a pan on the transcript's collection view.
/// It begins only on a clearly sideways drag that starts off the screen-edge strip the push card owns, and it never cancels or blocks the scroll or the edge pans.
@MainActor
final class ReplySwipe: NSObject, UIGestureRecognizerDelegate {
    /// Travel that arms the reply, in points. Past `resistFrom` the message gives at `resistance` of the finger's speed, up to `limit`.
    private static let commit: CGFloat = 56
    private static let resistFrom: CGFloat = 60
    private static let resistance: CGFloat = 0.55
    private static let limit: CGFloat = 90

    var onReply: (String) -> Void = { _ in }
    /// Called once each time the travel crosses the arming distance.
    var onArm: () -> Void = {}

    private let pan = Origin()
    private weak var scroll: UICollectionView?
    private var active: (cell: UICollectionViewCell, id: String, arrow: ReplyArrow)?
    private var armed = false

    override init() {
        super.init()
        pan.addTarget(self, action: #selector(panned(_:)))
        pan.delegate = self
    }

    func install(on view: UICollectionView) {
        guard scroll !== view else { return }
        pan.view?.removeGestureRecognizer(pan)
        scroll = view
        view.addGestureRecognizer(pan)
    }

    // MARK: gesture

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === pan, let scroll else { return false }
        let travel = pan.translation(in: scroll)
        guard travel.x * Self.sign(scroll) > 0, abs(travel.x) > abs(travel.y) else { return false }
        let fromEdge = Self.sign(scroll) > 0 ? pan.inWindow.x : (scroll.window?.bounds.width ?? 0) - pan.inWindow.x
        return fromEdge > RickMotion.PushCard.leadingEdge && target(at: pan.inView, in: scroll) != nil && !scrollsSideways(at: pan.inView, in: scroll)
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        guard let scroll else { return }
        switch recognizer.state {
        case .began:
            guard let found = target(at: pan.inView, in: scroll) else { return }
            let arrow = ReplyArrow(leftToRight: Self.sign(scroll) > 0)
            scroll.addSubview(arrow)
            arrow.place(in: scroll, rowFrame: found.cell.frame, touchY: pan.inView.y)
            active = (found.cell, found.id, arrow)
            armed = false
            move(to: recognizer.translation(in: scroll).x, in: scroll)
        case .changed: move(to: recognizer.translation(in: scroll).x, in: scroll)
        case .ended: finish(commit: armed)
        case .cancelled, .failed: finish(commit: false)
        default: break
        }
    }

    private func move(to travel: CGFloat, in scroll: UICollectionView) {
        guard let active else { return }
        let sign = Self.sign(scroll)
        let raw = max(0, travel * sign)
        let shown = raw <= Self.resistFrom ? raw : min(Self.resistFrom + (raw - Self.resistFrom) * Self.resistance, Self.limit)
        active.cell.layer.sublayerTransform = CATransform3DMakeTranslation(shown * sign, 0, 0)
        let reached = shown >= Self.commit
        active.arrow.show(progress: min(shown / Self.commit, 1), armed: reached)
        if reached != armed {
            armed = reached
            if reached { onArm() }
        }
    }

    private func finish(commit: Bool) {
        guard let (cell, id, arrow) = active else { return }
        active = nil
        if commit { onReply(id) }
        arrow.dismiss()
        // Sublayers, not the cell, so the layout attributes the collection view applies never undo it.
        let from = cell.layer.presentation()?.sublayerTransform ?? CATransform3DIdentity
        cell.layer.sublayerTransform = CATransform3DIdentity
        let spring = UIAccessibility.isReduceMotionEnabled ? RickMotion.slide : RickMotion.responsive
        let back = CASpringAnimation(keyPath: "sublayerTransform")
        back.fromValue = NSValue(caTransform3D: from)
        back.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        back.mass = spring.mass
        back.stiffness = spring.stiffness
        back.damping = spring.damping
        back.duration = back.settlingDuration
        cell.layer.add(back, forKey: "replyBack")
    }

    // MARK: what is under the finger

    /// The row the swipe started on, when it is one of Rick's messages. Found through the collection view's layout, so empty space in a row counts.
    private func target(at point: CGPoint, in scroll: UICollectionView) -> (cell: UICollectionViewCell, id: String)? {
        guard let path = scroll.indexPathForItem(at: point), let cell = scroll.cellForItem(at: path),
              let mark = RowMark.Marker.find(in: cell), mark.replyable else { return nil }
        return (cell, mark.rowID)
    }

    /// A code block or table that scrolls sideways keeps the drag.
    private func scrollsSideways(at point: CGPoint, in scroll: UICollectionView) -> Bool {
        var view = scroll.hitTest(point, with: nil)
        while let current = view, current !== scroll {
            if let inner = current as? UIScrollView, inner.contentSize.width > inner.bounds.width + 1 { return true }
            view = current.superview
        }
        return false
    }

    /// The direction of the trailing edge along x.
    private static func sign(_ view: UIView) -> CGFloat { view.effectiveUserInterfaceLayoutDirection == .leftToRight ? 1 : -1 }

    /// Remembers where the touch landed, which the recognizer no longer reports once it has moved.
    private final class Origin: UIPanGestureRecognizer {
        private(set) var inView = CGPoint.zero
        private(set) var inWindow = CGPoint.zero

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if let touch = touches.first, let view {
                inView = touch.location(in: view)
                inWindow = touch.location(in: view.window)
            }
            super.touchesBegan(touches, with: event)
        }
    }
}

/// The curved arrow that grows out of the leading side as the message is pulled, and fills with the accent once letting go would reply.
private final class ReplyArrow: UIView {
    private let icon = UIImageView()
    private var armed = false

    init(leftToRight: Bool) {
        let side = UIFontMetrics(forTextStyle: .body).scaledValue(for: RickSize.iconAction + RickSpacing.sm)
        super.init(frame: CGRect(x: 0, y: 0, width: side, height: side))
        layer.cornerRadius = side / 2
        icon.image = UIImage(systemName: leftToRight ? "arrow.turn.up.left" : "arrow.turn.up.right", withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote).applying(UIImage.SymbolConfiguration(weight: .semibold)))
        icon.contentMode = .center
        icon.frame = bounds
        addSubview(icon)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        alpha = 0
        paint()
    }

    required init?(coder: NSCoder) { nil }

    /// Sits on the leading side at the height of the touch, kept inside the row.
    func place(in scroll: UIView, rowFrame: CGRect, touchY: CGFloat) {
        let inset = RickSpacing.lg + bounds.width / 2
        let x = effectiveUserInterfaceLayoutDirection == .leftToRight ? inset : scroll.bounds.width - inset
        center = CGPoint(x: x, y: min(max(touchY, rowFrame.minY + bounds.height / 2), max(rowFrame.maxY - bounds.height / 2, rowFrame.minY + bounds.height / 2)))
    }

    func show(progress: CGFloat, armed now: Bool) {
        alpha = progress
        let scale = UIAccessibility.isReduceMotionEnabled ? 1 : 0.5 + 0.5 * progress
        transform = CGAffineTransform(scaleX: scale, y: scale)
        guard now != armed else { return }
        armed = now
        UIView.animate(withDuration: RickMotion.reducedFade) { self.paint() }
    }

    func dismiss() {
        UIView.animate(withDuration: RickMotion.reducedFade) { self.alpha = 0 } completion: { _ in self.removeFromSuperview() }
    }

    private func paint() {
        backgroundColor = UIColor(armed ? Color.rickAccent : Color.rickSurfaceActive)
        icon.tintColor = UIColor(armed ? Color.rickOnAccent : Color.rickTextSecondary)
    }
}
