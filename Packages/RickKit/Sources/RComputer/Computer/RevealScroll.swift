import ApplicationServices
import CoreGraphics
import Foundation
import RChat

/// Brings an element that sits outside its scroll area's visible rect into view before an act on it: a virtualized list, a chat history or an Electron sidebar keeps rows
/// off screen with real frames, and a press or a click at such a frame lands on nothing. The element is first asked to scroll itself (`AXScrollToVisible`); when that does not
/// bring it in, wheel events at the scroll area's center move it by the distance still to cover. Every step re-reads the frame, and there are at most `maxAttempts` steps.
enum RevealScroll {
    static let maxAttempts = 4
    /// Parents read looking for the scroll area, so a deep web tree cannot make one act walk to the root.
    static let maxAncestors = 24
    /// How far one wheel line moves content, as a guess: every step re-reads the frame, so a wrong guess costs a step and not a miss.
    static let pointsPerNotch: CGFloat = 40
    static let maxNotches = 12
    static let readSeconds = 4.0
    /// For the app to finish scrolling before the frame is read again.
    static let settle = Duration.milliseconds(80)

    struct Reading: Sendable {
        let frame: CGRect
        /// The part of the nearest `AXScrollArea` ancestor that is on screen.
        let visible: CGRect
    }

    static func isVisible(_ frame: CGRect, in visible: CGRect) -> Bool { visible.contains(CGPoint(x: frame.midX, y: frame.midY)) }

    /// The wheel that moves `frame`'s center toward `visible`'s along the axis it is furthest off, with the notches that cover that distance. O(1).
    static func wheel(for frame: CGRect, in visible: CGRect) -> (direction: CursorCue.Direction, notches: Int)? {
        let dx = frame.midX - visible.midX, dy = frame.midY - visible.midY
        let offX = abs(dx) - visible.width / 2, offY = abs(dy) - visible.height / 2
        guard max(offX, offY) > 0 else { return nil }
        let vertical = offY >= offX
        let distance = vertical ? abs(dy) : abs(dx)
        let notches = min(max(Int((distance / pointsPerNotch).rounded(.up)), 1), maxNotches)
        // Scrolling down moves content up, so an element below the area needs a scroll down.
        return (vertical ? (dy > 0 ? .down : .up) : (dx > 0 ? .right : .left), notches)
    }

    /// Which way a scroll went when the element's frame moved from `before` to `after`: content that moved up was scrolled down. O(1).
    static func direction(from before: CGRect?, to after: CGRect) -> CursorCue.Direction {
        guard let before else { return .down }
        let dx = after.midX - before.midX, dy = after.midY - before.midY
        return abs(dy) >= abs(dx) ? (dy < 0 ? .down : .up) : (dx < 0 ? .right : .left)
    }

    /// The element's live frame and the visible rect of its scroll area, cut to `window` when it is known. Nil when the frame is unreadable or no `AXScrollArea` holds the element,
    /// where there is nothing to reveal in. O(ancestors) accessibility reads.
    static func read(_ element: any ComputerElement, window: CGRect?) -> Reading? {
        guard let frame = element.node().frame, frame.width > 0 || frame.height > 0 else { return nil }
        var current = element
        for _ in 0..<maxAncestors {
            guard let parent = current.element(kAXParentAttribute) else { return nil }
            if parent.text(kAXRoleAttribute) == kAXScrollAreaRole as String, let area = parent.node().frame {
                let visible = window.map { area.intersection($0) } ?? area
                return visible.isNull || visible.isEmpty ? nil : Reading(frame: frame, visible: visible)
            }
            current = parent
        }
        return nil
    }

    static func scrollToVisible(_ element: any ComputerElement) -> Bool {
        element.actions().contains("AXScrollToVisible") && element.perform("AXScrollToVisible") == .done
    }
}

extension RickComputerDriver {
    /// `call` with its element's frame read again after `RevealScroll`, or `call` itself when the element is already in view, has no scroll area, or cannot be moved.
    func revealed(_ call: ComputerInputRequest) async throws -> ComputerInputRequest {
        guard let target = call.target, let hit = target.resolved else { return call }
        let element = hit.element, session = call.session
        let bounds = target.windowID.flatMap { id in host.windows().first { $0.windowID == id }?.bounds }
        func read() async throws -> RevealScroll.Reading? { try await bounded(RevealScroll.readSeconds) { RevealScroll.read(element, window: bounds) } ?? nil }
        guard let start = try await read(), !RevealScroll.isVisible(start.frame, in: start.visible) else { return call }

        var reading = start
        let window = target.windowID
        for attempt in 1...RevealScroll.maxAttempts where !RevealScroll.isVisible(reading.frame, in: reading.visible) {
            guard let step = RevealScroll.wheel(for: reading.frame, in: reading.visible) else { break }
            let area = reading.visible
            var wheeled = false
            if attempt == 1, try await bounded(RevealScroll.readSeconds, { RevealScroll.scrollToVisible(element) }) == true {
                await input.show(.scroll(step.direction), at: CGPoint(x: area.midX, y: area.midY))
            } else if let window {
                let arguments: [String: JSONValue] = ["pid": .int(Int(target.pid)), "window_id": .int(window), "session": .string(session), "direction": .string(step.direction.rawValue),
                                                      "amount": .int(step.notches), "screen_x": .number(area.midX), "screen_y": .number(area.midY), "screen_width": .number(min(area.width, area.height))]
                wheeled = true
                _ = try await input.scroll(ComputerInputRequest(tool: "scroll", arguments: ComputerArguments(arguments), session: session,
                                                                target: ComputerInputTarget(pid: target.pid, windowID: window, resolved: nil, capture: nil)))
            } else { break }
            try await Task.sleep(for: RevealScroll.settle)
            guard let next = try await read() else { break }
            let moved = next.frame != reading.frame
            reading = next
            // A wheel that moved nothing will move nothing the next time either.
            if wheeled, !moved { break }
        }
        guard reading.frame != start.frame else { return call }
        var live = hit
        live.live = reading.frame
        return ComputerInputRequest(tool: call.tool, arguments: call.arguments, session: session, target: ComputerInputTarget(pid: target.pid, windowID: target.windowID, resolved: live, capture: target.capture))
    }
}
