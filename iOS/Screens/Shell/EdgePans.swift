import RDesign
import SwiftUI
import UIKit

/// Two screen-edge pans on the window itself, one at each side, that open the push card's panels.
/// They sit on the window and never cancel touches, so the transcript still scrolls and a row's swipe still works under the same finger.
/// Positions are physical: `change` and `end` report the finger's travel along x and its velocity, and the card turns them into its own direction.
struct EdgePans: UIViewRepresentable {
    let enabled: Bool
    let direction: LayoutDirection
    let began: @MainActor (AppModel.Side) -> Void
    let changed: @MainActor (AppModel.Side, CGFloat) -> Void
    let ended: @MainActor (AppModel.Side, _ travel: CGFloat, _ velocity: CGFloat) -> Void
    let cancelled: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        anchor.coordinator = context.coordinator
        return anchor
    }

    func updateUIView(_ anchor: Anchor, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync()
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: Coordinator) { coordinator.attach(to: nil) }

    /// Tells the coordinator which window the view landed in, which is not known until it is on screen.
    final class Anchor: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.attach(to: window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: EdgePans
        private weak var window: UIWindow?
        private let chats = UIScreenEdgePanGestureRecognizer()
        private let rick = UIScreenEdgePanGestureRecognizer()

        init(_ parent: EdgePans) {
            self.parent = parent
            super.init()
            for recognizer in [chats, rick] {
                recognizer.addTarget(self, action: #selector(pan(_:)))
                recognizer.delegate = self
                recognizer.cancelsTouchesInView = false
            }
        }

        func attach(to window: UIWindow?) {
            guard window !== self.window else { return }
            for recognizer in [chats, rick] { recognizer.view?.removeGestureRecognizer(recognizer) }
            self.window = window
            guard let window else { return }
            window.addGestureRecognizer(chats)
            window.addGestureRecognizer(rick)
            sync()
        }

        /// Chats are on the leading edge, so a right-to-left layout swaps which physical edge each pan listens to.
        func sync() {
            let leadingIsLeft = parent.direction == .leftToRight
            chats.edges = leadingIsLeft ? .left : .right
            rick.edges = leadingIsLeft ? .right : .left
            chats.isEnabled = parent.enabled
            rick.isEnabled = parent.enabled
        }

        private func side(of recognizer: UIGestureRecognizer) -> AppModel.Side { recognizer === chats ? .chats : .rick }

        @objc private func pan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            let side = side(of: recognizer)
            let travel = recognizer.translation(in: recognizer.view).x
            switch recognizer.state {
            case .began:
                parent.began(side)
                parent.changed(side, travel)
            case .changed: parent.changed(side, travel)
            case .ended: parent.ended(side, travel, recognizer.velocity(in: recognizer.view).x)
            case .cancelled, .failed: parent.cancelled()
            default: break
            }
        }

        /// Only a touch that lands within the strip counts, and never over a modal screen the SwiftUI state does not know about, such as a picker.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let edge = recognizer as? UIScreenEdgePanGestureRecognizer, let view = edge.view, view.window?.rootViewController?.presentedViewController == nil else { return false }
            let x = touch.location(in: view).x
            let distance = edge.edges == .left ? x : view.bounds.width - x
            return distance <= (side(of: recognizer) == .chats ? RickMotion.PushCard.leadingEdge : RickMotion.PushCard.trailingEdge)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
