import ApplicationServices
import CoreGraphics
import Foundation
import RChat

/// What one window operation did, read back from the window.
private enum WindowResult: Sendable {
    case done(effect: String, summary: String, hint: String? = nil, frame: CGRect? = nil, evidence: String)
    /// The window has no such control or attribute.
    case unsupported(String)
    case unreachable
}

extension RickComputerDriver {
    /// Points a frame may differ from the one asked for and still be the same: apps round to whole points.
    private static let frameSlack: CGFloat = 2
    private static let windowSeconds = 6.0
    /// Longest a written size or position is waited for, and the gap between reads. TextEdit measured exact only after 400 ms, and a live run read a size mid-change after 500 ms, so the wait leaves headroom.
    /// With the write repeated once, a frame that never settles costs at most four waits (size, position, and both again), under `windowSeconds`.
    private static let frameSettle = 0.6, framePoll = 0.02

    /// Moves, resizes or changes the state of one window through its accessibility element, with no pointer and no activation. `x`, `y`, `width` and `height` are the whole frame to set
    /// for `frame`; the caller has already placed it on a display. Each result is read back.
    func setWindow(_ args: ComputerArguments) async throws -> JSONValue {
        guard let pid = args.pid, pid > 0, let id = args.int("window_id"), id > 0, let operation = args.string("operation").flatMap(WindowOperation.init) else {
            throw ComputerRefusal("invalid_arguments", "set_window needs pid, window_id and an operation.", next: "list_windows")
        }
        guard ax.isTrusted else { throw ComputerRefusal("permission_required", ComputerPermissions.accessibilityMessage, next: "check_permissions") }
        let ax = self.ax, records = host.windows
        let found = try await bounded(Self.actionSeconds) { ax.application(pid: pid).elements(kAXWindowsAttribute).first { $0.windowID == id } } ?? nil
        guard let window = found else {
            throw ComputerRefusal("window_target_not_found", "Window \(id) is not one of this app's accessibility windows, so nothing was changed.", next: "list_windows")
        }
        let target = ["x", "y", "width", "height"].compactMap(args.double)
        let wanted = target.count == 4 ? CGRect(x: target[0], y: target[1], width: target[2], height: target[3]) : nil
        guard operation != .frame || wanted != nil else { throw ComputerRefusal("invalid_arguments", "frame needs x, y, width and height.") }
        _ = try request("set_window", args)
        if let before = try await bounded(Self.actionSeconds, { window.node().frame }) ?? nil {
            await show(.window, CGRect(x: before.minX, y: before.minY, width: before.width, height: Self.titleBar))
        }
        let result = try await bounded(Self.windowSeconds) { Self.apply(operation, to: window, frame: wanted, id: id, pid: pid, records: records) }
        switch result {
        case nil: return Self.stalled("window \(operation.rawValue)")
        case .unsupported(let why)?: throw ComputerRefusal("window_op_unavailable", why)
        case .unreachable?: throw Self.unreachable(pid)
        case .done(let effect, let summary, let hint, let frame, let evidence)?:
            var extra: [String: JSONValue] = ["path": .string("ax"), "operation": .string(operation.rawValue)]
            if let frame { extra["frame"] = .rect(frame) }
            if let hint { extra["hint"] = .string(hint) }
            return ComputerReply.action(summary, effect: effect, evidence: effect == "confirmed" ? [evidence] : [], extra)
        }
    }

    private static let titleBar: CGFloat = 28

    private static func apply(_ operation: WindowOperation, to window: any ComputerElement, frame wanted: CGRect?, id: Int, pid: pid_t, records: @Sendable () -> [WindowRecord]) -> WindowResult {
        let before = window.node().frame
        func settled(_ pause: TimeInterval = 0.05) -> CGRect? { Thread.sleep(forTimeInterval: pause); return window.node().frame }
        /// Presses one of the window's own buttons, which is what a person's click on it does.
        func pressButton(_ attribute: String, _ what: String) -> WindowResult? {
            guard let button = window.element(attribute), button.node().enabled, button.actions().contains("AXPress") else { return .unsupported("This window has no usable \(what) button.") }
            return button.perform("AXPress") == .unreachable ? .unreachable : nil
        }
        switch operation {
        case .center, .move, .resize, .frame, .zoom:
            guard let wanted else { return .unsupported("This window needs a frame to be set.") }
            if window.text("AXFullScreen") == "1" {
                return .unsupported("Window \(id) is in macOS full screen, which has no frame to set. Call window with text full_screen to leave it, then repeat this.")
            }
            let canMove = window.isSettable(kAXPositionAttribute), canSize = window.isSettable(kAXSizeAttribute)
            guard canMove || canSize else { return .unsupported("This window cannot be moved or resized through accessibility.") }
            let slack = frameSlack
            func near(_ a: CGRect, _ b: CGRect) -> Bool { [a.minX - b.minX, a.minY - b.minY, a.width - b.width, a.height - b.height].allSatisfy { abs($0) <= slack } }
            func sized(_ a: CGRect) -> Bool { abs(a.width - wanted.width) <= slack && abs(a.height - wanted.height) <= slack }
            func placed(_ a: CGRect) -> Bool { abs(a.minX - wanted.minX) <= slack && abs(a.minY - wanted.minY) <= slack }
            /// Reads the frame until `reached` holds or `frameSettle` passes. An app such as TextEdit applies a write a moment later and loses it when another write comes first.
            func polled(until reached: (CGRect) -> Bool) -> CGRect? {
                var frame = window.node().frame
                let end = Date.now.addingTimeInterval(frameSettle)
                while let seen = frame, !reached(seen), Date.now < end { Thread.sleep(forTimeInterval: framePoll); frame = window.node().frame }
                return frame
            }
            // The size goes first and the position after it, since a resize can shift the origin; each is read back before the next write.
            var writes: [ElementOutcome] = []
            if canSize {
                writes.append(window.write(kAXSizeAttribute, size: wanted.size))
                if let seen = polled(until: sized), !sized(seen), let before, abs(seen.width - before.width) <= slack, abs(seen.height - before.height) <= slack, writes.last == .done {
                    writes.append(window.write(kAXSizeAttribute, size: wanted.size))
                    _ = polled(until: sized)
                }
            }
            if canMove, !writes.contains(.unreachable) {
                writes.append(window.write(kAXPositionAttribute, point: wanted.origin))
                _ = polled(until: placed)
            }
            // A frame that is neither the old one nor the one asked for is a write still landing or one the app cut short; it is asked for once more before it is judged.
            if !writes.contains(.unreachable), let seen = window.node().frame, !near(seen, wanted), !(before.map { near(seen, $0) } ?? false) {
                if canSize, !sized(seen) { writes.append(window.write(kAXSizeAttribute, size: wanted.size)); _ = polled(until: sized) }
                if canMove, !placed(seen), !writes.contains(.unreachable) { writes.append(window.write(kAXPositionAttribute, point: wanted.origin)); _ = polled(until: placed) }
            }
            guard !writes.contains(.unreachable) else { return .unreachable }
            guard let after = window.node().frame else { return .done(effect: "unverifiable", summary: "Set the frame of window \(id), but its new frame could not be read.", evidence: "frame_read_back") }
            if near(after, wanted) { return .done(effect: "confirmed", summary: "Window \(id) is now \(WindowFrames.describe(after)).", frame: after, evidence: "frame_read_back") }
            if let before, near(after, before) {
                return .done(effect: "suspected_noop", summary: "Window \(id) stayed at \(WindowFrames.describe(after)).", hint: "The app ignored the new frame. Try the menu (Window > Move & Resize or Zoom) or a window-snapping shortcut, then read the window.", frame: after, evidence: "frame_read_back")
            }
            return .done(effect: "partial", summary: "Window \(id) is now \(WindowFrames.describe(after)), not \(WindowFrames.describe(wanted)).",
                         hint: "The app kept the window at its own limits (a minimum, maximum or fixed size). The frame above is what it has now.", frame: after, evidence: "frame_read_back")
        case .minimize, .restore:
            let minimize = operation == .minimize
            if !minimize, window.text(kAXMinimizedAttribute) == "0" {
                return .done(effect: "suspected_noop", summary: "Window \(id) is not minimized, so there was nothing to restore.", hint: "Window \(id) is not minimized, so nothing was restored. Call windows to see which window is minimized.", evidence: "state_read_back")
            }
            switch window.write(kAXMinimizedAttribute, flag: minimize) {
            case .done: break
            case .unreachable: return .unreachable
            default: return .unsupported("This window cannot be \(minimize ? "minimized" : "restored") through accessibility.")
            }
            _ = settled(0.2)
            let now = window.text(kAXMinimizedAttribute) == "1"
            return now == minimize ? .done(effect: "confirmed", summary: "Window \(id) is \(minimize ? "minimized" : "restored").", evidence: "state_read_back")
                : .done(effect: "unverifiable", summary: "Asked window \(id) to \(operation.rawValue), but it still reads as \(now ? "minimized" : "not minimized").", evidence: "state_read_back")
        case .full_screen:
            let entering = window.text("AXFullScreen") != "1"
            switch window.write("AXFullScreen", flag: entering) {
            case .done: break
            case .unreachable: return .unreachable
            default: if let failure = pressButton("AXFullScreenButton", "full screen") { return failure }
            }
            for _ in 0..<12 where window.text("AXFullScreen") != (entering ? "1" : "0") { Thread.sleep(forTimeInterval: 0.1) }
            return window.text("AXFullScreen") == (entering ? "1" : "0") ? .done(effect: "confirmed", summary: "Window \(id) is \(entering ? "full screen" : "out of full screen").", evidence: "state_read_back")
                : .done(effect: "unverifiable", summary: "Asked window \(id) to \(entering ? "enter" : "leave") full screen.", hint: "The change may still be animating. Read the window to see.", evidence: "state_read_back")
        case .raise:
            switch window.perform("AXRaise") {
            case .done: break
            case .unreachable: return .unreachable
            default: return .unsupported("This window cannot be raised through accessibility.")
            }
            Thread.sleep(forTimeInterval: 0.1)
            let all = records(), mine = all.first { $0.windowID == id }
            let first = mine.map { me in all.filter { $0.pid == pid && $0.windowID != id && $0.layer == me.layer && $0.isOnScreen }.allSatisfy { $0.zIndex < me.zIndex } } ?? false
            return first ? .done(effect: "confirmed", summary: "Window \(id) is the front window of its app.", evidence: "order_read_back")
                : .done(effect: "unverifiable", summary: "Raised window \(id) within its app.", hint: "Another app's windows may still cover it, and raising never activates the app. Read the window to see.", evidence: "order_read_back")
        case .close:
            if let failure = pressButton(kAXCloseButtonAttribute, "close") { return failure }
            for _ in 0..<10 where records().contains(where: { $0.windowID == id && $0.isOnScreen }) { Thread.sleep(forTimeInterval: 0.1) }
            return records().contains { $0.windowID == id && $0.isOnScreen } ? .done(effect: "unverifiable", summary: "Pressed close on window \(id), but it is still open.", hint: "The app may be asking to save or confirm. Call get_window_state to see.", evidence: "gone_read_back")
                : .done(effect: "confirmed", summary: "Window \(id) is closed.", evidence: "gone_read_back")
        }
    }
}
