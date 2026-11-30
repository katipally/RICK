import Observation
import RLink
import SwiftUI

/// Modifiers armed on the bar. Each goes with the next key or click, then clears.
struct ModifierLatch {
    private(set) var armed: Set<KeyModifier> = []

    mutating func toggle(_ modifier: KeyModifier) {
        if armed.remove(modifier) == nil { armed.insert(modifier) }
    }

    mutating func consume() -> [KeyModifier] {
        defer { armed = [] }
        return armed.sorted { $0.rawValue < $1.rawValue }
    }
}

/// What the phone does while it drives the Mac: the virtual pointer, the scroll, the modifiers and every send. The pointer is kept as 0...1 of the content, which is also what goes
/// over the wire, so a resize or a stream that changes size keeps it on the same spot of the screen.
@MainActor @Observable
final class ControlPad {
    /// The pointer stays this far inside the visible rect while the viewport follows it, in points.
    private static let followInset: CGFloat = 24
    /// Finger speed in points per second over which the trackpad gain eases from 1x to 2.5x.
    private static let trackpadSpeeds: ClosedRange<CGFloat> = 200...1200
    /// Finger speed in points per second over which scroll gain eases from 1x to 5x.
    private static let scrollSpeeds: ClosedRange<CGFloat> = 250...1750
    /// Release speed that starts momentum, the speed it stops below, and its decay time constant.
    private static let glideStart: CGFloat = 300
    private static let glideStop: CGFloat = 20
    private static let glideTau: CGFloat = 0.35
    /// A frame that comes late, such as the first after a pause, steps momentum by at most this long.
    private static let longestStep = 0.1
    private static let middle = CGPoint(x: 0.5, y: 0.5)
    static let pasteLimit = 2000

    /// 0...1 across the content from its top left; nil until placed.
    private(set) var pointer: CGPoint?
    private(set) var latch = ModifierLatch()
    var keyboard = false
    var composing = false
    /// A tap or a double tap sends a right click while on.
    var rightClickMode = false
    /// Counted up for each click and each hold the pad starts; the screen plays `RickHaptic` on a change.
    private(set) var clicks = 0
    private(set) var holds = 0

    @ObservationIgnored weak var viewer: ViewerModel?
    @ObservationIgnored private var content = CGSize.zero
    @ObservationIgnored private var moved = false
    /// A hold becomes a drag only once the finger travels past the tap slop; lifted before that, it is a right click.
    @ObservationIgnored private var dragging = false
    @ObservationIgnored private var holdTravel: CGFloat = 0
    @ObservationIgnored private var scrolled = CGPoint.zero
    @ObservationIgnored private var glide: CGPoint?
    /// A tap waits out the double-tap window, so a double tap reaches the Mac as one double click instead of a click and then a double click.
    @ObservationIgnored private var heldClick: (at: CGPoint, modifiers: [KeyModifier], timer: Task<Void, Never>)?
    @ObservationIgnored private var lastFrame: TimeInterval?

    /// The pointer, or the middle of the content before it was ever placed.
    func position(in content: CGSize) -> CGPoint {
        let unit = pointer ?? Self.middle
        return CGPoint(x: unit.x * content.width, y: unit.y * content.height)
    }

    func reset() {
        heldClick?.timer.cancel()
        heldClick = nil
        (pointer, latch, keyboard, composing, rightClickMode) = (nil, ModifierLatch(), false, false, false)
        (moved, dragging, holdTravel, scrolled, glide, lastFrame) = (false, false, 0, .zero, nil, nil)
    }

    // MARK: touches

    func handle(_ intent: GestureInterpreter.Intent, in view: inout Viewport, direct: Bool) {
        content = view.content
        guard view.scale > 0 else { return }
        switch intent {
        case .touched: glide = nil
        case .tap(let at): click(rightClickMode ? .rightClick : .click, at, view, direct)
        case .doubleTap(let at): click(rightClickMode ? .rightClick : .doubleClick, at, view, direct)
        case .twoFingerTap(let at): click(.rightClick, at, view, direct)
        case .holdStart(let at):
            aim(at, view, direct)
            holds += 1
            (dragging, holdTravel) = (false, 0)
        case .holdMove(let motion):
            if !dragging {
                holdTravel += motion.delta.length
                guard holdTravel > GestureInterpreter.tapSlop else { return }
                dragging = true
                send(.down, modifiers: latch.consume())
            }
            steer(motion, &view, direct)
        case .holdEnd:
            moved = false
            if dragging {
                dragging = false
                send(.up)
            } else {
                clicks += 1
                send(.rightClick, modifiers: latch.consume())
            }
        case .move(let motion):
            if direct { view = view.panned(by: CGSize(width: motion.delta.x, height: motion.delta.y)) } else { steer(motion, &view, false) }
        case .scroll(let motion):
            aim(motion.at, view, direct)
            scrolled = scrolled + motion.delta * Self.scrollGain(motion.speed)
        case .scrollEnd(let velocity): glide = velocity.length > Self.glideStart ? velocity : nil
        case .pinch(let factor, let anchor): view = view.zoomed(by: factor, about: direct ? anchor : onScreen(position(in: content), view))
        case .pan(let delta): view = view.panned(by: CGSize(width: delta.x, height: delta.y))
        }
    }

    /// Once per display frame: the newest pointer move, and momentum. True while another frame is needed.
    func frame(_ now: TimeInterval) -> Bool {
        let step = CGFloat(min(now - (lastFrame ?? now), Self.longestStep))
        lastFrame = now
        if moved {
            moved = false
            send(.move)
        }
        if let speed = glide {
            let next = speed * exp(-step / Self.glideTau)
            glide = next.length < Self.glideStop ? nil : next
            if glide != nil { scrolled = scrolled + next * step * Self.scrollGain(next.length) }
        }
        if scrolled != .zero {
            send(.scroll, scroll: scrolled * -1)
            scrolled = .zero
        }
        if glide == nil { lastFrame = nil }
        return glide != nil
    }

    private static func scrollGain(_ speed: CGFloat) -> CGFloat { smoothGain(speed, over: scrollSpeeds, from: 1, to: 5) }

    private func click(_ action: PointerAction, _ at: CGPoint, _ view: Viewport, _ direct: Bool) {
        aim(at, view, direct)
        clicks += 1
        let modifiers = latch.consume()
        switch action {
        case .click:
            flushClick()
            heldClick = (pointer ?? Self.middle, modifiers, Task { [weak self] in
                try? await Task.sleep(for: .seconds(GestureInterpreter.doubleTapWindow))
                if !Task.isCancelled { self?.flushClick() }
            })
        case .doubleClick:
            let held = heldClick?.modifiers ?? []
            heldClick?.timer.cancel()
            heldClick = nil
            send(action, modifiers: Array(Set(held + modifiers)))
        default: send(action, modifiers: modifiers)
        }
    }

    private func flushClick() {
        guard let held = heldClick else { return }
        held.timer.cancel()
        heldClick = nil
        send(.click, at: held.at, modifiers: held.modifiers)
    }

    /// Direct touch puts the pointer under the finger.
    private func aim(_ at: CGPoint, _ view: Viewport, _ direct: Bool) {
        guard direct else { return }
        place(CGPoint(x: (at.x - view.offset.x) / view.scale, y: (at.y - view.offset.y) / view.scale))
    }

    private func steer(_ motion: GestureInterpreter.Motion, _ view: inout Viewport, _ direct: Bool) {
        if direct {
            aim(motion.at, view, true)
            moved = true
            return
        }
        let gain = smoothGain(motion.speed, over: Self.trackpadSpeeds, from: 1, to: 2.5)
        let shift = motion.delta * gain / view.scale
        place(position(in: content) + shift)
        moved = true
        let shown = onScreen(position(in: content), view)
        view = view.panned(by: CGSize(width: Self.reveal(shown.x, within: view.container.width), height: Self.reveal(shown.y, within: view.container.height)))
    }

    private func onScreen(_ point: CGPoint, _ view: Viewport) -> CGPoint {
        CGPoint(x: view.offset.x + point.x * view.scale, y: view.offset.y + point.y * view.scale)
    }

    /// How far to move the view so `x` is inside `length` with the follow inset on both sides.
    private static func reveal(_ x: CGFloat, within length: CGFloat) -> CGFloat {
        max(followInset - x, 0) + min(length - followInset - x, 0)
    }

    /// `point` is in content units.
    private func place(_ point: CGPoint) {
        pointer = CGPoint(x: min(max(point.x / max(content.width, 1), 0), 1), y: min(max(point.y / max(content.height, 1), 0), 1))
    }

    // MARK: send

    /// Every action carries the exact position, because a pending move can land after it, and goes after a tap that is still held. `scroll` is in the Mac's sign: positive reveals what is further down or right.
    private func send(_ action: PointerAction, at: CGPoint? = nil, scroll: CGPoint = .zero, modifiers: [KeyModifier] = []) {
        flushClick()
        let at = at ?? pointer ?? Self.middle
        viewer?.sendPointer(PointerInput(action: action, x: Double(at.x), y: Double(at.y), dx: Double(scroll.x), dy: Double(scroll.y), modifiers: modifiers))
    }

    func toggle(_ modifier: KeyModifier) { latch.toggle(modifier) }

    /// A key with the modifiers latched on the bar added.
    func key(_ input: KeyInput) {
        var input = input
        let spent = latch.consume().filter { !input.modifiers.contains($0) }
        input.modifiers += spent
        send(input)
    }

    func send(_ input: KeyInput) {
        flushClick()
        viewer?.sendKey(input)
    }

    // MARK: paste

    static func pasteText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .newlines)
    }

    static func needsConfirmation(_ text: String) -> Bool { text.contains("\n") || text.count > pasteLimit }

    /// Types `text` from `pasteText`: inner line breaks go as Shift+Return, which a chat box takes as a new line, not as send.
    func type(_ text: String) {
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if index > 0 { send(KeyInput(key: .returnKey, modifiers: [.shift])) }
            if !line.isEmpty { send(KeyInput(text: String(line))) }
        }
    }
}

/// An arrow with its tip at the top left of its frame.
struct PointerArrow: Shape {
    func path(in rect: CGRect) -> Path {
        let outline: [(CGFloat, CGFloat)] = [(0, 0), (0, 0.85), (0.22, 0.65), (0.38, 1), (0.52, 0.94), (0.37, 0.6), (0.65, 0.6)]
        var path = Path()
        path.addLines(outline.map { CGPoint(x: rect.minX + $0.0 * rect.width, y: rect.minY + $0.1 * rect.height) })
        path.closeSubpath()
        return path
    }
}
