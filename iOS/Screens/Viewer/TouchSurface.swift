import SwiftUI
import UIKit

/// Gives every touch on the canvas to a `GestureInterpreter` and its intents to `handle`. A display link runs only while a gesture is under way or `onFrame` asks for more.
struct TouchSurface: UIViewRepresentable {
    let handle: (GestureInterpreter.Intent) -> Void
    /// Called once per display frame with the time in seconds. True asks for the next frame even with no finger down.
    let onFrame: (TimeInterval) -> Bool

    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ surface: Surface, context: Context) {
        (surface.handle, surface.onFrame) = (handle, onFrame)
    }

    final class Surface: UIView {
        var handle: (GestureInterpreter.Intent) -> Void = { _ in }
        var onFrame: (TimeInterval) -> Bool = { _ in false }
        private var interpreter = GestureInterpreter()
        private var link: CADisplayLink?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            link?.invalidate()
            link = nil
            guard window != nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(step))
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        /// Driving ended with a button down: release it at the last pointer position before the handler goes.
        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow == nil { interpreter.cancel().forEach(handle) }
            super.willMove(toWindow: newWindow)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { feed(event) }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { feed(event) }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { feed(event) }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            interpreter.cancel().forEach(handle)
            link?.isPaused = false
        }

        /// The touches still down, not the ones this callback is about.
        private func feed(_ event: UIEvent?) {
            let down = (event?.allTouches ?? []).filter { $0.view === self && $0.phase != .ended && $0.phase != .cancelled }
            interpreter.update(down.map { $0.location(in: self) }, at: CACurrentMediaTime()).forEach(handle)
            link?.isPaused = false
        }

        @objc private func step(_ link: CADisplayLink) {
            let now = CACurrentMediaTime()
            interpreter.tick(at: now).forEach(handle)
            let more = onFrame(now)
            link.isPaused = !(more || interpreter.isBusy)
        }
    }
}
