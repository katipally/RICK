import SwiftUI
import UIKit

/// swift-chat offers no bottom inset and no scroll handle once its own input bar is hidden, so this reaches the transcript's collection view and does both:
/// the last row always rests above the composer, and `sends` going up scrolls to the newest row as it lands.
struct TranscriptScroll: UIViewRepresentable {
    /// The composer's height, bottom padding included.
    let clearance: CGFloat
    let sends: Int

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.bridge.clearance = clearance
        anchor.bridge.attach(to: anchor)
        anchor.bridge.followIfSent(sends)
    }

    final class Anchor: UIView {
        let bridge = Bridge()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { bridge.stopListening() } else { bridge.startListening(); DispatchQueue.main.async { [self] in bridge.attach(to: self) } }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            bridge.attach(to: self)
        }
    }

    /// Everything here is guarded: with no collection view found it does nothing.
    @MainActor final class Bridge {
        var clearance: CGFloat = 0 { didSet { if clearance != oldValue { apply() } } }
        private weak var scroll: UICollectionView?
        private var observers: [NSKeyValueObservation] = []
        private var keyboardObserver: NSObjectProtocol?
        /// The inset swift-chat last set, before anything this adds.
        private var base: CGFloat = 0
        /// In screen coordinates. Kept as it arrives because the transcript can be between collection views when the keyboard moves.
        private var keyboard = CGRect.null
        private var editing = false
        private var sends = 0
        private var followUntil = Date.distantPast
        private var settleUntil = Date.distantPast

        func startListening() {
            guard keyboardObserver == nil else { return }
            keyboardObserver = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
                let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .null
                MainActor.assumeIsolated { self?.keyboardMoved(to: end) }
            }
        }

        func stopListening() {
            keyboardObserver.map(NotificationCenter.default.removeObserver)
            keyboardObserver = nil
        }

        /// The transcript is the collection view that covers the anchor the most. A sidebar list beside it covers none of it.
        func attach(to anchor: UIView) {
            guard scroll?.window == nil, let window = anchor.window else { return }
            let frame = anchor.convert(anchor.bounds, to: window)
            var best: (view: UICollectionView, area: CGFloat)?
            var pending: [UIView] = [window]
            while let view = pending.popLast() {
                if let list = view as? UICollectionView {
                    let overlap = list.convert(list.bounds, to: window).intersection(frame)
                    let area = overlap.isNull ? 0 : overlap.width * overlap.height
                    if area > (best?.area ?? 0) { best = (list, area) }
                }
                pending += view.subviews
            }
            guard let found = best?.view else { return }
            scroll = found
            base = found.contentInset.bottom
            observers = [
                found.observe(\.contentInset, options: [.old, .new]) { [weak self] _, change in
                    guard let old = change.oldValue, let new = change.newValue else { return }
                    MainActor.assumeIsolated { self?.insetChanged(from: old.bottom, to: new.bottom) }
                },
                found.observe(\.contentOffset) { [weak self] _, _ in MainActor.assumeIsolated { self?.offsetChanged() } },
                found.observe(\.contentSize) { [weak self] _, _ in MainActor.assumeIsolated { self?.sizeChanged() } },
            ]
            apply()
        }

        func followIfSent(_ count: Int) {
            guard count != sends else { return }
            sends = count
            followUntil = .now + 1
        }

        private func keyboardMoved(to end: CGRect) {
            keyboard = end
            apply()
        }

        private func insetChanged(from old: CGFloat, to new: CGFloat) {
            guard !editing else { return }
            base = new
            apply(previousBottom: old)
        }

        /// A reader resting on the bottom edge stays there while the inset around it moves. What swift-chat does to the offset in the same moment is corrected, for a moment.
        private func offsetChanged() {
            guard !editing, let scroll, !scroll.isTracking, !scroll.isDecelerating else { return }
            if Date.now < settleUntil { scrollToBottom(animated: false, onlyIfWithin: extra + 2) }
        }

        private func sizeChanged() {
            guard !editing, let scroll, !scroll.isTracking, Date.now < followUntil else { return }
            scrollToBottom(animated: true)
        }

        private var extra: CGFloat { max(0, (scroll?.contentInset.bottom ?? 0) - base) }

        private func apply(previousBottom: CGFloat? = nil) {
            guard let scroll, let window = scroll.window else { return }
            let safe = scroll.safeAreaInsets.bottom
            let frame = scroll.convert(scroll.bounds, to: window)
            let keyboardTop = keyboard.isNull ? frame.maxY : window.screen.coordinateSpace.convert(keyboard, to: window).minY
            let covered = max(frame.maxY - min(keyboardTop, frame.maxY), safe)
            let want = max(base, covered + clearance - safe)
            guard abs(scroll.contentInset.bottom - want) > 0.5 else { return }
            let pinned = scroll.contentOffset.y >= bottomOffset(inset: previousBottom ?? scroll.contentInset.bottom) - 2
            editing = true
            scroll.contentInset.bottom = want
            editing = false
            if pinned {
                settleUntil = .now + 0.6
                scrollToBottom(animated: false)
            }
        }

        private func bottomOffset(inset: CGFloat) -> CGFloat {
            guard let scroll else { return 0 }
            let adjusted = scroll.adjustedContentInset
            let bottom = inset + (adjusted.bottom - scroll.contentInset.bottom)
            return max(scroll.contentSize.height - scroll.bounds.height + bottom, -adjusted.top)
        }

        private func scrollToBottom(animated: Bool, onlyIfWithin reach: CGFloat = .infinity) {
            guard let scroll else { return }
            let target = bottomOffset(inset: scroll.contentInset.bottom)
            let gap = target - scroll.contentOffset.y
            guard gap > 0.5, gap <= reach else { return }
            editing = true
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: target), animated: animated)
            editing = false
        }
    }
}
