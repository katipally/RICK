import RDesign
import SwiftUI
import UIKit

/// swift-chat offers no bottom inset and no scroll handle once its own input bar is hidden, so this reaches the transcript's collection view and does both:
/// the last row always rests above the composer, and `sends` going up scrolls to the newest row as it lands.
/// It also reports how far the reader is from the newest row, scrolls to a row by id, and hosts the swipe to reply.
struct TranscriptScroll: UIViewRepresentable {
    /// The composer's height, bottom padding included.
    let clearance: CGFloat
    let sends: Int
    let handle: TranscriptHandle
    /// Called with the id of the row a swipe chose.
    let onReply: (String) -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.bridge.handle = handle
        handle.bridge = anchor.bridge
        anchor.bridge.swipe.onReply = onReply
        anchor.bridge.clearance = clearance
        anchor.bridge.attach(to: anchor)
        anchor.bridge.followIfSent(sends)
    }

    final class Anchor: UIView {
        let bridge = Bridge()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { bridge.stopListening() } else { bridge.startListening(); bridge.missed = 0; DispatchQueue.main.async { [self] in bridge.attach(to: self) } }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            bridge.attach(to: self)
            bridge.softenEdges()
        }
    }

    @MainActor private final class FrameTarget: NSObject {
        var onFrame: (() -> Void)?

        @objc func tick() { onFrame?() }
    }

    /// Everything here is guarded: with no collection view found it does nothing.
    @MainActor final class Bridge {
        var clearance: CGFloat = 0 { didSet { if clearance != oldValue { apply() } } }
        weak var handle: TranscriptHandle?
        let swipe = ReplySwipe()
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
        /// The first size change of a send glides to the bottom; the ones that follow, while the reply lands, hold it there without starting the glide again.
        private var followGlides = false
        /// Walks of the window that found no transcript since one last did. The walk visits every view, so it stops trying after `missLimit` until the anchor is in a window again.
        var missed = 0
        private static let missLimit = 16
        private var settleUntil = Date.distantPast
        private struct Concealed { weak var cell: UICollectionViewCell? }
        private var concealed: [UUID: Concealed] = [:]
        private var frameLink: CADisplayLink?
        private var frameWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        private let frameTarget = FrameTarget()

        init() {
            swipe.onArm = { [weak self] in self?.handle?.crossed() }
        }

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
            frameLink?.invalidate()
            frameLink = nil
            let waiting = frameWaiters
            frameWaiters = [:]
            waiting.values.forEach { $0.resume() }
        }

        /// The transcript is the collection view that covers the anchor the most. A sidebar list beside it covers none of it.
        /// Free once found, so the layout pass and every update can ask: only a missing transcript (a new one replaced it) costs a walk, O(views in the window).
        func attach(to anchor: UIView) {
            guard scroll?.window == nil, missed < Self.missLimit, let window = anchor.window else { return }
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
            guard let found = best?.view else {
                missed += 1
                return
            }
            missed = 0
            scroll = found
            swipe.install(on: found)
            found.keyboardDismissMode = .interactive
            softenEdges()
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

        /// Run after every layout pass, since swift-chat lays out and styles its own collection view. Writes only what differs, so a pass that finds it already soft changes nothing.
        func softenEdges() {
            guard let scroll else { return }
            for edge in [scroll.topEdgeEffect, scroll.bottomEdgeEffect] {
                if edge.isHidden { edge.isHidden = false }
                if edge.style != .soft { edge.style = .soft }
            }
        }

        func followIfSent(_ count: Int) {
            guard count != sends else { return }
            sends = count
            followUntil = .now + 1
            followGlides = true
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
            updateAway()
            guard !editing, let scroll, !scroll.isTracking, !scroll.isDecelerating else { return }
            if Date.now < settleUntil { scrollToBottom(animated: false, onlyIfWithin: extra + 2) }
        }

        private func sizeChanged() {
            updateAway()
            guard !editing, let scroll, !scroll.isTracking, Date.now < followUntil else { return }
            scrollToBottom(animated: followGlides)
            followGlides = false
        }

        private var extra: CGFloat { max(0, (scroll?.contentInset.bottom ?? 0) - base) }

        private func apply(previousBottom: CGFloat? = nil) {
            guard let scroll, let window = scroll.window else { return }
            let safe = scroll.safeAreaInsets.bottom
            let frame = scroll.convert(scroll.bounds, to: window)
            let keyboardTop = keyboard.isNull ? frame.maxY : window.screen.coordinateSpace.convert(keyboard, to: window).minY
            let covered = max(frame.maxY - min(keyboardTop, frame.maxY), safe)
            let want = clearance > 0 ? covered + clearance - safe + RickSpacing.sm : base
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

        // MARK: reading position

        /// Away once more than half a screen above the newest row, and back once within a seventh of one, so the button does not flicker at the line.
        private func updateAway() {
            guard let scroll, let handle else { return }
            let gap = bottomOffset(inset: scroll.contentInset.bottom) - scroll.contentOffset.y
            handle.setAway(gap > scroll.bounds.height * (handle.awayFromLatest ? 0.15 : 0.5))
        }

        func jumpToLatest() { scrollToBottom(animated: true) }

        // MARK: send flight

        /// Where a sent message's bubble lands, in window coordinates: its bottom edge and the readable column's trailing edge.
        struct Landing: Equatable {
            var bottom: CGFloat
            var trailing: CGFloat
        }

        /// Once the row `id` is drawn its mark, which sits just under the bubble, gives the edge; until then it is where the newest row will rest, less a line for the status under it.
        func landing(of id: String?) -> Landing? {
            guard let scroll, let window = scroll.window else { return nil }
            let frame = scroll.convert(scroll.bounds, to: window)
            let resting = frame.maxY - scroll.adjustedContentInset.bottom
            // Rows are drawn in the centered readable column, so a wide pane's bubbles end at its edge and not the pane's.
            let trailing = frame.midX + min(frame.width, ChatTheme.readableWidth) / 2
            guard let id, let shown = drawn(id) else {
                return Landing(bottom: resting - UIFont.preferredFont(forTextStyle: .caption2).lineHeight, trailing: trailing)
            }
            let mark = shown.mark
            return Landing(bottom: min(mark.convert(mark.bounds, to: window).minY, resting), trailing: trailing)
        }

        /// Hides the drawn row `id` while the bubble of `flight` stands in for it. Returns whether the row is drawn yet. The cell's own alpha belongs to the collection view, so its content is hidden instead.
        func conceal(_ id: String?, for flight: UUID) -> Bool {
            guard let id, let cell = drawn(id)?.cell else { return false }
            if let old = concealed[flight]?.cell, old !== cell { old.contentView.alpha = 1 }
            concealed[flight] = Concealed(cell: cell)
            if cell.contentView.alpha != 0 { cell.contentView.alpha = 0 }
            return true
        }

        /// The cell on screen that draws row `id`, and the mark inside it. O(1) for the mark and O(depth of the cell's views) for the cell, so a flight can ask every frame.
        private func drawn(_ id: String) -> (cell: UICollectionViewCell, mark: RowMark.Marker)? {
            guard let scroll, let mark = RowMark.Marker.mark(for: id) else { return nil }
            var view: UIView? = mark
            while let current = view, !(current is UICollectionViewCell) { view = current.superview }
            guard let cell = view as? UICollectionViewCell, scroll.indexPath(for: cell) != nil else { return nil }
            return (cell, mark)
        }

        // MARK: frames

        /// Returns at the next display frame, or after about one frame with no screen to follow. One link serves every flight, runs only while one waits, and ticks at most 60 times a second, which a bubble's landing needs.
        func nextFrame() async {
            guard frameLink != nil || makeFrameLink() else {
                try? await Task.sleep(for: .milliseconds(16))
                return
            }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
                    frameWaiters[id] = waiting
                    frameLink?.isPaused = false
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.frameWaiters.removeValue(forKey: id)?.resume() }
            }
        }

        private func makeFrameLink() -> Bool {
            guard let scene = scroll?.window?.windowScene else { return false }
            frameTarget.onFrame = { [weak self] in self?.frameFired() }
            guard let link = scene.displayLink(target: frameTarget, selector: #selector(FrameTarget.tick)) else { return false }
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            frameLink = link
            return true
        }

        /// A frame with nobody waiting pauses the link; the next wait wakes it.
        private func frameFired() {
            let ready = frameWaiters
            frameWaiters = [:]
            if ready.isEmpty { frameLink?.isPaused = true }
            ready.values.forEach { $0.resume() }
        }

        /// Held by the cell itself, not looked up among the visible ones: a cell scrolled away mid-flight goes back to the pool and would show its next row hidden.
        func unconceal(_ flight: UUID) {
            guard let cell = concealed.removeValue(forKey: flight)?.cell else { return }
            UIView.animate(withDuration: RickMotion.reducedFade) { cell.contentView.alpha = 1 }
        }

        /// The cells on screen with the message each shows, top to bottom. O(cells on screen).
        private func shownRows() -> [(cell: UICollectionViewCell, path: IndexPath, id: String)] {
            guard let scroll else { return [] }
            return scroll.visibleCells.compactMap { cell in
                guard let path = scroll.indexPath(for: cell), let mark = RowMark.Marker.find(in: cell) else { return nil }
                return (cell: cell, path: path, id: mark.rowID)
            }.sorted { $0.cell.frame.minY < $1.cell.frame.minY }
        }

        /// The first message that begins inside the screen, or the one that fills it.
        func topVisibleID() -> String? {
            guard let scroll else { return nil }
            let top = scroll.contentOffset.y + scroll.adjustedContentInset.top
            let shown = shownRows()
            return (shown.first { $0.cell.frame.minY >= top - 1 } ?? shown.first)?.id
        }

        /// Scrolls to the message `id`, which is among `order` (the loaded rows, oldest first), and flashes it.
        /// Cells are created as they come near, so a far row is reached in steps: each aims by how many rows lie between it and the nearest one on screen,
        /// and a row of another height only costs one more step. O(rows) to index, then O(cells on screen) a step, at most five.
        func reveal(_ id: String, order: [String], centered: Bool) {
            guard let scroll, let target = order.firstIndex(of: id) else { return }
            let position = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            editing = true
            defer { editing = false }
            for _ in 0..<5 {
                let shown = shownRows()
                if let hit = shown.first(where: { $0.id == id }) {
                    place(hit.cell, centered: centered)
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(RickMotion.calm.settlingDuration))
                        if let cell = self?.shownRows().first(where: { $0.id == id })?.cell { self?.flash(cell) }
                    }
                    return
                }
                let near = shown.compactMap { row in position[row.id].map { (row: row, distance: abs($0 - target), index: $0) } }.min { $0.distance < $1.distance }
                guard let near else { return }
                let count = scroll.numberOfItems(inSection: near.row.path.section)
                let item = min(max(near.row.path.item + target - near.index, 0), count - 1)
                scroll.scrollToItem(at: IndexPath(item: item, section: near.row.path.section), at: centered ? .centeredVertically : .top, animated: false)
                scroll.layoutIfNeeded()
            }
        }

        /// A message taller than the screen is shown from its top, since its middle is not what was asked for.
        private func place(_ cell: UICollectionViewCell, centered: Bool) {
            guard let scroll else { return }
            let inset = scroll.adjustedContentInset
            let visible = scroll.bounds.height - inset.top - inset.bottom
            let middle = centered && cell.frame.height <= visible
            let wanted = middle ? cell.frame.midY - inset.top - visible / 2 : cell.frame.minY - inset.top
            let reach = max(bottomOffset(inset: scroll.contentInset.bottom), -inset.top)
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: min(max(wanted, -inset.top), reach)), animated: true)
        }

        /// An accent wash over the row that rises and fades, so the eye finds where the scroll landed.
        private func flash(_ cell: UICollectionViewCell) {
            let wash = UIView(frame: cell.bounds.insetBy(dx: RickSpacing.sm, dy: RickSpacing.hair))
            wash.backgroundColor = UIColor(Color.rickAccent).withAlphaComponent(RickOpacity.tint)
            wash.layer.cornerRadius = RickRadius.card
            wash.layer.cornerCurve = .continuous
            wash.isUserInteractionEnabled = false
            wash.alpha = 0
            cell.addSubview(wash)
            UIView.animate(withDuration: RickMotion.reducedFade) { wash.alpha = 1 } completion: { _ in
                UIView.animate(withDuration: RickMotion.calm.settlingDuration, delay: RickTiming.openGrace) { wash.alpha = 0 } completion: { _ in wash.removeFromSuperview() }
            }
        }
    }
}
